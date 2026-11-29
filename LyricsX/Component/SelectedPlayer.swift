import Foundation
import MusicPlayer
import GenericID
import Combine

private struct PlexampTimelineSnapshot {
    var ratingKey: String
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var position: TimeInterval
    var state: String
}

private final class PlexampTimelineParser: NSObject, XMLParserDelegate {
    private(set) var snapshot: PlexampTimelineSnapshot?
    private var timelineAttributes: [String: String]?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        switch elementName {
        case "Timeline":
            guard attributeDict["type"] == "music" else { return }
            timelineAttributes = attributeDict
        case "Track":
            guard let timelineAttributes, let state = timelineAttributes["state"], ["playing", "paused", "buffering"].contains(state) else { return }
            snapshot = PlexampTimelineSnapshot(
                ratingKey: attributeDict["ratingKey"] ?? timelineAttributes["ratingKey"] ?? "",
                title: attributeDict["title"] ?? "Unknown",
                artist: attributeDict["grandparentTitle"] ?? "",
                album: attributeDict["parentTitle"] ?? "",
                duration: (Double(timelineAttributes["duration"] ?? "0") ?? 0) / 1000,
                position: (Double(timelineAttributes["time"] ?? "0") ?? 0) / 1000,
                state: state
            )
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "Timeline" {
            timelineAttributes = nil
        }
    }

    static func parse(_ data: Data) -> PlexampTimelineSnapshot? {
        let parser = XMLParser(data: data)
        let delegate = PlexampTimelineParser()
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.snapshot
    }
}

/// Supplies Plexamp's local timeline to LyricsX, including the position that
/// Plexamp omits from its MediaRemote now-playing payload.
private final class PlexampTimelinePlayer: ObservableObject, MusicPlayerProtocol {
    private static let timelineURL = URL(string: "http://127.0.0.1:32500/player/timeline/poll?commandID=0&wait=0&includeMetadata=1")!
    private static let commandURL = URL(string: "http://127.0.0.1:32500/player/playback/")!

    @Published private(set) var currentTrack: MusicTrack?
    @Published private(set) var playbackState: PlaybackState = .stopped

    private var timer: Timer?
    private var requestInFlight = false
    private var commandID = 0

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.updatePlayerState()
        }
        updatePlayerState()
    }

    deinit {
        timer?.invalidate()
    }

    var name: MusicPlayerName? { nil }

    var playbackTime: TimeInterval {
        get { playbackState.time }
        set {
            sendCommand("seekTo", parameters: ["offset": String(Int(max(0, newValue) * 1000))])
            switch playbackState {
            case .playing:
                playbackState = .playing(time: newValue)
            case .paused:
                playbackState = .paused(time: newValue)
            case .fastForwarding:
                playbackState = .fastForwarding(time: newValue)
            case .rewinding:
                playbackState = .rewinding(time: newValue)
            case .stopped:
                break
            }
        }
    }

    var currentTrackWillChange: AnyPublisher<MusicTrack?, Never> {
        $currentTrack.eraseToAnyPublisher()
    }

    var playbackStateWillChange: AnyPublisher<PlaybackState, Never> {
        $playbackState.eraseToAnyPublisher()
    }

    func updatePlayerState() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.updatePlayerState() }
            return
        }
        guard !requestInFlight else { return }
        requestInFlight = true
        var request = URLRequest(url: Self.timelineURL)
        request.timeoutInterval = 2
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            let snapshot = data.flatMap(PlexampTimelineParser.parse)
            DispatchQueue.main.async {
                guard let self else { return }
                self.requestInFlight = false
                self.apply(snapshot)
            }
        }.resume()
    }

    private func apply(_ snapshot: PlexampTimelineSnapshot?) {
        guard let snapshot else {
            currentTrack = nil
            playbackState = .stopped
            return
        }
        let newTrack = MusicTrack(
            id: "Plexamp-\(snapshot.ratingKey.isEmpty ? snapshot.title : snapshot.ratingKey)",
            title: snapshot.title,
            album: snapshot.album,
            artist: snapshot.artist,
            duration: snapshot.duration > 0 ? snapshot.duration : nil
        )
        if currentTrack?.id != newTrack.id {
            currentTrack = newTrack
        }
        let newPlaybackState: PlaybackState
        if snapshot.state == "playing" {
            newPlaybackState = .playing(time: snapshot.position)
        } else {
            newPlaybackState = .paused(time: snapshot.position)
        }
        if !playbackState.approximateEqual(to: newPlaybackState) {
            playbackState = newPlaybackState
        }
    }

    func resume() { sendCommand("play") }
    func pause() { sendCommand("pause") }
    func playPause() { sendCommand("playPause") }
    func skipToNextItem() { sendCommand("skipNext") }
    func skipToPreviousItem() { sendCommand("skipPrevious") }

    private func sendCommand(_ command: String, parameters: [String: String] = [:]) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.sendCommand(command, parameters: parameters) }
            return
        }
        commandID += 1
        var components = URLComponents(url: Self.commandURL.appendingPathComponent(command), resolvingAgainstBaseURL: false)
        components?.queryItems = (parameters.map { URLQueryItem(name: $0.key, value: $0.value) } + [
            URLQueryItem(name: "commandID", value: String(commandID)),
            URLQueryItem(name: "type", value: "music")
        ])
        guard let url = components?.url else { return }
        URLSession.shared.dataTask(with: URLRequest(url: url)).resume()
    }
}

