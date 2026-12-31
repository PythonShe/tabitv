import Foundation
import GRDB

/// Writes playlists, Xtream listings and guides into the database.
///
/// Works in short transactions, so that channels show up while the rest is
/// still being read and nothing else has to wait.
struct Importer: Sendable {
    static let batch = 2000

    let catalog: Catalog
    let source: Source
    private var pool: DatabasePool { catalog.pool }
    private var generation = 0

    init(catalog: Catalog, source: Source) {
        self.catalog = catalog
        self.source = source
    }

    /// A new number for every attempt: rows of one that broke off must not
    /// pass for current later.
    private func begun() async throws -> Importer {
        var next = self
        next.generation = try await pool.write { [source] db in
            try Int.fetchOne(db, sql: "UPDATE source SET generation = generation + 1 WHERE id = ? RETURNING generation", arguments: [source.id]) ?? 0
        }
        return next
    }

    // MARK: Rows

    struct ChannelRow: Sendable {
        var key: String, name: String, url: String
        var group: String?, headers: [String: String] = [:], number: Int?, logo: String?
        var guideKey: String?, guideName: String?, guideShift = 0.0, catchup: CatchupInfo?, isRadio = false, isProtected = false
    }

    struct TitleRow: Sendable {
        var key: String, name: String
        var url = "", headers: [String: String] = [:], category: String?, poster: String?, summary: String?
    }

    struct EpisodeRow: Sendable {
        var key: String, season: Int, number: Int, title: String, url: String
        var headers: [String: String] = [:], summary: String?, duration: Double?
        /// Only a playlist names the series with each episode.
        var series = "", category: String?, poster: String?
    }

    /// Makes keys unique when a playlist repeats an entry.
    private struct Keys {
        private var seen: [String: Int] = [:]
        mutating func unique(_ key: String) -> String {
            let count = seen[key, default: 0]
            seen[key] = count + 1
            return count == 0 ? key : "\(key)#\(count + 1)"
        }
    }

    // MARK: Playlist

    func playlist(_ data: Data) async throws { try await begun().readPlaylist(data) }

    private func readPlaylist(_ data: Data) async throws {
        if M3UParser.isStream(data) || Self.isTransportStream(data) {
            // The address of one stream is a playlist with one channel.
            try await Self.working { try write(channels: [ChannelRow(key: "stream", name: source.name, url: source.url)], at: 0) }
            return try await finish([.channel, .movie, .series], guideURLs: [])
        }
        let header = try await Self.working { () -> PlaylistHeader in
            var parser = M3UParser(), batch = Batch(), keys = Keys(), positions = (0, 0, 0), count = 0
            func flush() throws {
                try Task.checkCancellation()
                try write(channels: batch.channels, at: batch.positions.0)
                try write(movies: batch.movies, at: batch.positions.1)
                try write(episodes: batch.episodes, at: batch.positions.2)
                count += batch.count
                batch = Batch(positions: positions)
            }
            let isPlaylist = try parser.parse(data) { entry in
                switch Self.classify(entry) {
                case .channel:
                    let id = entry.guideID ?? "", name = Folding.fold(entry.name)
                    batch.channels.append(ChannelRow(
                        key: keys.unique("\(id)|\(name)"), name: entry.name, url: entry.url, group: entry.group, headers: entry.headers, number: entry.number, logo: entry.logo,
                        guideKey: entry.guideID, guideName: entry.guideName, guideShift: entry.guideShift, catchup: entry.catchup, isRadio: entry.isRadio, isProtected: entry.isProtected
                    ))
                    positions.0 += 1
                case .movie:
                    batch.movies.append(TitleRow(key: keys.unique("m|" + Folding.fold(entry.name)), name: entry.name, url: entry.url, headers: entry.headers, category: entry.group, poster: entry.logo))
                    positions.1 += 1
                case let .episode(series, season, number, title):
                    batch.episodes.append(EpisodeRow(key: keys.unique("e|\(Folding.fold(series))|\(season)|\(number)"), season: season, number: number, title: title,
                                                     url: entry.url, headers: entry.headers, series: series, category: entry.group, poster: entry.logo))
                    positions.2 += 1
                }
                if batch.count >= Self.batch { try flush() }
            }
            guard isPlaylist else { throw CatalogError.notAPlaylist }
            try flush()
            guard count > 0 else { throw CatalogError.empty }
            return parser.header
        }
        try await finish([.channel, .movie, .series], guideURLs: header.guideURLs)
    }

