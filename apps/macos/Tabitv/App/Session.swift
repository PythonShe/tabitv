import AppKit
import TabiCatalog
import TabiPlayback

/// What is playing, which list it came from, and everything that acts on it.
/// Views read from here and listen for events; none of them talks to another.
@MainActor
final class Session {
    enum Now: Equatable {
        case channel(Channel)
        case recording(Channel, Programme)
        case movie(Movie)
        case episode(Episode, Series)

        var channel: Channel? {
            switch self {
            case .channel(let c), .recording(let c, _): c
            case .movie, .episode: nil
            }
        }

        var isLive: Bool { if case .channel = self { true } else { false } }
    }

    enum Place: Int { case watch, guide, library }

    enum Event {
        /// Something else is on, or about to be.
        case now
        /// The programme on the current channel changed or became known.
        case programme
        case state
        case tracks
        case aspect
        case place
        /// The selected group or its channels changed.
        case channels
        case favorites
        case guide
        case library
        case history
        case sources
        case activity
        case volume
        case minute
    }

    let catalog: Catalog
    let refresher: Refresher
    let player = Player()

    private(set) var now: Now?
    /// What is on the current channel; follows the clock.
    private(set) var programme: Programme?
    private(set) var nextProgramme: Programme?
    private(set) var place = Place.watch
    private(set) var selection: Catalog.Selection
    private(set) var channels: [Channel] = []
    private(set) var hasLoadedChannels = false
    private(set) var groups: [ChannelGroup] = []
    private(set) var sources: [Source] = []
    private(set) var activity: Set<Int64> = []
    private var lastChannel: Channel?
    private var recordingOffset: TimeInterval = 0

    private var listeners: [(owner: WeakBox, handler: (Event) -> Void)] = []
    private struct WeakBox { weak var object: AnyObject? }
    private var tuning: Task<Void, Never>?
    private var channelLoad: Task<Void, Never>?
    private var pendingChanges: Set<Catalog.Change> = []
    private var changeTask: Task<Void, Never>?
    private var minute: Timer?
    private var progressTimer: Timer?