private final class PlexampFallbackPlayer: MusicPlayers.Agent {
    private let plexamp: PlexampTimelinePlayer
    private let fallback: MusicPlayerProtocol
    private var observation: AnyCancellable?

    init(plexamp: PlexampTimelinePlayer, fallback: MusicPlayerProtocol) {
        self.plexamp = plexamp
        self.fallback = fallback
        super.init()
        designatedPlayer = fallback
        observation = plexamp.currentTrackWillChange.sink { [weak self] track in
            guard let self else { return }
            let selected = track == nil ? self.fallback : self.plexamp
            if self.designatedPlayer !== selected { self.designatedPlayer = selected }
        }
    }
}

extension MusicPlayers {
    final class Selected: Agent {
        static let shared = MusicPlayers.Selected()

        private var defaultsObservation: DefaultsObservation?

        private var manualUpdateObservation: AnyCancellable?

        var manualUpdateInterval: TimeInterval = 1.0 {
            didSet {
                scheduleManualUpdate()
            }
        }

        override init() {
            super.init()
            selectPlayer()
            scheduleManualUpdate()
            self.defaultsObservation = defaults.observe(keys: [.preferredPlayerIndex, .useSystemWideNowPlaying, .systemWideNowPlayingAppList]) { [weak self] in
                self?.selectPlayer()
            }
            self.manualUpdateObservation = playbackStateWillChange.sink { [weak self] state in
                if state.isPlaying {
                    self?.scheduleManualUpdate()
                } else {
                    self?.scheduleCanceller?.cancel()
                }
            }
        }

        private func selectPlayer() {
            let idx = defaults[.preferredPlayerIndex]
            if idx == -1 {
                let fallback: MusicPlayerProtocol?
                if defaults[.useSystemWideNowPlaying] {
                    fallback = MusicPlayers.SystemMedia(allowsApplicationBundleIdentifiers: defaults[.systemWideNowPlayingAppList])
                } else {
                    let players = MusicPlayerName.scriptableCases.compactMap(MusicPlayers.Scriptable.init)
                    fallback = MusicPlayers.NowPlaying(players: players)
                }
                if let fallback {
                    let plexamp = PlexampTimelinePlayer()
                    designatedPlayer = PlexampFallbackPlayer(plexamp: plexamp, fallback: fallback)
                } else {
                    designatedPlayer = nil
                }
            } else {
                designatedPlayer = MusicPlayerName(index: idx).flatMap(MusicPlayers.Scriptable.init)
            }
        }

        private var scheduleCanceller: Cancellable?
        func scheduleManualUpdate() {
            scheduleCanceller?.cancel()
            guard manualUpdateInterval > 0 else { return }
            let q = DispatchQueue.global()
            let i: DispatchQueue.SchedulerTimeType.Stride = .seconds(manualUpdateInterval)
            scheduleCanceller = q.schedule(after: q.now.advanced(by: i), interval: i, tolerance: i * 0.1, options: nil) { [unowned self] in
                self.designatedPlayer?.updatePlayerState()
            }
        }
    }
}

extension MusicPlayers.SystemMedia: Then {}
