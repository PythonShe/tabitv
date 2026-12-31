import Foundation

/// Finds out what the user pasted, so that nobody has to pick a kind.
public struct SourceDetector: Sendable {
    public enum Result: Sendable, Equatable {
        case source(Source)
        /// An Xtream server that wants a name and a password.
        case needsLogin(server: String)
    }

    private let downloader: Downloader
    private let session: URLSession

    public init(session: URLSession = Downloader.session) {
        self.session = session
        downloader = Downloader(session: session)
    }

    public func detect(_ text: String, username: String? = nil, password: String? = nil) async throws -> Result {
        guard let url = Self.address(in: text) else { throw CatalogError.notAPlaylist }
        let name = Self.name(of: url)
        let login = Self.login(in: text)
        if let username = username ?? login?.0, let password = password ?? login?.1 {
            let account = XtreamAccount(server: Self.root(of: url), username: username, password: password)
            _ = try await XtreamClient(account: account, session: session).login()
            return .source(Source(kind: .xtream, name: name, url: account.server.absoluteString, username: username, password: password))
        }
        if let account = XtreamAccount(link: url) {
            do {
                _ = try await XtreamClient(account: account, session: session).login()
                return .source(Source(kind: .xtream, name: name, url: account.server.absoluteString, username: account.username, password: account.password))
            } catch CatalogError.wrongLogin where url.lastPathComponent != "get.php" { throw CatalogError.wrongLogin
            } catch is CatalogError {
                // Some resellers serve the playlist but not the API.
            }
        }
        if !url.path.isEmpty, url.path != "/" {
            guard try await isPlaylist(url) else { throw CatalogError.notAPlaylist }
            return .source(Source(kind: .playlist, name: name, url: url.absoluteString))
        }
        return try await server(url, name)
    }

    /// A bare address: a tuner server at home, an Xtream server, or a
    /// playlist served at the root.
    private func server(_ url: URL, _ name: String) async throws -> Result {
        async let mirakurun = quiet { try await isPlaylist(url.appending(path: "api/iptv/playlist")) }
        async let station = quiet { try await epgStation(url) }
        async let xtream = quiet { try await isXtream(url) }
        if await mirakurun == true { return .source(Source(kind: .playlist, name: name, url: url.appending(path: "api/iptv/playlist").absoluteString)) }
        if let playlist = await station ?? nil {
            return .source(Source(kind: .playlist, name: name, url: playlist.absoluteString, customGuideURL: url.appending(path: "api/iptv/epg.xml").absoluteString + "?days=8&isHalfWidth=true"))
        }
        if await xtream == true { return .needsLogin(server: url.absoluteString) }
        guard try await isPlaylist(url) else { throw CatalogError.notAPlaylist }
        return .source(Source(kind: .playlist, name: name, url: url.absoluteString))
    }

    private func quiet<T: Sendable>(_ body: () async throws -> T) async -> T? { try? await body() }

    private func isPlaylist(_ url: URL) async throws -> Bool {
        // Only the beginning is read: the address may be an endless stream.
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            switch (response as? HTTPURLResponse)?.statusCode ?? 200 {
            case 200 ..< 300: break
            case 401, 403: throw CatalogError.wrongLogin
            case 404, 410: throw CatalogError.notFound
            case let status: throw CatalogError.server(status)
            }
            var head = Data()
            for try await byte in bytes {
                head.append(byte)
                if head.count >= 1024 { break }
            }
            if head.starts(with: [0x1F, 0x8B]) { return true }
            // A bare transport stream works as a channel of its own.
            if Importer.isTransportStream(head) { return true }
            let text = String(decoding: head, as: UTF8.self)
            return text.contains("#EXTM3U") || text.contains("#EXTINF") || M3UParser.isStream(head)
        } catch let error as URLError {
            throw CatalogError.from(error)
        }
    }

    private func isXtream(_ url: URL) async throws -> Bool {
        do {
            _ = try await XtreamClient(account: XtreamAccount(server: url, username: "", password: ""), session: session).login()
            return true
        } catch CatalogError.wrongLogin { return true }
    }

    /// EPGStation numbers its stream settings; only the one that does not
    /// transcode is worth having.
    private func epgStation(_ url: URL) async throws -> URL? {
        struct Config: Decodable {
            struct Streams: Decodable { var live: Live? }
            struct Live: Decodable { var ts: TS? }
            struct TS: Decodable { var m2ts: [Mode]? }
            struct Mode: Decodable { var name: String?, isUnconverted: Bool? }
            var streamConfig: Streams?
        }
        let config = try JSONDecoder().decode(Config.self, from: try await downloader.data(from: url.appending(path: "api/config"), headers: [:]))
        guard let modes = config.streamConfig?.live?.ts?.m2ts, !modes.isEmpty else { return nil }
        let mode = modes.firstIndex { $0.isUnconverted == true } ?? modes.firstIndex { $0.name?.contains("無変換") == true } ?? 0
        return url.appending(path: "api/iptv/channel.m3u8").appending(queryItems: [URLQueryItem(name: "mode", value: String(mode)), URLQueryItem(name: "isHalfWidth", value: "true")])
    }

    // MARK: Text

    /// The first address in the text. People paste whole messages.
    static func address(in text: String) -> URL? {
        let words = text.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: ["<", ">", "\"", "'", ","]) }
        if let word = words.first(where: { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }) { return Address.url(word).flatMap { $0.host() == nil ? nil : $0 } }
        guard let word = words.first(where: { $0.contains(".") || $0.contains(":") && $0.last != ":" }), let url = Address.url("http://" + word), url.host() != nil else { return nil }
        return url
    }

    /// A name and a password given next to the address.
    static func login(in text: String) -> (String, String)? {
        func value(_ labels: Regex<(Substring, Substring)>) -> String? { text.firstMatch(of: labels).map { String($0.1) } }
        guard let user = value(/(?im)(?:^|\s)(?:username|user|ユーザー名|用户名)\s*[:：=]\s*(\S+)/), let pass = value(/(?im)(?:^|\s)(?:password|pass|パスワード|密码)\s*[:：=]\s*(\S+)/) else { return nil }
        return (user, pass)
    }

    static func name(of url: URL) -> String {
        let host = url.host() ?? ""
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func root(of url: URL) -> URL {
        var parts = URLComponents()
        parts.scheme = url.scheme
        parts.host = url.host()
        parts.port = url.port
        return parts.url ?? url
    }
}
