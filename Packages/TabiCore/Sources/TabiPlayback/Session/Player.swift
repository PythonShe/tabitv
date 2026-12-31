import Foundation
import Network

/// The one player of the app. Picks an engine for each source, keeps at most
/// one connection open, and survives losing the network.
@MainActor
public final class Player {
    public struct Item: Sendable, Equatable {
        public enum Kind: Sendable { case live, recording, movie }

        public var request: StreamRequest
        public var kind: Kind
        public var startAt: TimeInterval

        public init(_ request: StreamRequest, kind: Kind = .live, startAt: TimeInterval = 0) {
            self.request = request
            self.kind = kind
            self.startAt = startAt
        }
    }

    public enum Event: Sendable {
        case state(PlaybackState)
        case tracks(TrackSelection)
        case aspect(Double)
        /// The network is back after a recording failed. Only the app knows
        /// the address of what comes next.
        case canResume
    }

    public let renderer = VideoRenderer()
    public var onEvent: ((Event) -> Void)?

    public private(set) var item: Item?
    public private(set) var state = PlaybackState.idle
    public private(set) var tracks = TrackSelection()
    /// Width over height of the picture as it should be seen.
    public private(set) var aspect = 16.0 / 9

    /// Show captions whenever a channel has them. Set by the user turning
    /// them on or off, and kept across channels.
    public var prefersSubtitles = false
    public private(set) var volume: Float = 1
    public private(set) var isMuted = false

