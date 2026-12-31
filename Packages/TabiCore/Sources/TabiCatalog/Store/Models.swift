import Foundation
import GRDB

/// Where channels come from. Printing it never shows an address or a login.
public struct Source: Sendable, Identifiable, Equatable, CustomStringConvertible, CustomReflectable {
    public enum Kind: String, Sendable { case playlist, file, xtream }

    public var id: Int64 = 0
    public var kind: Kind
    public var name: String
    public var url: String
    public var username: String?
    public var password: String?
    /// Reopens a file the user picked, also from inside the sandbox.
    public var bookmark: Data?
    /// Set by the user; wins over what the playlist names.
    public var customGuideURL: String?
    public internal(set) var guideURLs: [String] = []
    public internal(set) var timeZone: String?
    public internal(set) var refreshedAt: Date?
    public internal(set) var guideRefreshedAt: Date?
    public internal(set) var problem: Problem?

    /// Why the last refresh failed. The previous channels stay usable.
    public enum Problem: String, Sendable { case offline, unreachable, wrongLogin, expired, notFound, server, notAPlaylist, empty }

    public init(kind: Kind, name: String, url: String, username: String? = nil, password: String? = nil, bookmark: Data? = nil, customGuideURL: String? = nil) {
        self.kind = kind
        self.name = name
        self.url = url
        self.username = username
        self.password = password
        self.bookmark = bookmark
        self.customGuideURL = customGuideURL
    }

    var account: XtreamAccount? {
        guard kind == .xtream, let server = URL(string: url), let username, let password else { return nil }
        return XtreamAccount(server: server, username: username, password: password)
    }

    public var description: String { "source \(id) (\(kind.rawValue))" }
    public var customMirror: Mirror { Mirror(self, children: ["id": id]) }
}

extension Source: FetchableRecord {
    public init(row: Row) {
        kind = Kind(rawValue: row["kind"]) ?? .playlist
        name = row["name"]
        url = row["url"]
        id = row["id"]
        username = row["username"]
        password = row["password"]
        bookmark = row["bookmark"]
        customGuideURL = row["customGuideURL"]
        guideURLs = JSON.decode([String].self, row["guideURLs"]) ?? []
        timeZone = row["timeZone"]
        refreshedAt = (row["refreshedAt"] as Int64?).map(Date.init(unix:))
        guideRefreshedAt = (row["guideRefreshedAt"] as Int64?).map(Date.init(unix:))
        problem = (row["problem"] as String?).flatMap(Problem.init(rawValue:))
    }
}

public struct ChannelGroup: Sendable, Identifiable, Hashable, FetchableRecord {
    public let id: Int64
    public let sourceID: Int64
    public let name: String
    public let count: Int

    public init(row: Row) {
        id = row["id"]
        sourceID = row["sourceID"]
        name = row["name"]
        count = row["count"]
    }
}

/// What a channel list shows of a channel. Carries no address.
public struct Channel: Sendable, Identifiable, Hashable, FetchableRecord {
    public let id: Int64
    public let sourceID: Int64
    public let groupID: Int64?
    public let name: String
    public let number: Int?
    public let logo: String?
    public let isRadio: Bool
    public let isProtected: Bool
    public let isMissing: Bool
    public let hasGuide: Bool
    /// Zero without catch-up.
    public let catchupDays: Int
    public var isFavorite: Bool

    /// Whether the provider still has what was on.
    public func keeps(_ programme: Programme, at now: Date = .now) -> Bool {
        catchupDays > 0 && programme.start <= now && programme.start >= now.addingTimeInterval(-Double(catchupDays) * 86400)
    }

    static let columns = """
    c.id, c.sourceID, c.groupID, c.name, coalesce(c.listNumber, c.remoteNumber) AS number, coalesce(c.logo, (SELECT icon FROM guideChannel WHERE id = c.guideChannelID)) AS logo,
    c.isRadio, c.isProtected, c.isMissing, c.guideChannelID IS NOT NULL AS hasGuide, coalesce(c.catchup ->> '$.days', 0) AS catchupDays, c.favoriteAt IS NOT NULL AS isFavorite
    """