    static func isTransportStream(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(377))
        return head.count == 377 && head[0] == 0x47 && head[188] == 0x47 && head[376] == 0x47
    }

    /// Runs long synchronous work off the caller, and passes a cancellation
    /// on.
    private static func working<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility, operation: body)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private struct Batch: Sendable {
        var channels: [ChannelRow] = [], movies: [TitleRow] = [], episodes: [EpisodeRow] = []
        var positions = (0, 0, 0)
        var count: Int { channels.count + movies.count + episodes.count }
    }

    enum Classified: Equatable { case channel, movie, episode(series: String, season: Int, number: Int, title: String) }

    /// Tells files from channels, since a playlist does not say.
    static func classify(_ entry: PlaylistEntry) -> Classified {
        let path = entry.url.prefix { $0 != "?" }.lowercased()
        let isFile = [".mp4", ".mkv", ".avi", ".mov", ".m4v", ".wmv", ".mpg", ".mpeg", ".webm", ".flv"].contains(where: path.hasSuffix)
        guard !entry.isRadio, isFile || path.contains("/movie/") || path.contains("/series/") || entry.duration > 600 else { return .channel }
        if let match = entry.name.firstMatch(of: /(?i)^(.*?)[\s._\-]*\bS(\d{1,3})\s*[._\-]?\s*E(\d{1,4})\b[\s._\-:]*(.*)$/), !match.1.isEmpty {
            return .episode(series: String(match.1), season: Int(match.2) ?? 1, number: Int(match.3) ?? 0, title: String(match.4))
        }
        if let match = entry.name.firstMatch(of: /^(.*?)[\s\u{3000}]*(?:第([0-9０-９]{1,4})[話回]|[#＃]([0-9０-９]{1,4}))[\s\u{3000}]*(.*)$/), !match.1.isEmpty,
           let digits = match.2 ?? match.3, let number = Int(String(digits).precomposedStringWithCompatibilityMapping) {
            return .episode(series: String(match.1), season: 1, number: number, title: String(match.4))
        }
        return .movie
    }

    // MARK: Xtream

    func xtream(_ client: XtreamClient) async throws { try await begun().readXtream(client) }

    private func readXtream(_ client: XtreamClient) async throws {
        let login = try await client.login()
        guard login.isActive, login.expires.map({ $0 > .now }) ?? true else { throw CatalogError.expired }
        try await pool.write { [source] in try $0.execute(sql: "UPDATE source SET timeZone = ? WHERE id = ?", arguments: [login.timeZone, source.id]) }

        let liveNames = Self.names(try await client.categories("live"))
        let live = try await client.live()
        var position = 0
        for part in Self.batches(live) {
            let rows = part.compactMap { item -> ChannelRow? in
                guard let id = item.stream_id?.int else { return nil }
                let hasArchive = (item.tv_archive?.int ?? 0) > 0
                return ChannelRow(key: String(id), name: item.name?.text ?? String(id), url: "\(id).ts", group: item.category_id?.text.flatMap { liveNames[$0] }, number: item.num?.int,
                                  logo: item.stream_icon?.text, guideKey: item.epg_channel_id?.text,
                                  catchup: hasArchive ? CatchupInfo(mode: .xtream, days: max(1, item.tv_archive_duration?.int ?? 7)) : nil, isRadio: item.stream_type?.text == "radio_streams")
            }
            try await Self.working { [position] in try write(channels: rows, at: position) }
            position += part.count
        }
        let movieNames = Self.names(try await client.categories("vod"))
        let movies = try await client.movies()
        position = 0
        for part in Self.batches(movies) {
            let rows = part.compactMap { item -> TitleRow? in
                guard let id = item.stream_id?.int else { return nil }
                return TitleRow(key: String(id), name: item.name?.text ?? String(id), url: "\(id).\(item.container_extension?.text ?? "mp4")",
                                category: item.category_id?.text.flatMap { movieNames[$0] }, poster: item.stream_icon?.text)
            }
            try await Self.working { [position] in try write(movies: rows, at: position) }
            position += part.count
        }
        let seriesNames = Self.names(try await client.categories("series"))
        let series = try await client.series()
        position = 0
        for part in Self.batches(series) {
            let rows = part.compactMap { item -> TitleRow? in
                guard let id = item.series_id?.int else { return nil }
                return TitleRow(key: String(id), name: item.name?.text ?? String(id), category: item.category_id?.text.flatMap { seriesNames[$0] }, poster: item.cover?.text, summary: item.plot?.text)
            }
            try await pool.write { [position] db in
                for (index, row) in rows.enumerated() { _ = try writeSeries(db, row, at: position + index) }
            }
            catalog.send(.library(source: source.id))
            position += part.count
        }
        guard live.count + movies.count + series.count > 0 else { throw CatalogError.empty }
        // An empty answer is more often a hiccup than an emptied shelf, and
        // clearing one would take favorites and resume positions with it.
        let answered = [(Section.channel, live.isEmpty), (.movie, movies.isEmpty), (.series, series.isEmpty)].filter { !$0.1 }.map(\.0)
        try await finish(answered, guideURLs: [client.account.guide.absoluteString])
    }

    private static func names(_ categories: [XtreamClient.Category]) -> [String: String] {
        categories.reduce(into: [:]) { if let id = $1.category_id?.text, let name = $1.category_name?.text { $0[id] = name } }
    }

    private static func batches<T>(_ items: [T]) -> some Sequence<ArraySlice<T>> {
        stride(from: 0, to: items.count, by: batch).lazy.map { items[$0 ..< min($0 + batch, items.count)] }
    }

    /// Episodes are fetched when a series is opened: a provider answers for
    /// one series at a time.
    func episodes(of series: Int64, client: XtreamClient) async throws {
        guard let key = try await pool.read({ try String.fetchOne($0, sql: "SELECT key FROM series WHERE id = ?", arguments: [series]) }), let id = Int(key) else { return }
        let items = try await client.episodes(of: id)
        guard !items.isEmpty else { return }
        try await pool.write { db in
            let generation = (try Int.fetchOne(db, sql: "SELECT max(generation) FROM episode WHERE seriesID = ?", arguments: [series]) ?? 0) + 1
            for (index, item) in items.enumerated() {
                guard let id = item.id?.text else { continue }
                try write(db, EpisodeRow(key: id, season: item.season?.int ?? 1, number: item.episode_num?.int ?? index + 1, title: item.title?.text ?? "",
                                         url: "\(id).\(item.container_extension?.text ?? "mp4")", summary: item.info?.plot?.text, duration: item.info?.duration_secs?.double),
                          series: series, generation: generation)
            }
            try db.execute(sql: "DELETE FROM episode WHERE seriesID = ? AND generation < ?", arguments: [series, generation])
            try db.execute(sql: "UPDATE series SET episodesAt = ? WHERE id = ?", arguments: [Date.now.unix, series])
        }
    }

    // MARK: Writing

    private func write(channels: [ChannelRow], at position: Int) throws {
        guard !channels.isEmpty else { return }
        let rows = channels.map { ($0, Folding.fold($0.name), Folding.reading($0.name)) }
        try pool.write { [source, generation] db in
            var groups: [String: Int64] = [:]
            let upsert = try db.makeStatement(sql: """
            INSERT INTO channel (sourceID, key, groupID, name, fold, reading, url, headers, listNumber, logo, guideKey, guideName, guideShift, catchup, isRadio, isProtected, position, generation)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (sourceID, key) DO UPDATE SET groupID = excluded.groupID, name = excluded.name, fold = excluded.fold, reading = excluded.reading, url = excluded.url,
            headers = excluded.headers, listNumber = excluded.listNumber, logo = excluded.logo, guideKey = excluded.guideKey, guideName = excluded.guideName, guideShift = excluded.guideShift,
            catchup = excluded.catchup, isRadio = excluded.isRadio, isProtected = excluded.isProtected, position = excluded.position, generation = excluded.generation, isMissing = 0
            """)
            for (index, (row, fold, reading)) in rows.enumerated() {
                var groupID: Int64?
                if let name = row.group {
                    if let known = groups[name] { groupID = known } else {
                        groupID = try Int64.fetchOne(db, sql: """
                        INSERT INTO channelGroup (sourceID, name, position) VALUES (?1, ?2, ?3)
                        ON CONFLICT (sourceID, name) DO UPDATE SET name = excluded.name RETURNING id
                        """, arguments: [source.id, name, position + index])
                        groups[name] = groupID
                    }
                }
                try upsert.execute(arguments: [
                    source.id, row.key, groupID, row.name, fold, reading, row.url, row.headers.isEmpty ? nil : JSON.encode(row.headers), row.number, row.logo,
                    row.guideKey, row.guideName, row.guideShift, row.catchup.flatMap(JSON.encode), row.isRadio, row.isProtected, position + index, generation,
                ])
            }
        }
        catalog.send(.channels(source: source.id))
    }

    private func write(movies: [TitleRow], at position: Int) throws {
        guard !movies.isEmpty else { return }
        let rows = movies.map { ($0, Folding.fold($0.name), Folding.reading($0.name)) }
        try pool.write { [source, generation] db in
            let upsert = try db.makeStatement(sql: """
            INSERT INTO movie (sourceID, key, name, fold, reading, url, headers, category, poster, position, generation) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (sourceID, key) DO UPDATE SET name = excluded.name, fold = excluded.fold, reading = excluded.reading, url = excluded.url, headers = excluded.headers,
            category = excluded.category, poster = excluded.poster, position = excluded.position, generation = excluded.generation
            """)
            for (index, (row, fold, reading)) in rows.enumerated() {
                try upsert.execute(arguments: [source.id, row.key, row.name, fold, reading, row.url, row.headers.isEmpty ? nil : JSON.encode(row.headers),
                                               row.category, row.poster, position + index, generation])
            }
        }
        catalog.send(.library(source: source.id))
    }

    private func write(episodes: [EpisodeRow], at position: Int) throws {
        guard !episodes.isEmpty else { return }
        try pool.write { [generation] db in
            var known: [String: Int64] = [:]
            for (index, row) in episodes.enumerated() {
                let key = Folding.fold(row.series)
                let id = try known[key] ?? writeSeries(db, TitleRow(key: key, name: row.series, category: row.category, poster: row.poster), at: position + index)
                known[key] = id
                try write(db, row, series: id, generation: generation)
            }
        }
        catalog.send(.library(source: source.id))
    }

    private func writeSeries(_ db: Database, _ row: TitleRow, at position: Int) throws -> Int64 {
        try Int64.fetchOne(db.cachedStatement(sql: """
        INSERT INTO series (sourceID, key, name, fold, reading, category, poster, summary, position, generation) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (sourceID, key) DO UPDATE SET name = excluded.name, fold = excluded.fold, reading = excluded.reading, category = excluded.category, poster = excluded.poster,
        summary = excluded.summary, position = CASE WHEN generation = excluded.generation THEN min(position, excluded.position) ELSE excluded.position END, generation = excluded.generation RETURNING id
        """), arguments: [source.id, row.key, row.name, Folding.fold(row.name), Folding.reading(row.name), row.category, row.poster, row.summary, position, generation])!
    }

    private func write(_ db: Database, _ row: EpisodeRow, series: Int64, generation: Int) throws {
        try db.cachedStatement(sql: """
        INSERT INTO episode (seriesID, key, season, number, title, summary, url, headers, duration, generation) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (seriesID, key) DO UPDATE SET season = excluded.season, number = excluded.number, title = excluded.title, summary = excluded.summary,
        url = excluded.url, headers = excluded.headers, duration = coalesce(excluded.duration, duration), generation = excluded.generation
        """).execute(arguments: [series, row.key, row.season, row.number, row.title, row.summary, row.url, row.headers.isEmpty ? nil : JSON.encode(row.headers), row.duration, generation])
    }

    private enum Section { case channel, movie, series }

    /// Clears what the source no longer lists. A favorite stays, marked as
    /// missing, because providers drop and restore channels.
    private func finish(_ sections: [Section], guideURLs: [String]) async throws {
        try await pool.write { [source, generation] db in
            let old: StatementArguments = [source.id, generation]
            if sections.contains(.channel) {
                try db.execute(sql: "DELETE FROM channel WHERE sourceID = ? AND generation < ? AND favoriteAt IS NULL", arguments: old)
                try db.execute(sql: "UPDATE channel SET isMissing = 1 WHERE sourceID = ? AND generation < ?", arguments: old)
            }
            try db.execute(sql: "DELETE FROM channelGroup WHERE sourceID = ? AND id NOT IN (SELECT groupID FROM channel WHERE groupID IS NOT NULL)", arguments: [source.id])
            try db.execute(sql: """
            UPDATE channelGroup SET position = coalesce((SELECT min(position) FROM channel WHERE groupID = channelGroup.id AND NOT isMissing), position) WHERE sourceID = ?
            """, arguments: [source.id])
            if sections.contains(.movie) { try db.execute(sql: "DELETE FROM movie WHERE sourceID = ? AND generation < ?", arguments: old) }
            if sections.contains(.series) { try db.execute(sql: "DELETE FROM series WHERE sourceID = ? AND generation < ?", arguments: old) }
            if source.kind != .xtream {
                try db.execute(sql: "DELETE FROM episode WHERE generation < ? AND seriesID IN (SELECT id FROM series WHERE sourceID = ?)", arguments: [generation, source.id])
            }
            try db.execute(sql: "UPDATE source SET refreshedAt = ?, problem = NULL, guideURLs = ? WHERE id = ?",
                           arguments: [Date.now.unix, JSON.encode(guideURLs), source.id])
            try GuideMatcher.match(db, source: source.id)
        }
        catalog.send(.channels(source: source.id))
        catalog.send(.library(source: source.id))
        catalog.send(.sources)
    }

    // MARK: Guide

    /// Keeps past programmes the new guide no longer lists, for catch-up.
    func guide(_ data: Data) async throws {
        let sourceID = source.id
        // Names of their own: guides of two sources are read side by side.
        let incoming = "temp.incoming\(sourceID)", incomingChannel = "temp.incomingChannel\(sourceID)", span = "temp.span\(sourceID)"
        let drop = [incoming, incomingChannel, span].map { "DROP TABLE IF EXISTS \($0);" }.joined()
        defer { pool.asyncWriteWithoutTransaction { try? $0.execute(sql: drop) } }
        let count = try await Self.working { [pool] in
            // A temporary table lives on the one writing connection and is
            // out of the way of every reader.
            try pool.writeWithoutTransaction { db in
                try db.execute(sql: """
                \(drop)
                CREATE TABLE \(incoming) (channel TEXT NOT NULL, start INTEGER NOT NULL, stop INTEGER, title TEXT NOT NULL, fold TEXT NOT NULL,
                    subtitle TEXT, summary TEXT, genre INTEGER, marks INTEGER NOT NULL, PRIMARY KEY (channel, start)) WITHOUT ROWID;
                CREATE TABLE \(incomingChannel) (key TEXT PRIMARY KEY, names TEXT NOT NULL, icon TEXT);
                """)
            }
            var programmes: [GuideProgramme] = [], channels: [GuideChannel] = [], count = 0
            func flush() throws {
                try Task.checkCancellation()
                let rows = programmes.map { ($0, Folding.fold($0.title)) }
                try pool.write { db in
                    let channel = try db.cachedStatement(sql: "INSERT OR IGNORE INTO \(incomingChannel) VALUES (?, ?, ?)")
                    for item in channels { try channel.execute(arguments: [item.id, JSON.encode(item.names), item.icon]) }
                    let programme = try db.cachedStatement(sql: "INSERT OR REPLACE INTO \(incoming) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)")
                    for (item, fold) in rows {
                        try programme.execute(arguments: [item.channel, item.start.unix, item.stop?.unix, item.title, fold, item.subtitle, item.summary, item.genre?.rawValue, item.marks.rawValue])
                    }
                }
                count += programmes.count
                programmes.removeAll(keepingCapacity: true)
                channels.removeAll()
            }
            let parser = XMLTVParser()
            parser.onChannel = { channels.append($0) }
            parser.onProgramme = {
                programmes.append($0)
                if programmes.count >= Self.batch { try flush() }
            }
            guard try parser.parse(data) else { throw CatalogError.notAPlaylist }
            try flush()
            return count
        }
        guard count > 0 else { throw CatalogError.empty }
        try await pool.write { db in
            try db.execute(sql: """
            INSERT INTO guideChannel (sourceID, key, names, icon, seenAt)
            SELECT ?1, key, names, icon, ?2 FROM \(incomingChannel) WHERE true
            ON CONFLICT (sourceID, key) DO UPDATE SET names = excluded.names, icon = excluded.icon, seenAt = excluded.seenAt
            """, arguments: [sourceID, Date.now.unix])
            // Some guides list programmes for channels they never declare.
            try db.execute(sql: "INSERT OR IGNORE INTO guideChannel (sourceID, key, names, seenAt) SELECT DISTINCT ?, channel, '[]', ? FROM \(incoming)", arguments: [sourceID, Date.now.unix])
            try GuideMatcher.match(db, source: sourceID)
            try db.execute(sql: """
            CREATE TABLE \(span) AS SELECT g.id AS id, i.channel AS channel, min(i.start) AS first FROM \(incoming) i JOIN guideChannel g ON g.sourceID = ?1 AND g.key = i.channel GROUP BY i.channel;
            """, arguments: [sourceID])
            try db.execute(sql: "DELETE FROM programme WHERE EXISTS (SELECT 1 FROM \(span) s WHERE s.id = guideChannelID AND start >= s.first)")
            // An open end lasts until the next programme, and overlaps are cut.
            try db.execute(sql: """
            INSERT OR REPLACE INTO programme (guideChannelID, start, stop, isOpen, title, fold, subtitle, summary, genre, marks)
            SELECT s.id, i.start, CASE WHEN i.stop IS NULL THEN coalesce(i.next, i.start + 7200) ELSE min(i.stop, coalesce(i.next, i.stop)) END, i.stop IS NULL, i.title, i.fold, i.subtitle, i.summary, i.genre, i.marks
            FROM (SELECT *, lead(start) OVER (PARTITION BY channel ORDER BY start) AS next FROM \(incoming)) i JOIN \(span) s ON s.channel = i.channel
            """)
            try db.execute(sql: "UPDATE programme SET stop = s.first FROM \(span) s WHERE s.id = guideChannelID AND start < s.first AND stop > s.first")
            try db.execute(sql: "DELETE FROM programme WHERE stop < ? AND guideChannelID IN (SELECT id FROM guideChannel WHERE sourceID = ?)", arguments: [Date.now.unix - 14 * 86400, sourceID])
            try db.execute(sql: "UPDATE source SET guideRefreshedAt = ? WHERE id = ?", arguments: [Date.now.unix, sourceID])
        }
        catalog.send(.guide(source: sourceID))
        catalog.send(.sources)
    }
}

/// Ties the channels of a source to its guide.
enum GuideMatcher {
    static func match(_ db: Database, source: Int64) throws {
        var byID: [String: Int64] = [:], byName: [String: Int64] = [:], byShortName: [String: Int64] = [:], byNetwork: [String: Int64] = [:], numbers: [Int64: Int] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, key, names FROM guideChannel WHERE sourceID = ? ORDER BY seenAt DESC, id", arguments: [source]) {
            let id: Int64 = row["id"], key: String = row["key"]
            byID[key.lowercased()] = id
            for name in JSON.decode([String].self, row["names"]) ?? [] {
                // Mirakurun writes the remote control number as "8.1".
                if let match = name.wholeMatch(of: /(\d{1,3})\.\d+/) { numbers[id] = Int(match.1); continue }
                let key = Folding.channelKey(name)
                guard Int(key) == nil, !key.isEmpty else { continue }
                if byName[key] == nil { byName[key] = id }
                if let short = Folding.channelKeyWithoutNumber(key), byShortName[short] == nil { byShortName[short] = id }
                if let network = Folding.network(key), byNetwork[network] == nil { byNetwork[network] = id }
            }
        }
        let update = try db.makeStatement(sql: "UPDATE channel SET guideChannelID = ?, remoteNumber = ? WHERE id = ?")
        let rows = try Row.fetchAll(db, sql: "SELECT id, name, guideKey, guideName, guideChannelID, remoteNumber FROM channel WHERE sourceID = ?", arguments: [source])
        for row in rows {
            let guideKey = (row["guideKey"] as String?)?.lowercased()
            var found = guideKey.flatMap { byID[$0] ?? byID[String($0.prefix { $0 != "@" })] }
            if found == nil {
                let names = [row["guideName"] as String?, row["name"] as String?].compactMap { $0.map(Folding.channelKey) }
                found = names.lazy.compactMap { byName[$0] }.first
                    ?? names.lazy.compactMap { Folding.channelKeyWithoutNumber($0).flatMap { byName[$0] } }.first
                    ?? names.lazy.compactMap { byShortName[$0] }.first
                    ?? names.lazy.compactMap { Folding.network($0).flatMap { byNetwork[$0] } }.first
            }
            let number = found.flatMap { numbers[$0] }
            if found != row["guideChannelID"] as Int64? || number != row["remoteNumber"] as Int? {
                try update.execute(arguments: [found, number, row["id"] as Int64])
            }
        }
    }
}
