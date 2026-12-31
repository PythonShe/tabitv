import Foundation

/// Access to one Xtream Codes account. Printing it never shows the login.
public struct XtreamAccount: Sendable, Hashable, CustomStringConvertible, CustomReflectable {
    public var server: URL
    public var username: String
    public var password: String

    public init(server: URL, username: String, password: String) {
        self.server = server
        self.username = username
        self.password = password
    }

    /// Reads an account out of a link such as `get.php?username=..`.
    public init?(link: URL) {
        guard let parts = URLComponents(url: link, resolvingAgainstBaseURL: false), let host = parts.host,
              ["get.php", "player_api.php", "xmltv.php", "panel_api.php"].contains(link.lastPathComponent) else { return nil }
        let items = parts.queryItems ?? []
        guard let user = items.first(where: { $0.name == "username" })?.value, let pass = items.first(where: { $0.name == "password" })?.value else { return nil }
        var base = URLComponents()
        base.scheme = parts.scheme
        base.host = host
        base.port = parts.port
        guard let server = base.url else { return nil }
        self.init(server: server, username: user, password: pass)
    }

    public var description: String { "xtream account" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    private func path(_ parts: String...) -> String {
        let escaped = parts.map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? $0 }
        return server.absoluteString.trimmingCharacters(in: ["/"]) + "/" + escaped.joined(separator: "/")
    }

    /// The address of a file such as `123.ts` in a section: live, movie or
    /// series.
    public func stream(_ section: String, _ file: String) -> String { path(section, username, password, file) }
    public var guide: URL { url("xmltv.php", []) }

    func url(_ script: String, _ items: [URLQueryItem]) -> URL {
        var parts = URLComponents(url: server.appending(path: script), resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "username", value: username), URLQueryItem(name: "password", value: password)] + items
        // `+` in a password would arrive as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacing("+", with: "%2B")
        return parts.url!
    }
}

/// Xtream servers answer with numbers as text, text as numbers, and `false`
/// or an empty list instead of null.
struct Loose: Decodable, Sendable {
    let text: String?

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { text = s.isEmpty ? nil : s }
        else if let i = try? c.decode(Int.self) { text = String(i) }
        else if let d = try? c.decode(Double.self) { text = String(d) }
        else if let b = try? c.decode(Bool.self) { text = b ? "1" : nil }
        else { text = nil }
    }

    var int: Int? { text.flatMap { Int($0) ?? Double($0).flatMap { Int(exactly: $0.rounded(.towardZero)) } } }
    var double: Double? { text.flatMap(Double.init).flatMap { $0.isFinite && abs($0) < 1e12 ? $0 : nil } }
}

/// One broken entry must not cost the whole list.
private struct Skipping<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

public struct XtreamClient: Sendable {
    public struct Login: Sendable, Equatable {
        public var isActive: Bool
        public var expires: Date?
        public var maxConnections: Int?
        public var timeZone: String?
    }

    struct Category: Decodable, Sendable {
        var category_id: Loose?
        var category_name: Loose?
    }

    struct Live: Decodable, Sendable {
        var num: Loose?, name: Loose?, stream_id: Loose?, stream_icon: Loose?, epg_channel_id: Loose?, category_id: Loose?
        var tv_archive: Loose?, tv_archive_duration: Loose?, stream_type: Loose?
    }

    struct Movie: Decodable, Sendable {
        var name: Loose?, stream_id: Loose?, stream_icon: Loose?, category_id: Loose?, container_extension: Loose?, rating: Loose?, added: Loose?, year: Loose?
    }

    struct Series: Decodable, Sendable {
        var name: Loose?, series_id: Loose?, cover: Loose?, plot: Loose?, category_id: Loose?, rating: Loose?, last_modified: Loose?, releaseDate: Loose?
    }

    struct Episode: Decodable, Sendable {
        struct Info: Decodable, Sendable { var duration_secs: Loose?, plot: Loose?, movie_image: Loose? }
        var id: Loose?, title: Loose?, container_extension: Loose?, season: Loose?, episode_num: Loose?
        var info: Info?

        enum CodingKeys: CodingKey { case id, title, container_extension, season, episode_num, info }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decode(Loose.self, forKey: .id)
            title = try? c.decode(Loose.self, forKey: .title)
            container_extension = try? c.decode(Loose.self, forKey: .container_extension)
            season = try? c.decode(Loose.self, forKey: .season)
            episode_num = try? c.decode(Loose.self, forKey: .episode_num)
            info = try? c.decode(Info.self, forKey: .info)
        }
    }

    private struct LoginAnswer: Decodable {
        struct User: Decodable { var auth: Loose?, status: Loose?, exp_date: Loose?, max_connections: Loose? }
        struct Server: Decodable { var timezone: Loose? }
        var user_info: User?
        var server_info: Server?
    }

    public let account: XtreamAccount
    private let session: URLSession

    public init(account: XtreamAccount, session: URLSession = Downloader.session) {
        self.account = account
        self.session = session
    }

    public func login() async throws -> Login {
        let answer: LoginAnswer = try await get([])
        guard let user = answer.user_info else { throw CatalogError.notAPlaylist }
        guard user.auth?.int != 0 else { throw CatalogError.wrongLogin }
        return Login(isActive: user.status?.text.map { $0.lowercased() == "active" } ?? true,
                     expires: user.exp_date?.double.map(Date.init(timeIntervalSince1970:)),
                     maxConnections: user.max_connections?.int, timeZone: answer.server_info?.timezone?.text)
    }

    func categories(_ kind: String) async throws -> [Category] { try await list("get_\(kind)_categories") }
    func live() async throws -> [Live] { try await list("get_live_streams") }
    func movies() async throws -> [Movie] { try await list("get_vod_streams") }
    func series() async throws -> [Series] { try await list("get_series") }

    func episodes(of series: Int) async throws -> [Episode] {
        struct Answer: Decodable {
            var episodes: [Episode]
            enum CodingKeys: CodingKey { case episodes }
            init(from decoder: any Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                // By season, or a plain list of lists.
                if let bySeason = try? c.decode([String: [Episode]].self, forKey: .episodes) {
                    episodes = bySeason.sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }.flatMap(\.value)
                } else {
                    episodes = ((try? c.decode([[Episode]].self, forKey: .episodes)) ?? []).flatMap(\.self)
                }
            }
        }
        let answer: Answer = try await get([URLQueryItem(name: "action", value: "get_series_info"), URLQueryItem(name: "series_id", value: String(series))])
        return answer.episodes
    }

    private func list<T: Decodable>(_ action: String) async throws -> [T] {
        let data = try await fetch([URLQueryItem(name: "action", value: action)])
        // A server without this section answers with an object or `false`, a
        // broken one with anything. Both mean: nothing to say about it.
        guard let items = try? JSONDecoder().decode([Skipping<T>].self, from: data) else { return [] }
        return items.compactMap(\.value)
    }

    private func get<T: Decodable>(_ items: [URLQueryItem]) async throws -> T {
        let data = try await fetch(items)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw CatalogError.notAPlaylist }
    }

    private func fetch(_ items: [URLQueryItem]) async throws -> Data {
        try await Downloader(session: session).data(from: account.url("player_api.php", items), headers: [:])
    }
}