    public init(row: Row) {
        id = row["id"]
        sourceID = row["sourceID"]
        groupID = row["groupID"]
        name = row["name"]
        number = row["number"]
        logo = row["logo"]
        isRadio = row["isRadio"]
        isProtected = row["isProtected"]
        isMissing = row["isMissing"]
        hasGuide = row["hasGuide"]
        catchupDays = row["catchupDays"]
        isFavorite = row["isFavorite"]
    }
}

public struct Programme: Sendable, Hashable {
    public let start: Date
    public let stop: Date
    /// The end is not known yet; `stop` is where the next one begins.
    public let isOpen: Bool
    public let title: String
    public let subtitle: String?
    public let summary: String?
    public let genre: Genre?
    public let marks: ProgrammeMarks

    init(row: Row, shift: Double) {
        start = Date(unix: row["start"]).addingTimeInterval(shift * 3600)
        stop = Date(unix: row["stop"]).addingTimeInterval(shift * 3600)
        isOpen = row["isOpen"]
        title = row["title"]
        subtitle = row["subtitle"]
        summary = row["summary"]
        genre = (row["genre"] as Int?).flatMap(Genre.init(rawValue:))
        marks = ProgrammeMarks(rawValue: row["marks"])
    }

    public func progress(at date: Date) -> Double {
        let length = stop.timeIntervalSince(start)
        return length <= 0 ? 0 : min(1, max(0, date.timeIntervalSince(start) / length))
    }
}

public struct Movie: Sendable, Identifiable, Hashable, FetchableRecord {
    public let id: Int64
    public let sourceID: Int64
    public let name: String
    public let category: String?
    public let poster: String?
    public let resume: Double
    public let duration: Double?
    public let isWatched: Bool

    public init(row: Row) {
        id = row["id"]
        sourceID = row["sourceID"]
        name = row["name"]
        category = row["category"]
        poster = row["poster"]
        resume = row["resume"]
        duration = row["duration"]
        isWatched = row["isWatched"]
    }
}

public struct Series: Sendable, Identifiable, Hashable, FetchableRecord {
    public let id: Int64
    public let sourceID: Int64
    public let name: String
    public let category: String?
    public let poster: String?
    public let summary: String?

    public init(row: Row) {
        id = row["id"]
        sourceID = row["sourceID"]
        name = row["name"]
        category = row["category"]
        poster = row["poster"]
        summary = row["summary"]
    }
}

public struct Episode: Sendable, Identifiable, Hashable, FetchableRecord {
    public let id: Int64
    public let seriesID: Int64
    public let season: Int
    public let number: Int
    public let title: String
    public let summary: String?
    public let resume: Double
    public let duration: Double?
    public let isWatched: Bool

    public init(row: Row) {
        id = row["id"]
        seriesID = row["seriesID"]
        season = row["season"]
        number = row["number"]
        title = row["title"]
        summary = row["summary"]
        resume = row["resume"]
        duration = row["duration"]
        isWatched = row["isWatched"]
    }
}

/// Something half watched, newest first.
public enum Unfinished: Sendable, Hashable {
    case movie(Movie)
    case episode(Episode, Series)
}

/// Everything the player needs. Printing it never shows the address.
public struct Playable: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public let url: URL
    public let headers: [String: String]

    public var description: String { "playable" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct SearchResults: Sendable {
    public struct Broadcast: Sendable, Hashable {
        public let channel: Channel
        public let programme: Programme
    }

    public var channels: [Channel] = []
    public var broadcasts: [Broadcast] = []
    public var movies: [Movie] = []
    public var series: [Series] = []
    public init() {}
    public var isEmpty: Bool { channels.isEmpty && broadcasts.isEmpty && movies.isEmpty && series.isEmpty }
}

extension Date {
    init(unix: Int64) { self.init(timeIntervalSince1970: TimeInterval(unix)) }
    var unix: Int64 { Int64(timeIntervalSince1970.rounded(.down)) }
}

enum JSON {
    static func encode(_ value: some Encodable) -> String? { (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } }
    static func decode<T: Decodable>(_ type: T.Type, _ text: String?) -> T? { text.flatMap { try? JSONDecoder().decode(type, from: Data($0.utf8)) } }
}