    private var engine: (any PlaybackEngine)?
    private var dualMono = MediaTrack.DualMono.main
    private var settings = FrameProcessor.Settings()
    private var isVisible = true
    private var isPaused = false
    private var generation = 0
    private var opening: Opening?
    /// Sources AVPlayer failed on, so that coming back to one is quick.
    private var needsOwnEngine: Set<URL> = []
    /// Broadcasts the line could not carry a moment ago; AVPlayer adapts.
    private var needsSystemEngine: [URL: Date] = [:]
    /// How often AVPlayer lost its way, and when it last did.
    private var losses: (count: Int, last: Date) = (0, .distantPast)
    /// Closing a connection and opening the next happen here, in order.
    private let transport = DispatchQueue(label: "tabitv.transport", qos: .userInitiated)
    private let monitor = NWPathMonitor()
    private var isOnline = true

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(online: online) }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    deinit { monitor.cancel() }

    // MARK: Control

    public func play(_ item: Item, paused: Bool = false) {
        if item.request.url != self.item?.request.url { losses = (0, .distantPast) }
        self.item = item
        isPaused = paused
        tracks = TrackSelection()
        setState(.opening)
        let url = item.request.url
        load(item, preferring: (needsSystemEngine[url]?.timeIntervalSinceNow ?? -.infinity) > -1800 ? .system : needsOwnEngine.contains(url) ? .stream : nil)
    }

    public func stop() {
        generation += 1
        item = nil
        let previous = opening
        previous?.cancel()
        opening = nil
        let old = engine
        engine = nil
        show(nil)
        transport.async {
            previous?.close()
            old?.stop()
        }
        tracks = TrackSelection()
        setState(.idle)
    }

    /// Stops and waits until the connection is closed.
    public func shutDown() async {
        stop()
        await withCheckedContinuation { done in transport.async { done.resume() } }
    }

    /// Opens the current source again: after a failure, or to get back to
    /// the newest picture of a live channel.
    public func reload() {
        guard var item else { return }
        if item.kind != .live { item.startAt = state == .ended ? 0 : position }
        play(item)
    }

    public func setPaused(_ paused: Bool) {
        guard item != nil, isPaused != paused else { return }
        isPaused = paused
        engine?.setPaused(paused)
    }

    public var isPausedByUser: Bool { isPaused }

    public func seek(to time: TimeInterval) {
        guard var item else { return }
        // An engine that failed or finished has let go of its connection.
        if case .failed = state, item.kind != .live {
            item.startAt = max(0, time)
            play(item)
        } else {
            engine?.seek(to: max(0, time))
        }
    }

    public func selectAudio(_ id: Int, dualMono mode: MediaTrack.DualMono? = nil) {
        if tracks.audio != id { engine?.selectAudio(id) }
        if let mode {
            dualMono = mode
            engine?.setDualMono(mode)
        }
    }

    public func selectSubtitle(_ id: Int?) {
        prefersSubtitles = id != nil
        engine?.selectSubtitle(id)
    }

    public func setVolume(_ volume: Float, muted: Bool) {
        self.volume = max(0, min(1, volume))
        isMuted = muted
        engine?.setVolume(self.volume, muted: muted)
    }

    public var enhances: Bool {
        get { settings.enhance }
        set {
            settings.enhance = newValue
            renderer.setEnhance(newValue)
            feed?.setEnhance(newValue)
            engine?.setSettings(settings)
        }
    }

    /// Height of the picture on screen, in pixels.
    public func setPictureHeight(_ height: Int) {
        guard settings.targetHeight != height else { return }
        settings.targetHeight = height
        engine?.setSettings(settings)
    }

    /// Stops drawing while nobody can see the picture. Sound goes on.
    public func setVisible(_ visible: Bool) {
        isVisible = visible
        engine?.setVisible(visible)
    }

    /// Sends the picture somewhere else than the renderer, for Picture in
    /// Picture; nil brings it back. Playback does not notice.
    public var feed: PictureFeed? {
        didSet {
            guard feed !== oldValue else { return }
            oldValue?.setSource(nil)
            feed?.setEnhance(settings.enhance)
            feed?.setAspect(aspect)
            show(engine)
            engine?.repeatPicture()
        }
    }

    private func show(_ source: (any FrameSource)?) {
        // A picture is handed out once, so there is one taker at a time.
        renderer.setSource(feed == nil ? source : nil)
        feed?.setSource(source)
    }

    /// The Mac woke up, so every open connection is dead.
    public func systemDidWake() { engine?.networkCameBack() }

    // MARK: Reading state

    public var position: TimeInterval { engine?.position ?? item?.startAt ?? 0 }
    public var duration: TimeInterval? { engine?.duration }
    /// Some servers only send a file from its beginning.
    public var canSeek: Bool { engine?.canSeek ?? false }
    public var isLive: Bool { item?.kind == .live && engine?.isLive ?? true }
    public var liveDelay: TimeInterval { engine?.liveDelay ?? 0 }
    public var stats: PlaybackStats { engine?.stats ?? PlaybackStats() }
    var frameSource: (any FrameSource)? { engine }

    // MARK: Loading

    /// The connection being made while finding out what a source is, so that
    /// changing channel again does not wait for it.
    private final class Opening: @unchecked Sendable {
        private let lock = NSLock()
        private var reader: HTTPByteReader?
        private var cancelled = false

        func adopt(_ reader: HTTPByteReader) -> Bool {
            lock.withLock { self.reader = reader; return !cancelled }
        }

        /// Interrupts the connecting; `close` waits for it to be over.
        func cancel() {
            lock.withLock { cancelled = true }
            DispatchQueue.global(qos: .userInitiated).async { self.close() }
        }

        func close() { lock.withLock { reader }?.close() }

        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    private enum Route { case system, stream }

    private func load(_ item: Item, preferring route: Route?) {
        generation += 1
        let current = generation
        let previous = opening
        previous?.cancel()
        let opening = Opening()
        self.opening = opening
        let old = engine
        engine = nil
        show(nil)
        let subtitles = prefersSubtitles, losses = losses.count
        transport.async {
            previous?.close()
            old?.stop()
            guard !opening.isCancelled else { return }
            var result = Self.makeEngine(for: item, route: route, subtitles: subtitles, losses: losses, opening: opening)
            // A provider needs a moment to notice that the last connection is
            // gone, and AVPlayer does not say when it closed its own.
            for delay in [0.5, 1] where current > 1 {
                guard case .failure(.denied) = result, !opening.isCancelled else { break }
                Thread.sleep(forTimeInterval: delay)
                result = Self.makeEngine(for: item, route: route, subtitles: subtitles, losses: losses, opening: opening)
            }
            Task { @MainActor in
                guard current == self.generation else {
                    if case .success(let engine) = result { self.transport.async { engine.stop() } }
                    return
                }
                switch result {
                case .success(let engine): self.adopt(engine)
                case .failure(let error): self.setState(.failed(error))
                }
            }
        }
    }

    private nonisolated static func makeEngine(for item: Item, route: Route?, subtitles: Bool, losses: Int,
                                               opening: Opening) -> Result<any PlaybackEngine, StreamError> {
        let request = item.request, isLive = item.kind == .live
        func stream(_ opened: (reader: HTTPByteReader, response: HTTPByteReader.Response)? = nil) -> any PlaybackEngine {
            StreamEngine(request: request, isLive: isLive, startAt: item.startAt, prefersSubtitles: subtitles, opened: opened)
        }
        func system() -> any PlaybackEngine {
            // Every attempt interrupts the sound, so they get rarer and stop.
            SystemEngine(request: request, isLive: isLive, startAt: item.startAt, prefersSubtitles: subtitles,
                         lossPatience: losses < 3 ? 6 * pow(2, Double(losses)) : .infinity, hadPicture: losses > 0)
        }
        if route == .system { return .success(system()) }
        guard route == nil, ["http", "https"].contains(request.url.scheme?.lowercased()) else { return .success(stream()) }
        let reader = HTTPByteReader(request: request, kind: isLive ? nil : .finite)
        guard opening.adopt(reader) else { return .failure(.cancelled) }
        do throws(StreamError) {
            let response = try reader.open()
            // Playlists are small; reading all of it shows the codecs too.
            let head = try reader.peek(2048)
            let kind = SourceSniffer.kind(of: head)
            switch kind {
            case .hls:
                let playlist = String(decoding: try reader.peek(256 << 10), as: UTF8.self)
                reader.close()
                if let broadcast = SourceSniffer.broadcast(in: playlist, at: response.url) {
                    let engine = StreamEngine(request: StreamRequest(url: broadcast.url, headers: request.headers), isLive: isLive, startAt: item.startAt, prefersSubtitles: subtitles)
                    engine.hasOtherVersion = broadcast.hasOther
                    return .success(engine)
                }
                return .success(system())
            case .webPage:
                reader.close()
                return .failure(.notAStream)
            case .transportStream, .scrambled:
                if SourceSniffer.kind(of: try reader.peek(SourceSniffer.peekSize)) == .scrambled {
                    reader.close()
                    return .failure(.protected)
                }
                return .success(stream((reader, response)))
            case .other:
                return .success(stream((reader, response)))
            }
        } catch {
            reader.close()
            return .failure(error)
        }
    }

    private func adopt(_ engine: any PlaybackEngine) {
        self.engine = engine
        let current = generation
        engine.setVolume(volume, muted: isMuted)
        engine.setSettings(settings)
        engine.setVisible(isVisible)
        engine.setDualMono(dualMono)
        show(engine)
        engine.start { [weak self] event in
            Task { @MainActor in
                guard let self, current == self.generation else { return }
                self.handle(event)
            }
        }
        if isPaused { engine.setPaused(true) }
    }

    private func handle(_ event: EngineEvent) {
        switch event {
        case .state(let new):
            if case .failed(let error) = new, fallBack(after: error) { return }
            if case .buffering = new, state == .playing, adaptAfterStall() { return }
            setState(new)
        case .tracks(let selection):
            tracks = selection
            onEvent?(.tracks(selection))
        case .aspect(let value):
            aspect = value
            feed?.setAspect(value)
            onEvent?(.aspect(value))
        case .derailed: rerail()
        }
    }

    /// AVPlayer refuses some playlists our engine can play, and plays
    /// interlaced video without ever handing out a picture.
    private func fallBack(after error: StreamError) -> Bool {
        if (engine as? StreamEngine)?.hasOtherVersion == true { return state == .opening && isOnline && error != .offline && adapt() }
        guard let system = engine as? SystemEngine, !system.hasShownPicture, let item, error == .unsupported || error == .unreachable || error == .timedOut else { return false }
        needsOwnEngine.insert(item.request.url)
        load(item, preferring: .stream)
        return true
    }

    /// The broadcast needs a line three times as fast as the other versions.
    private func adaptAfterStall() -> Bool {
        // The engine counts what it ran out of, not seeks or outages, and
        // forgets one after two calm minutes.
        guard let own = engine as? StreamEngine, own.hasOtherVersion, own.stats.stalls >= 3, isOnline else { return false }
        return adapt()
    }

    private func adapt() -> Bool {
        guard var item else { return false }
        if item.kind != .live { item.startAt = position }
        needsSystemEngine[item.request.url] = .now
        setState(.buffering(reconnecting: true))
        load(item, preferring: .system)
        return true
    }

    private func rerail() {
        guard var item else { return }
        // Two calm minutes make it a new problem.
        losses = (losses.last.timeIntervalSinceNow < -120 ? 1 : losses.count + 1, .now)
        if item.kind != .live { item.startAt = position }
        setState(.buffering(reconnecting: true))
        load(item, preferring: .system)
    }

    private func setState(_ new: PlaybackState) {
        guard state != new else { return }
        state = new
        onEvent?(.state(new))
    }

    private func networkChanged(online: Bool) {
        defer { isOnline = online }
        guard online, !isOnline else { return }
        // Another network may well carry them.
        needsSystemEngine = [:]
        if case .failed(let error) = state, error.isTransient {
            if item?.kind == .recording { onEvent?(.canResume) } else { reload() }
        } else { engine?.networkCameBack() }
    }
}
