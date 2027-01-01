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

        var sourceID: Int64 {
            switch self {
            case .channel(let c), .recording(let c, _): c.sourceID
            case .movie(let m): m.sourceID
            case .episode(_, let s): s.sourceID
            }
        }

        var isLive: Bool { if case .channel = self { true } else { false } }
    }

    enum Place: Int, CaseIterable {
        case watch, guide, library

        var title: String {
            switch self {
            case .watch: String(localized: "Watch")
            case .guide: String(localized: "Guide")
            case .library: String(localized: "Library")
            }
        }
    }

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
    /// Why nothing could even be opened; the player never heard of it.
    private var failure: StreamError?
    /// Chosen, but the player still has what was on before.
    private var isTuning = false
    /// Whether what is being tuned opens paused.
    private var opensPaused = false
    /// The last two channels that really played, not those passed on the way.
    private var tunedChannel: Channel?
    private var channelBefore: Channel?
    /// The group `channels` belongs to.
    private var loadedSelection: Catalog.Selection?
    /// The film or episode the player has open.
    private var tunedTitle: Catalog.Title?
    /// Where a recording is about to go on.
    private var seekTarget: TimeInterval?
    private var lastDueCheck = Date.now
    private var recordingOffset: TimeInterval = 0

    private var listeners: [(owner: WeakBox, handler: (Event) -> Void)] = []
    private struct WeakBox { weak var object: AnyObject? }
    private var tuning: Task<Void, Never>?
    private var channelLoad: Task<Void, Never>?
    private var pendingChanges: Set<Catalog.Change> = []
    private var changeTask: Task<Void, Never>?
    private var minute: Timer?
    private var progressTimer: Timer?

    init(catalog: Catalog) {
        self.catalog = catalog
        refresher = Refresher(catalog: catalog)
        selection = Settings.selection
        player.setVolume(Settings.volume, muted: Settings.isMuted)
        if player.volume > 0 { audibleVolume = player.volume }
        player.enhances = Settings.enhances
        player.smoothsMotion = Settings.smoothsMotion
        player.prefersSubtitles = Settings.prefersSubtitles
        player.onEvent = { [weak self] in self?.handle($0) }
        listen()
        scheduleMinute()
        progressTimer = .scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.saveProgress() } }
        progressTimer?.tolerance = 2
    }

    // MARK: State

    /// What to show. A choice counts at once, whatever the player still does
    /// with the one before.
    var state: PlaybackState {
        if now == nil { return .idle }
        if let failure { return .failed(failure) }
        return isTuning ? .opening : player.state
    }

    var isPaused: Bool { isTuning ? opensPaused : player.isPausedByUser }
    /// Whether the play button offers to pause.
    var isRunning: Bool { switch state { case .playing, .buffering, .opening: !isPaused; default: false } }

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
            if state == .ended, !isTuning { finished() }
        case .tracks:
            // Turning captions on or off counts for every channel.
            send(.tracks)
        case .aspect: send(.aspect)
        case .canResume: if !isTuning { retry() }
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
                await markFavorites()
                send(.favorites)
                if selection == .favorites { channels = true }
            case .history:
                send(.history)
                if selection == .recents { channels = true }
            }
        }
        if channels || guide {
            await loadGroups()
            if case .group(let id) = selection, !groups.contains(where: { $0.id == id }) {
                selection = .all
                Settings.selection = .all
            }
            reloadChannels()
            await channelLoad?.value
            await refreshCurrent()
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
        loadedSelection = selection
        hasLoadedChannels = true
        send(.channels)
        if Settings.resumesLastChannel, now == nil, let id = Settings.lastChannel, let channel = try? await catalog.channel(id), !channel.isMissing {
            play(channel, at: .now)
        }
        Task { await refresher.refreshDue(interval: Settings.refreshInterval) }
    }

    private func loadSources() async {
        sources = (try? await catalog.sources()) ?? []
        let ids = Set(sources.map(\.id))
        if let channel = tunedChannel, !ids.contains(channel.sourceID) { tunedChannel = nil }
        if let channel = channelBefore, !ids.contains(channel.sourceID) { channelBefore = nil }
        send(.sources)
    }

    private func markFavorites() async {
        guard let favorites = try? await catalog.channels(in: .favorites) else { return }
        let ids = Set(favorites.map(\.id))
        for index in channels.indices { channels[index].isFavorite = ids.contains(channels[index].id) }
        if var channel = now?.channel { channel.isFavorite = ids.contains(channel.id); update(current: channel) }
    }

    /// The current channel may have got its guide, or another name.
    private func refreshCurrent() async {
        guard let id = now?.channel?.id, let fresh = try? await catalog.channel(id), now?.channel?.id == id else { return }
        update(current: fresh)
    }

    private func update(current channel: Channel) {
        switch now {
        case .channel: now = .channel(channel)
        case .recording(_, let programme): now = .recording(channel, programme)
        default: break
        }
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
            let selection = selection
            var list = (try? await catalog.channels(in: selection)) ?? []
            if selection == .recents, loadedSelection == .recents { list = Self.keepingOrder(of: channels, list) }
            let isNew = await Self.differ(list, channels)
            guard !Task.isCancelled else { return }
            // Keeping the old array tells the views at no cost that nothing
            // in it changed.
            if isNew { channels = list }
            loadedSelection = selection
            hasLoadedChannels = true
            send(.channels)
        }
    }

    /// Watching moves a channel to the top of the recents. Under somebody who
    /// goes through that list, it would swap the same two channels forever.
    private static func keepingOrder(of old: [Channel], _ new: [Channel]) -> [Channel] {
        guard old.count == new.count else { return new }
        let byID = Dictionary(uniqueKeysWithValues: new.map { ($0.id, $0) })
        let kept = old.compactMap { byID[$0.id] }
        return kept.count == new.count ? kept : new
    }

    @concurrent private static func differ(_ a: [Channel], _ b: [Channel]) async -> Bool { a != b }

    // MARK: Watching

    /// Shows the channel at once and connects when no other follows.
    func play(_ channel: Channel, at delay: TuneDelay = .soon) {
        if case .channel(let current) = now, current.id == channel.id, state != .idle {
            if case .failed = state { retry() }
            return
        }
        saveProgress()
        now = .channel(channel)
        programme = nil
        nextProgramme = nil
        tune(channel, after: delay)
        send(.now)
        Task { await updateProgramme() }
        Settings.lastChannel = channel.id
    }

    private func tune(_ channel: Channel, after delay: TuneDelay) {
        tune(after: delay, as: .live) { [catalog] in try await catalog.playable(channel: channel.id) }
    }

    enum TuneDelay { case now, soon }

    /// Plays what is over or still running from its beginning.
    func play(_ programme: Programme, on channel: Channel) {
        guard channel.keeps(programme) else { return play(channel, at: .now) }
        saveProgress()
        now = .recording(channel, programme)
        self.programme = programme
        nextProgramme = nil
        tuneRecording(from: 0, after: .now)
        send(.now)
    }

    /// Providers serve recordings as endless streams without a length, so
    /// moving in one means asking for a later beginning.
    private func tuneRecording(from offset: TimeInterval, after delay: TuneDelay = .soon, keepsPause: Bool = false) {
        guard case .recording(let channel, let programme) = now else { return }
        seekTarget = offset
        tune(after: delay, as: .recording, paused: keepsPause && isPaused) { [catalog] in try await catalog.playable(channel: channel.id, programme: programme, offset: offset) }
    }

    func play(_ movie: Movie) {
        saveProgress()
        now = .movie(movie)
        open(.movie(movie.id))
        show(.watch)
    }

    func play(_ episode: Episode, of series: Series) {
        saveProgress()
        now = .episode(episode, series)
        open(.episode(episode.id))
        show(.watch)
    }

    /// - Parameter position: nil goes on where it was left.
    private func open(_ title: Catalog.Title, at position: TimeInterval? = nil) {
        programme = nil
        nextProgramme = nil
        tune(after: .now, title: title, at: position, as: .movie) { [catalog] in try await catalog.playable(title) }
        send(.now)
    }

    private func tune(after delay: TuneDelay, title: Catalog.Title? = nil, at position: TimeInterval? = nil, as kind: Player.Item.Kind, paused: Bool = false, _ playable: @escaping @Sendable () async throws -> Playable?) {
        tuning?.cancel()
        failure = nil
        isTuning = true
        opensPaused = paused
        if kind != .recording { seekTarget = nil }
        // What still plays belongs to the title before.
        tunedTitle = nil
        tuning = Task {
            if delay == .soon {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            let found = try? await playable()
            var startAt = position ?? 0
            if let title, position == nil { startAt = (try? await catalog.resume(title)) ?? 0 }
            guard !Task.isCancelled else { return }
            guard let found else {
                failure = .notFound
                isTuning = false
                player.stop()
                return send(.state)
            }
            recordingOffset = seekTarget ?? 0
            seekTarget = nil
            tunedTitle = title
            isTuning = false
            player.play(Player.Item(StreamRequest(url: found.url, headers: found.headers), kind: kind, startAt: startAt), paused: opensPaused)
            if let channel = now?.channel, channel.id != tunedChannel?.id { (channelBefore, tunedChannel) = (tunedChannel, channel) }
            // Channels only passed by do not count as watched.
            guard case .channel(let channel) = now else { return }
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            try? await catalog.markWatched(channel.id)
        }
        send(.state)
    }

    func stop() {
        saveProgress()
        tuning?.cancel()
        isTuning = false
        failure = nil
        player.stop()
        tunedTitle = nil
        seekTarget = nil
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

    /// From a channel the one before; from a film, or on the way through the
    /// list, the one that was on.
    private var lastChannel: Channel? { now?.channel?.id == tunedChannel?.id ? channelBefore : tunedChannel }
    func backToLastChannel() { lastChannel.map { play($0, at: .now) } }
    var hasLastChannel: Bool { lastChannel != nil }

    func channel(number: Int) -> Channel? { channels.first { $0.number == number } ?? (number > 0 && number <= channels.count && !channels.contains { $0.number != nil } ? channels[number - 1] : nil) }

    /// Pausing what is not running does nothing; playing it tries again.
    func setPaused(_ paused: Bool) {
        let isOn = switch state { case .failed, .ended, .idle: false; default: true }
        if !isOn ? !paused : isPaused != paused { togglePause() }
    }

    func togglePause() {
        switch state {
        case .failed, .ended: retry()
        case .idle: break
        case _ where isTuning: opensPaused.toggle()
        default: player.setPaused(!player.isPausedByUser)
        }
        send(.state)
    }

    /// Asks the catalog again, because the address or the login may have been
    /// corrected since.
    func retry() {
        // Nil for a title that never opened: the catalog knows where to go on.
        let from: TimeInterval? = state == .ended ? 0 : tunedTitle == nil && now?.channel == nil ? nil : position
        switch now {
        case .recording: tuneRecording(from: from ?? 0, after: .now)
        case .channel(let channel): tune(channel, after: .now)
        case .movie(let movie): open(.movie(movie.id), at: from)
        case .episode(let episode, _): open(.episode(episode.id), at: from)
        case nil: break
        }
    }

    /// Leaves a recording or a delayed picture for what is on right now.
    func goLive() {
        guard let channel = now?.channel else { return }
        if case .recording = now { play(channel, at: .now) } else { tune(channel, after: .now) }
    }

    var isAtLiveEdge: Bool { now?.isLive == true && !isPaused && player.liveDelay < 15 }

    func skip(_ seconds: TimeInterval) {
        guard canSeek else { return }
        seek(to: position + seconds)
    }

    func seek(to time: TimeInterval) {
        guard canSeek, let duration else { return }
        let target = max(0, min(time, duration - 1))
        let reach = player.canSeek ? player.duration.map { recordingShift ... recordingShift + $0 } : nil
        if case .recording(_, let programme) = now, seekTarget != nil || reach?.contains(target) != true {
            // What is still running can be watched up to now.
            tuneRecording(from: min(target, max(0, Date.now.timeIntervalSince(programme.start) - 60)), keepsPause: true)
        } else {
            player.seek(to: target - recordingShift)
        }
        send(.state)
    }

    private var recordingShift: TimeInterval { if case .recording = now { recordingOffset } else { 0 } }

    /// Where playback stands in the programme or the movie.
    var position: TimeInterval { seekTarget ?? player.position + recordingShift }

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

    /// The last one that could be heard, for coming back from zero.
    private var audibleVolume: Float = 0.5
    var isSilent: Bool { player.isMuted || player.volume == 0 }

    /// While the slider moves the volume is not settled: on its way to zero it
    /// passes levels nobody chose.
    func setVolume(_ volume: Float, muted: Bool? = nil, isSettled: Bool = true) {
        player.setVolume(volume, muted: muted ?? (volume > 0 ? false : player.isMuted))
        if player.volume > 0, isSettled { audibleVolume = player.volume }
        Settings.volume = player.volume
        Settings.isMuted = player.isMuted
        send(.volume)
    }

    func toggleMute() { if player.volume == 0 { setVolume(audibleVolume, muted: false) } else { setVolume(player.volume, muted: !player.isMuted) } }

    func toggleEnhance() {
        player.enhances.toggle()
        Settings.enhances = player.enhances
        send(.state)
    }

    func toggleSmoothMotion() {
        player.smoothsMotion.toggle()
        Settings.smoothsMotion = player.smoothsMotion
        send(.state)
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
                // A source that fails is due again at once; four tries an
                // hour are enough.
                if Date.now.timeIntervalSince(self.lastDueCheck) > 900 {
                    self.lastDueCheck = .now
                    Task { await self.refresher.refreshDue(interval: Settings.refreshInterval) }
                }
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

    func saveProgress() {
        guard let title = tunedTitle, player.position > 0, let duration = player.duration else { return }
        let position = player.position
        Task { [catalog] in try? await catalog.setProgress(title, position: position, duration: duration) }
    }

    private func finished() {
        guard let title = tunedTitle else {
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
            // Wherever the person is by now; only choosing one shows it.
            now = .episode(all[index + 1], series)
            open(.episode(all[index + 1].id))
        }
    }

    private func playNext(after programme: Programme, on channel: Channel) {
        Task {
            let following = try? await catalog.programmes([channel.id], from: programme.stop, to: programme.stop.addingTimeInterval(3600))[channel.id]?.first { $0.start >= programme.stop }
            guard case .recording(let current, programme) = now, current.id == channel.id else { return }
            if let following, following.start < .now { play(following, on: channel) } else { goLive() }
        }
    }

    /// Before the app quits: remembers the position and closes the connection.
    func shutDown() async {
        if let title = tunedTitle, player.position > 0, let duration = player.duration { try? await catalog.setProgress(title, position: player.position, duration: duration) }
        tuning?.cancel()
        await player.shutDown()
    }
}

/// Choices that outlive the app. Never holds an address.
@MainActor
enum Settings {
    static var store = UserDefaults.standard

    static func register() {
        store.register(defaults: ["volume": 1.0, "enhances": true, "resumesLastChannel": true, "refreshHours": 12, "guideHour": 180.0])
    }

    static var volume: Float { get { store.float(forKey: "volume") } set { store.set(newValue, forKey: "volume") } }
    static var isMuted: Bool { get { store.bool(forKey: "isMuted") } set { store.set(newValue, forKey: "isMuted") } }
    static var enhances: Bool { get { store.bool(forKey: "enhances") } set { store.set(newValue, forKey: "enhances") } }
    static var smoothsMotion: Bool { get { store.bool(forKey: "smoothsMotion") } set { store.set(newValue, forKey: "smoothsMotion") } }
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
