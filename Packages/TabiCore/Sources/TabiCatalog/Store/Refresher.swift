import Foundation
import GRDB

/// Brings sources up to date, one task per source at a time.
public actor Refresher {
    public static let interval: TimeInterval = 12 * 3600

    private let catalog: Catalog
    private let session: URLSession
    private var running: [Int64: Task<Void, any Error>] = [:]
    public private(set) var activity: Set<Int64> = []
    private var onActivity: (@Sendable (Set<Int64>) -> Void)?

    public init(catalog: Catalog, session: URLSession = Downloader.session) {
        self.catalog = catalog
        self.session = session
    }

    public func observeActivity(_ body: @escaping @Sendable (Set<Int64>) -> Void) {
        onActivity = body
        body(activity)
    }

    /// Joins a refresh that is already running.
    public func refresh(_ id: Int64) async throws { try await refresh(id, onlyGuide: false) }

    private func refresh(_ id: Int64, onlyGuide: Bool) async throws {
        if let task = running[id] { return try await task.value }
        let task = Task { try await self.run(id, onlyGuide: onlyGuide) }
        running[id] = task
        activity.insert(id)
        onActivity?(activity)
        defer {
            running[id] = nil
            activity.remove(id)
            onActivity?(activity)
        }
        try await task.value
    }

    /// Starts over, because the source changed under a running refresh.
    public func restart(_ id: Int64) async throws {
        if let task = running[id] {
            task.cancel()
            _ = await task.result
            // The first caller clears up on its next turn.
            while running[id] == task { await Task.yield() }
        }
        try await refresh(id)
    }

    public func cancel(_ id: Int64) { running[id]?.cancel() }

    /// Refreshes what is older than the interval. Failures are noted on the
    /// source and tried again next time.
    public func refreshDue(interval: TimeInterval = Refresher.interval, now: Date = .now) async {
        func isDue(_ date: Date?) -> Bool { now.timeIntervalSince(date ?? .distantPast) >= interval }
        let sources = (try? await catalog.sources()) ?? []
        await withTaskGroup { group in
            for source in sources {
                let hasGuide = source.customGuideURL != nil || !source.guideURLs.isEmpty
                if isDue(source.refreshedAt) {
                    group.addTask { try? await self.refresh(source.id) }
                } else if hasGuide, isDue(source.guideRefreshedAt) {
                    group.addTask { try? await self.refresh(source.id, onlyGuide: true) }
                }
            }
        }
    }

    private func run(_ id: Int64, onlyGuide: Bool) async throws {
        guard let source = try await catalog.source(id) else { return }
        let importer = Importer(catalog: catalog, source: source), downloader = Downloader(session: session)
        if !onlyGuide { do {
            if let account = source.account {
                try await importer.xtream(XtreamClient(account: account, session: session))
            } else {
                try await importer.playlist(try await load(source, downloader))
            }
        } catch {
            try? await note(error, id)
            throw error
        } }
        guard let updated = try await catalog.source(id) else { return }
        let addresses = updated.customGuideURL.map { [$0] } ?? updated.guideURLs
        // The channels are there; a guide that fails is not worth an error.
        for address in addresses {
            try Task.checkCancellation()
            guard let url = Address.url(address), let data = try? await downloader.data(from: url, headers: [:]) else { continue }
            do { try await Importer(catalog: catalog, source: updated).guide(data) } catch is CatalogError {
                // It answered, with nothing in it. Asking again at every
                // chance would not change that.
                try? await catalog.pool.write { try $0.execute(sql: "UPDATE source SET guideRefreshedAt = ? WHERE id = ?", arguments: [Date.now.unix, id]) }
            }
        }
    }

    /// Off the actor: a file may be on a sleeping server.
    @concurrent private nonisolated func load(_ source: Source, _ downloader: Downloader) async throws -> Data {
        if source.kind == .file, let bookmark = source.bookmark {
            var isStale = false
            let options: URL.BookmarkResolutionOptions
            #if os(macOS)
            options = .withSecurityScope
            #else
            options = []
            #endif
            guard let url = try? URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &isStale) else { throw CatalogError.notFound }
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
            do { return try Data(contentsOf: url) } catch { throw CatalogError.notFound }
        }
        guard let url = Address.url(source.url) else { throw CatalogError.notFound }
        // A bare address may be one endless stream, which never finishes
        // downloading.
        if !["m3u", "m3u8", "php", "gz", "txt"].contains(url.pathExtension.lowercased()), !url.isFileURL {
            let head = try await downloader.head(of: url)
            if Importer.isTransportStream(head) { return head }
        }
        return try XMLTVParser.unpacked(try await downloader.data(from: url, headers: [:]))
    }

    private func note(_ error: any Error, _ id: Int64) async throws {
        guard !(error is CancellationError) else { return }
        let problem: Source.Problem = switch error as? CatalogError {
        case .offline: .offline
        case .unreachable, nil: .unreachable
        case .wrongLogin: .wrongLogin
        case .expired: .expired
        case .notFound: .notFound
        case .server: .server
        case .notAPlaylist: .notAPlaylist
        case .empty: .empty
        }
        try await catalog.pool.write { try $0.execute(sql: "UPDATE source SET problem = ? WHERE id = ?", arguments: [problem.rawValue, id]) }
        catalog.send(.sources)
    }

    /// The episodes of a series, from the provider when they are not here or
    /// are old.
    public func episodes(of series: Series) async throws -> [Episode] {
        let stored = try await catalog.storedEpisodes(of: series.id)
        guard let source = try await catalog.source(series.sourceID), let account = source.account else { return stored }
        let fetchedAt = try await catalog.pool.read { try Int64.fetchOne($0, sql: "SELECT episodesAt FROM series WHERE id = ?", arguments: [series.id]) }
        if !stored.isEmpty, let fetchedAt, Date.now.timeIntervalSince(Date(unix: fetchedAt)) < Self.interval { return stored }
        do {
            try await Importer(catalog: catalog, source: source).episodes(of: series.id, client: XtreamClient(account: account, session: session))
        } catch where !stored.isEmpty { return stored }
        return try await catalog.storedEpisodes(of: series.id)
    }
}