    init(directory: URL) throws {
        catalog = try Catalog(directory: directory)
        refresher = Refresher(catalog: catalog)
        selection = Settings.selection
        player.setVolume(Settings.volume, muted: Settings.isMuted)
        player.enhances = Settings.enhances
        player.prefersSubtitles = Settings.prefersSubtitles
        player.onEvent = { [weak self] in self?.handle($0) }
        listen()
        scheduleMinute()
        progressTimer = .scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.saveProgress() } }
        progressTimer?.tolerance = 2
    }

    // MARK: Events

    func observe(_ owner: AnyObject, _ handler: @escaping (Event) -> Void) {
        listeners.removeAll { $0.owner.object == nil }
        listeners.append((WeakBox(object: owner), handler))
    }

    private func send(_ event: Event) { for listener in listeners where listener.owner.object != nil { listener.handler(event) } }

    private func handle(_ event: Player.Event) {
        switch event {
        case .state(let state):
            send(.state)
            if state == .ended { finished() }
        case .tracks:
            // Turning captions on or off counts for every channel.
            send(.tracks)
        case .aspect: send(.aspect)
        }
    }

    private func listen() {
        let changes = catalog.changes()
        Task { [weak self] in
            for await change in changes {
                guard let self else { return }
                pendingChanges.insert(change)
                // An import reports every batch; the lists follow at a pace
                // people can read.
                if changeTask == nil {
                    changeTask = Task {
                        try? await Task.sleep(for: .milliseconds(250))
                        await self.applyChanges()
                    }
                }
            }
        }
        Task { [weak self] in
            guard let refresher = self?.refresher else { return }
            await refresher.observeActivity { active in
                Task { @MainActor in
                    self?.activity = active
                    self?.send(.activity)
                }
            }
        }
    }

    private func applyChanges() async {
        let changes = pendingChanges
        pendingChanges = []
        changeTask = nil
        var channels = false, guide = false, library = false
        for change in changes {
            switch change {
            case .sources: await loadSources()
            case .channels: channels = true
            case .guide: guide = true
            case .library: library = true
            case .favorites:
                send(.favorites)
                if selection == .favorites { channels = true }
            case .history:
                send(.history)
                if selection == .recents { channels = true }
            }
        }
        if channels || guide {
            await loadGroups()
            reloadChannels()
        }
        if guide {
            await updateProgramme()
            send(.guide)
        }
        if library { send(.library) }
    }

    // MARK: Lists

    func load() async {
        await loadSources()
        await loadGroups()
        if case .group(let id) = selection, !groups.contains(where: { $0.id == id }) { selection = .all }
        channels = (try? await catalog.channels(in: selection)) ?? []
        hasLoadedChannels = true
        send(.channels)
        if Settings.resumesLastChannel, now == nil, let id = Settings.lastChannel, let channel = try? await catalog.channel(id), !channel.isMissing {
            play(channel, at: .now)
        }
        Task { await refresher.refreshDue(interval: Settings.refreshInterval) }
    }

    private func loadSources() async {
        sources = (try? await catalog.sources()) ?? []
        send(.sources)
    }

    private func loadGroups() async { groups = (try? await catalog.groups()) ?? [] }

    func select(_ selection: Catalog.Selection) {
        guard self.selection != selection else { return }
        self.selection = selection
        Settings.selection = selection
        reloadChannels()
    }

    var selectionName: String {
        switch selection {
        case .all: String(localized: "All Channels")
        case .favorites: String(localized: "Favorites")
        case .recents: String(localized: "Recents")
        case .group(let id): groups.first { $0.id == id }?.name ?? String(localized: "All Channels")
        }
    }

    private func reloadChannels() {
        channelLoad?.cancel()
        channelLoad = Task {
            let list = (try? await catalog.channels(in: selection)) ?? []
            guard !Task.isCancelled else { return }
            channels = list
            hasLoadedChannels = true
            if let current = now?.channel, let fresh = list.first(where: { $0.id == current.id }), case .channel = now { now = .channel(fresh) }
            send(.channels)
        }
    }

    // MARK: Watching

    /// Shows the channel at once and connects when no other follows.
    func play(_ channel: Channel, at delay: TuneDelay = .soon) {
        if case .channel(let current) = now, current.id == channel.id, player.state != .idle {
            if case .failed = player.state { player.reload() }
            return
        }
        saveProgress()
        if let old = now?.channel, old.id != channel.id { lastChannel = old }
        now = .channel(channel)
        programme = nil
        nextProgramme = nil
        send(.now)
        Task { await updateProgramme() }
        tune(after: delay, as: .live) { [catalog] in try await catalog.playable(channel: channel.id) }
        Settings.lastChannel = channel.id
    }

    enum TuneDelay { case now, soon }

    /// Plays what is over or still running from its beginning.
    func play(_ programme: Programme, on channel: Channel) {
        guard programme.start < .now, channel.catchupDays > 0 else { return play(channel, at: .now) }
        saveProgress()
        now = .recording(channel, programme)
        self.programme = programme
        nextProgramme = nil
        send(.now)
        tuneRecording(from: 0)
    }

    /// Providers serve recordings as endless streams without a length, so
    /// moving in one means asking for a later beginning.
    private func tuneRecording(from offset: TimeInterval) {
        guard case .recording(let channel, let programme) = now else { return }
        recordingOffset = offset
        tune(after: .now, as: .recording) { [catalog] in try await catalog.playable(channel: channel.id, programme: programme, offset: offset) }
    }

    func play(_ movie: Movie) {
        saveProgress()
        now = .movie(movie)
        clearProgramme()
        tune(after: .now, startAt: movie.resume, as: .movie) { [catalog] in try await catalog.playable(.movie(movie.id)) }
    }

    func play(_ episode: Episode, of series: Series) {
        saveProgress()
        now = .episode(episode, series)
        clearProgramme()
        tune(after: .now, startAt: episode.resume, as: .movie) { [catalog] in try await catalog.playable(.episode(episode.id)) }
    }

    private func clearProgramme() {
        programme = nil
        nextProgramme = nil
        send(.now)
        show(.watch)
    }

    private func tune(after delay: TuneDelay, startAt: TimeInterval = 0, as kind: Player.Item.Kind, _ playable: @escaping @Sendable () async throws -> Playable?) {
        tuning?.cancel()
        tuning = Task {
            if delay == .soon {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            guard let found = try? await playable(), !Task.isCancelled else { return }
            player.play(Player.Item(StreamRequest(url: found.url, headers: found.headers), kind: kind, startAt: startAt))
            // Channels only passed by do not count as watched.
            guard case .channel(let channel) = now else { return }
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            try? await catalog.markWatched(channel.id)
        }
    }

    func stop() {
        saveProgress()
        tuning?.cancel()
        player.stop()
        now = nil
        programme = nil
        nextProgramme = nil
        send(.now)
    }

    /// Up and down in the list on screen.
    func step(_ offset: Int) {
        guard !channels.isEmpty else { return }
        let index = now?.channel.flatMap { current in channels.firstIndex { $0.id == current.id } }
        let target = index.map { ($0 + offset + channels.count) % channels.count } ?? (offset > 0 ? 0 : channels.count - 1)
        play(channels[target])
    }

    func backToLastChannel() { lastChannel.map { play($0, at: .now) } }
    var hasLastChannel: Bool { lastChannel != nil }

    func channel(number: Int) -> Channel? { channels.first { $0.number == number } ?? (number > 0 && number <= channels.count && !channels.contains { $0.number != nil } ? channels[number - 1] : nil) }

    func togglePause() {
        switch player.state {
        case .failed, .ended: retry()
        case .idle: if case .channel(let c)? = now { now = nil; play(c, at: .now) }
        default: player.setPaused(!player.isPausedByUser)
        }
        send(.state)
    }

    func retry() { player.reload() }

    /// Leaves a recording or a delayed picture for what is on right now.
    func goLive() {
        guard let channel = now?.channel else { return }
        if case .recording = now { now = nil; play(channel, at: .now) } else { player.reload() }
    }

    var isAtLiveEdge: Bool { now?.isLive == true && !player.isPausedByUser && player.liveDelay < 15 }

    func skip(_ seconds: TimeInterval) {
        guard canSeek else { return }
        seek(to: position + seconds)
    }

    func seek(to time: TimeInterval) {
        guard canSeek, let duration else { return }
        let target = max(0, min(time, duration - 1))
        if case .recording(_, let programme) = now, player.duration == nil {
            // What is still running can be watched up to now.
            tuneRecording(from: min(target, max(0, Date.now.timeIntervalSince(programme.start) - 60)))
        } else {
            player.seek(to: target - recordingShift)
        }
        send(.state)
    }

    private var recordingShift: TimeInterval { if case .recording = now { recordingOffset } else { 0 } }

    /// Where playback stands in the programme or the movie.
    var position: TimeInterval { player.position + recordingShift }

    var duration: TimeInterval? {
        switch now {
        case .recording(_, let programme): programme.stop.timeIntervalSince(programme.start)
        case .movie, .episode: player.duration
        case .channel, nil: nil
        }
    }

    /// A recording starts again at any time; a file needs a server that can.
    var canSeek: Bool { if case .recording = now { true } else { duration != nil && player.canSeek } }

    func toggleFavorite(_ channel: Channel) { Task { try? await catalog.setFavorite(channel.id, !channel.isFavorite) } }

    func show(_ place: Place) {
        guard self.place != place else { return }
        self.place = place
        send(.place)
    }

    // MARK: Sound and picture

    func setVolume(_ volume: Float, muted: Bool? = nil) {
        player.setVolume(volume, muted: muted ?? (volume > 0 ? false : player.isMuted))
        Settings.volume = player.volume
        Settings.isMuted = player.isMuted
        send(.volume)
    }

    func toggleMute() { setVolume(player.volume, muted: !player.isMuted) }

    func toggleEnhance() {
        player.enhances.toggle()
        Settings.enhances = player.enhances
    }

    func selectSubtitle(_ id: Int?) {
        player.selectSubtitle(id)
        Settings.prefersSubtitles = id != nil
    }

    // MARK: Time

    private func scheduleMinute() {
        minute?.invalidate()
        let next = Date(timeIntervalSinceReferenceDate: (Date.now.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60 + 60.2)
        let timer = Timer(fire: next, interval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.updateProgramme() }
                self.send(.minute)
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        minute = timer
    }

    private func updateProgramme() async {
        guard case .channel(let channel) = now, let found = try? await catalog.nowAndNext([channel.id])[channel.id],
              case .channel(let still) = now, still.id == channel.id, found.now != programme || found.next != nextProgramme else { return }
        programme = found.now
        nextProgramme = found.next
        send(.programme)
    }

    func systemDidWake() {
        scheduleMinute()
        player.systemDidWake()
        Task {
            await updateProgramme()
            send(.minute)
            await refresher.refreshDue(interval: Settings.refreshInterval)
        }
    }

    // MARK: Resume

    private var title: Catalog.Title? {
        switch now {
        case .movie(let m): .movie(m.id)
        case .episode(let e, _): .episode(e.id)
        default: nil
        }
    }

    func saveProgress() {
        guard let title, player.position > 0, let duration = player.duration else { return }
        let position = player.position
        Task { [catalog] in try? await catalog.setProgress(title, position: position, duration: duration) }
    }

    private func finished() {
        guard let title else {
            // What follows a recording is on the same channel.
            if case .recording(let channel, let programme) = now { playNext(after: programme, on: channel) }
            return
        }
        let duration = player.duration ?? 1
        Task { [catalog] in try? await catalog.setProgress(title, position: duration, duration: duration) }
        guard case .episode(let episode, let series) = now else { return }
        Task {
            let all = (try? await catalog.storedEpisodes(of: series.id)) ?? []
            guard let index = all.firstIndex(where: { $0.id == episode.id }), index + 1 < all.count, now == .episode(episode, series) else { return }
            play(all[index + 1], of: series)
        }
    }

    private func playNext(after programme: Programme, on channel: Channel) {
        Task {
            let following = try? await catalog.programmes([channel.id], from: programme.stop, to: programme.stop.addingTimeInterval(3600))[channel.id]?.first { $0.start >= programme.stop }
            guard now == .recording(channel, programme) else { return }
            if let following, following.start < .now { play(following, on: channel) } else { goLive() }
        }
    }

    /// Before the app quits: remembers the position and closes the connection.
    func shutDown() async {
        if let title, player.position > 0, let duration = player.duration { try? await catalog.setProgress(title, position: player.position, duration: duration) }
        tuning?.cancel()
        await player.shutDown()
    }
}

/// Choices that outlive the app. Never holds an address.
@MainActor
enum Settings {
    private static let store = UserDefaults.standard

    static func register() {
        store.register(defaults: ["volume": 1.0, "enhances": true, "resumesLastChannel": true, "refreshHours": 12, "guideHour": 180.0])
    }

    static var volume: Float { get { store.float(forKey: "volume") } set { store.set(newValue, forKey: "volume") } }
    static var isMuted: Bool { get { store.bool(forKey: "isMuted") } set { store.set(newValue, forKey: "isMuted") } }
    static var enhances: Bool { get { store.bool(forKey: "enhances") } set { store.set(newValue, forKey: "enhances") } }
    static var prefersSubtitles: Bool { get { store.bool(forKey: "prefersSubtitles") } set { store.set(newValue, forKey: "prefersSubtitles") } }
    static var resumesLastChannel: Bool { get { store.bool(forKey: "resumesLastChannel") } set { store.set(newValue, forKey: "resumesLastChannel") } }
    static var refreshHours: Int { get { store.integer(forKey: "refreshHours") } set { store.set(newValue, forKey: "refreshHours") } }
    static var refreshInterval: TimeInterval { TimeInterval(max(1, refreshHours)) * 3600 }
    static var guideHour: Double { get { store.double(forKey: "guideHour") } set { store.set(newValue, forKey: "guideHour") } }
    static var lastChannel: Int64? { get { (store.object(forKey: "lastChannel") as? NSNumber)?.int64Value } set { store.set(newValue, forKey: "lastChannel") } }
    static var selection: Catalog.Selection {
        get { store.data(forKey: "selection").flatMap { try? JSONDecoder().decode(Catalog.Selection.self, from: $0) } ?? .all }
        set { store.set(try? JSONEncoder().encode(newValue), forKey: "selection") }
    }
}
