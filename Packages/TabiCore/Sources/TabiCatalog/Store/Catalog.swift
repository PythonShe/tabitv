import Foundation
import GRDB
import Synchronization

/// The channels, guide and library of all sources, kept in one database.
///
/// Every call is asynchronous: the main thread never waits for the disk.
public final class Catalog: Sendable {
    public enum Change: Sendable, Hashable {
        case sources
        case channels(source: Int64)
        case guide(source: Int64)
        case library(source: Int64)
        case favorites
        case history
    }

    public enum Selection: Sendable, Hashable, Codable {
        case all
        case favorites
        case recents
        case group(Int64)
    }

    let pool: DatabasePool
    private let listeners = Mutex<[UUID: AsyncStream<Change>.Continuation]>([:])

    /// Opens the store away from the caller's thread; it may have to migrate.
    @concurrent public static func open(_ directory: URL) async throws -> Catalog { try Catalog(directory: directory) }

    /// - Parameter directory: is created if needed. Only its owner can read
    ///   the database, which holds the logins of the sources.
    public init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let path = directory.appending(path: "catalog.sqlite").path
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        var config = Configuration()
        config.label = "tabitv.catalog"
        config.maximumReaderCount = 4
        // SQL in error messages would carry addresses.
        config.publicStatementArguments = false
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA mmap_size = 268435456")
        }
        pool = try DatabasePool(path: path, configuration: config)
        try Schema.migrator.migrate(pool)
        // Nothing gives space back by itself after a source is removed.
        try? pool.write { try $0.execute(sql: "PRAGMA optimize") }
    }

    public func changes() -> AsyncStream<Change> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Change.self)
        listeners.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in self?.listeners.withLock { _ = $0.removeValue(forKey: id) } }
        return stream
    }

    func send(_ change: Change) { listeners.withLock { $0.values.forEach { $0.yield(change) } } }

    // MARK: Sources

    public func sources() async throws -> [Source] {
        try await pool.read { try Source.fetchAll($0, sql: "SELECT * FROM source ORDER BY id") }
    }

    public func source(_ id: Int64) async throws -> Source? {
        try await pool.read { try Source.fetchOne($0, sql: "SELECT * FROM source WHERE id = ?", arguments: [id]) }
    }

    @discardableResult
    public func add(_ source: Source) async throws -> Source {
        let id = try await pool.write { db in
            try db.execute(sql: "INSERT INTO source (kind, name, url, username, password, bookmark, customGuideURL) VALUES (?, ?, ?, ?, ?, ?, ?)",
                           arguments: [source.kind.rawValue, source.name, source.url, source.username, source.password, source.bookmark, source.customGuideURL])
            return db.lastInsertedRowID
        }
        send(.sources)
        var added = source
        added.id = id
        return added
    }

    /// Saves what the user may edit.
    public func update(_ source: Source) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE source SET name = ?, url = ?, username = ?, password = ?, bookmark = ?, customGuideURL = ? WHERE id = ?",
                           arguments: [source.name, source.url, source.username, source.password, source.bookmark, source.customGuideURL, source.id])
        }
        send(.sources)
    }

    public func remove(source id: Int64) async throws {
        try await pool.write { try $0.execute(sql: "DELETE FROM source WHERE id = ?", arguments: [id]) }
        for change in [Change.sources, .channels(source: id), .guide(source: id), .library(source: id), .favorites, .history] { send(change) }
    }

    // MARK: Channels

    public func groups() async throws -> [ChannelGroup] {
        try await pool.read { db in
            try ChannelGroup.fetchAll(db, sql: """
            SELECT g.id, g.sourceID, g.name, count(*) AS count FROM channelGroup g JOIN channel c ON c.groupID = g.id AND NOT c.isMissing
            GROUP BY g.id ORDER BY g.sourceID, g.position
            """)
        }
    }

    public func channels(in selection: Selection) async throws -> [Channel] {
        try await pool.read { db in
            let select = "SELECT \(Channel.columns) FROM channel c "
            return switch selection {
            case .all: try Channel.fetchAll(db, sql: select + "WHERE NOT c.isMissing ORDER BY c.sourceID, c.position")
            case .favorites: try Channel.fetchAll(db, sql: select + "WHERE c.favoriteAt IS NOT NULL ORDER BY c.favoriteAt")
            case .recents: try Channel.fetchAll(db, sql: select + "WHERE c.watchedAt IS NOT NULL AND NOT c.isMissing ORDER BY c.watchedAt DESC LIMIT 50")
            case let .group(id): try Channel.fetchAll(db, sql: select + "WHERE c.groupID = ? AND NOT c.isMissing ORDER BY c.position", arguments: [id])
            }
        }
    }

    public func channel(_ id: Int64) async throws -> Channel? {
        try await pool.read { try Channel.fetchOne($0, sql: "SELECT \(Channel.columns) FROM channel c WHERE c.id = ?", arguments: [id]) }
    }

    public func setFavorite(_ id: Int64, _ favorite: Bool) async throws {
        try await pool.write { db in
            // Counting up keeps the order even within one second.
            try db.execute(sql: favorite
                ? "UPDATE channel SET favoriteAt = (SELECT coalesce(max(favoriteAt), 0) + 1 FROM channel) WHERE id = ? AND favoriteAt IS NULL"
                : "UPDATE channel SET favoriteAt = NULL WHERE id = ?", arguments: [id])
        }
        send(.favorites)
    }

    /// Puts the favorites into the given order.
    public func sortFavorites(_ ids: [Int64]) async throws {
        try await pool.write { db in
            for (index, id) in ids.enumerated() {
                try db.execute(sql: "UPDATE channel SET favoriteAt = ? WHERE id = ? AND favoriteAt IS NOT NULL", arguments: [index + 1, id])
            }
        }
        send(.favorites)
    }

    public func markWatched(_ id: Int64, at date: Date = .now) async throws {
        try await pool.write { try $0.execute(sql: "UPDATE channel SET watchedAt = ? WHERE id = ?", arguments: [Int64(date.timeIntervalSince1970 * 1_000_000), id]) }
        send(.history)
    }

    public func clearRecents() async throws {
        try await pool.write { try $0.execute(sql: "UPDATE channel SET watchedAt = NULL WHERE watchedAt IS NOT NULL") }
        send(.history)
    }

    // MARK: Guide

    /// What is on now and what follows, for the given channels.
    public func nowAndNext(_ channels: [Int64], at date: Date = .now) async throws -> [Int64: (now: Programme?, next: Programme?)] {
        try await pool.read { db in
            let guide = try db.cachedStatement(sql: "SELECT guideChannelID, guideShift FROM channel WHERE id = ? AND guideChannelID IS NOT NULL")
            let current = try db.cachedStatement(sql: "SELECT * FROM programme WHERE guideChannelID = ? AND start <= ? ORDER BY start DESC LIMIT 1")
            let next = try db.cachedStatement(sql: "SELECT * FROM programme WHERE guideChannelID = ? AND start > ? ORDER BY start LIMIT 1")
            var result: [Int64: (now: Programme?, next: Programme?)] = [:]
            for id in channels {
                guard let row = try Row.fetchOne(guide, arguments: [id]) else { continue }
                let key: Int64 = row["guideChannelID"], shift: Double = row["guideShift"]
                let time = date.addingTimeInterval(-shift * 3600).unix
                let on = try Row.fetchOne(current, arguments: [key, time]).map { Programme(row: $0, shift: shift) }
                let following = try Row.fetchOne(next, arguments: [key, time]).map { Programme(row: $0, shift: shift) }
                result[id] = (on.flatMap { $0.stop > date ? $0 : nil }, following)
            }
            return result
        }
    }

    /// Programmes that touch the interval, in order, without overlaps.
    public func programmes(_ channels: [Int64], from: Date, to: Date) async throws -> [Int64: [Programme]] {
        try await pool.read { db in
            let guide = try db.cachedStatement(sql: "SELECT guideChannelID, guideShift FROM channel WHERE id = ? AND guideChannelID IS NOT NULL")
            // One step back finds what was already running.
            let list = try db.cachedStatement(sql: """
            SELECT * FROM programme WHERE guideChannelID = ?1 AND start < ?3
            AND start >= coalesce((SELECT max(start) FROM programme WHERE guideChannelID = ?1 AND start <= ?2), ?2) AND stop > ?2 ORDER BY start
            """)
            var result: [Int64: [Programme]] = [:]
            for id in channels {
                guard let row = try Row.fetchOne(guide, arguments: [id]) else { continue }
                let shift: Double = row["guideShift"]
                result[id] = try Row.fetchAll(list, arguments: [row["guideChannelID"] as Int64, from.addingTimeInterval(-shift * 3600).unix, to.addingTimeInterval(-shift * 3600).unix])
                    .map { Programme(row: $0, shift: shift) }
            }
            return result
        }
    }

    // MARK: Library

    public func movieCategories() async throws -> [String] { try await categories("movie") }
    public func seriesCategories() async throws -> [String] { try await categories("series") }

    private func categories(_ table: String) async throws -> [String] {
        try await pool.read { try String.fetchAll($0, sql: "SELECT category FROM \(table) WHERE category IS NOT NULL GROUP BY category ORDER BY min(sourceID), min(position)") }
    }

    public func movies(category: String? = nil) async throws -> [Movie] {
        try await pool.read { try Movie.fetchAll($0, sql: "SELECT * FROM movie WHERE ?1 IS NULL OR category = ?1 ORDER BY sourceID, position", arguments: [category]) }
    }

    public func series(category: String? = nil) async throws -> [Series] {
        try await pool.read { try Series.fetchAll($0, sql: "SELECT * FROM series WHERE ?1 IS NULL OR category = ?1 ORDER BY sourceID, position", arguments: [category]) }
    }

    public func storedEpisodes(of series: Int64) async throws -> [Episode] {
        try await pool.read { try Episode.fetchAll($0, sql: "SELECT * FROM episode WHERE seriesID = ? ORDER BY season, number, id", arguments: [series]) }
    }

    public func unfinished(limit: Int = 20) async throws -> [Unfinished] {
        try await pool.read { db in
            let movies = try Row.fetchAll(db, sql: "SELECT * FROM movie WHERE resume > 0 ORDER BY watchedAt DESC LIMIT ?", arguments: [limit])
                .map { (at: $0["watchedAt"] as Int64? ?? 0, item: Unfinished.movie(Movie(row: $0))) }
            // One entry per series: the episode watched last.
            let episodes = try Row.fetchAll(db, sql: """
            SELECT *, max(watchedAt) FROM episode WHERE resume > 0 GROUP BY seriesID ORDER BY watchedAt DESC LIMIT ?
            """, arguments: [limit]).compactMap { row -> (at: Int64, item: Unfinished)? in
                let episode = Episode(row: row)
                guard let series = try Series.fetchOne(db, sql: "SELECT * FROM series WHERE id = ?", arguments: [episode.seriesID]) else { return nil }
                return (row["watchedAt"] ?? 0, .episode(episode, series))
            }
            return (movies + episodes).sorted { $0.at > $1.at }.prefix(limit).map(\.item)
        }
    }

    public enum Title: Sendable, Hashable { case movie(Int64), episode(Int64) }

    /// Where to go on. Lists on screen may not know it yet.
    public func resume(_ title: Title) async throws -> Double {
        let (table, id) = switch title {
        case let .movie(id): ("movie", id)
        case let .episode(id): ("episode", id)
        }
        return try await pool.read { try Double.fetchOne($0, sql: "SELECT resume FROM \(table) WHERE id = ?", arguments: [id]) ?? 0 }
    }

    /// Remembers where to go on. The first minute and the credits do not count.
    public func setProgress(_ title: Title, position: Double, duration: Double?) async throws {
        let isOver = duration.map { $0 > 0 && position > max($0 * 0.95, $0 - 300) } ?? false
        let resume = isOver || position < 60 ? 0 : position
        let (table, id) = switch title {
        case let .movie(id): ("movie", id)
        case let .episode(id): ("episode", id)
        }
        try await pool.write { db in
            try db.execute(sql: "UPDATE \(table) SET resume = ?, duration = coalesce(?, duration), isWatched = max(isWatched, ?), watchedAt = ? WHERE id = ?",
                           arguments: [resume, duration, isOver, Int64(Date.now.timeIntervalSince1970 * 1_000_000), id])
        }
        send(.history)
    }

    // MARK: Search

    /// - Parameter limit: per kind of result.
    public func search(_ text: String, at date: Date = .now, limit: Int = 50) async throws -> SearchResults {
        let queries = Folding.queries(text)
        guard !queries.isEmpty else { return SearchResults() }
        let number = Int(Folding.fold(text))
        func escaped(_ query: String) -> String { query.replacing(/[\\%_]/) { "\\" + $0.0 } }
        let contains = queries.map { "%\(escaped($0))%" }, starts = queries.map { "\(escaped($0))%" }
        @Sendable func match(_ column: String, _ patterns: [String]) -> SQL {
            patterns.map { SQL("\(sql: column) LIKE \($0) ESCAPE '\\'") }.joined(separator: " OR ")
        }
        return try await pool.read { db in
            var results = SearchResults()
            let named = SQL("(\(match("fold", contains)) OR \(match("reading", contains)))")
            let begins = SQL("(\(match("fold", starts)))")
            let channelNamed = SQL("(\(match("c.fold", contains)) OR \(match("c.reading", contains)))")
            results.channels = try SQLRequest<Channel>(literal: """
            SELECT \(sql: Channel.columns) FROM channel c WHERE NOT c.isMissing AND (\(channelNamed) OR coalesce(c.listNumber, c.remoteNumber) = \(number))
            ORDER BY coalesce(c.listNumber, c.remoteNumber) = \(number) DESC, (\(match("c.fold", starts))) DESC, c.favoriteAt IS NULL, c.sourceID, c.position LIMIT \(limit)
            """).fetchAll(db)
            results.movies = try SQLRequest<Movie>(literal: "SELECT * FROM movie WHERE \(named) ORDER BY \(begins) DESC, sourceID, position LIMIT \(limit)").fetchAll(db)
            results.series = try SQLRequest<Series>(literal: "SELECT * FROM series WHERE \(named) ORDER BY \(begins) DESC, sourceID, position LIMIT \(limit)").fetchAll(db)
            // A programme shown by several channels of one guide entry
            // counts once.
            results.broadcasts = try SQLRequest<Row>(literal: """
            SELECT p.*, c.guideShift, min(c.id) AS channelID FROM programme p JOIN channel c ON c.guideChannelID = p.guideChannelID AND NOT c.isMissing
            WHERE p.stop + c.guideShift * 3600 > \(date.unix) AND (\(match("p.fold", contains))) GROUP BY p.guideChannelID, p.start ORDER BY p.start + c.guideShift * 3600 LIMIT \(limit)
            """).fetchAll(db).compactMap { row in
                guard let channel = try Channel.fetchOne(db, sql: "SELECT \(Channel.columns) FROM channel c WHERE c.id = ?", arguments: [row["channelID"] as Int64]) else { return nil }
                return .init(channel: channel, programme: Programme(row: row, shift: row["guideShift"]))
            }
            return results
        }
    }

    // MARK: Playing

    public func playable(channel id: Int64) async throws -> Playable? {
        try await pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT sourceID, url, headers FROM channel WHERE id = ?", arguments: [id]) else { return nil }
            return try Self.playable(db, row, section: "live")
        }
    }

    /// The recording of a programme that is over or still running, from
    /// `offset` seconds into it.
    public func playable(channel id: Int64, programme: Programme, offset: TimeInterval = 0, now: Date = .now) async throws -> Playable? {
        try await pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT sourceID, url, headers, catchup FROM channel WHERE id = ?", arguments: [id]),
                  let catchup = JSON.decode(CatchupInfo.self, row["catchup"]), let live = try Self.playable(db, row, section: "live") else { return nil }
            let zone = try String.fetchOne(db, sql: "SELECT timeZone FROM source WHERE id = ?", arguments: [row["sourceID"] as Int64]).flatMap(TimeZone.init(identifier:))
            guard let text = catchup.url(for: live.url.absoluteString, start: programme.start.addingTimeInterval(offset), stop: programme.stop, now: now, timeZone: zone ?? .current) else { return nil }
            return Address.url(text).map { Playable(url: $0, headers: live.headers) }
        }
    }

    public func playable(_ title: Title) async throws -> Playable? {
        try await pool.read { db in
            switch title {
            case let .movie(id):
                guard let row = try Row.fetchOne(db, sql: "SELECT sourceID, url, headers FROM movie WHERE id = ?", arguments: [id]) else { return nil }
                return try Self.playable(db, row, section: "movie")
            case let .episode(id):
                guard let row = try Row.fetchOne(db, sql: "SELECT s.sourceID, e.url, e.headers FROM episode e JOIN series s ON s.id = e.seriesID WHERE e.id = ?", arguments: [id]) else { return nil }
                return try Self.playable(db, row, section: "series")
            }
        }
    }

    /// Xtream entries hold only their file name. The login is added here, so
    /// that a new password works at once and is stored in one place.
    private static func playable(_ db: Database, _ row: Row, section: String) throws -> Playable? {
        guard let source = try Source.fetchOne(db, sql: "SELECT * FROM source WHERE id = ?", arguments: [row["sourceID"] as Int64]) else { return nil }
        let text: String = source.account?.stream(section, row["url"]) ?? row["url"]
        return Address.url(text).map { Playable(url: $0, headers: JSON.decode([String: String].self, row["headers"]) ?? [:]) }
    }
}

/// Playlists hold addresses with spaces and Japanese in them.
enum Address {
    static func url(_ text: String) -> URL? { URL(string: text, encodingInvalidCharacters: true) }
}
