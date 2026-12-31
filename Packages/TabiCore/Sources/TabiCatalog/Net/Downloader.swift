import Foundation

public enum CatalogError: Error, Sendable, Equatable {
    case offline
    case unreachable
    case wrongLogin
    case expired
    case notFound
    case server(Int)
    /// The address answered, but not with channels or a guide.
    case notAPlaylist
    case empty

    static func from(_ error: URLError) -> any Error {
        switch error.code {
        case .cancelled: CancellationError()
        case .notConnectedToInternet: CatalogError.offline
        default: CatalogError.unreachable
        }
    }
}

/// Fetches playlists and guides to a temporary file, so that size never
/// matters for memory.
public struct Downloader: Sendable {
    public static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 900
        config.urlCache = nil
        config.httpAdditionalHeaders = ["User-Agent": "tabitv/1.0"]
        return URLSession(configuration: config)
    }()

    private let session: URLSession
    public init(session: URLSession = Downloader.session) { self.session = session }

    /// The first kilobyte, without waiting for the rest.
    func head(of url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            try Self.check(response)
            var head = Data()
            for try await byte in bytes {
                head.append(byte)
                if head.count >= 1024 { break }
            }
            return head
        } catch let error as URLError { throw CatalogError.from(error) }
    }

    private static func check(_ response: URLResponse) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode, !(200 ..< 300).contains(status) else { return }
        switch status {
        case 401, 403: throw CatalogError.wrongLogin
        case 404, 410: throw CatalogError.notFound
        default: throw CatalogError.server(status)
        }
    }

    public func data(from url: URL, headers: [String: String]) async throws -> Data {
        if url.isFileURL { return try Data(contentsOf: url, options: .mappedIfSafe) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        do {
            let (file, response) = try await session.download(for: request)
            defer { try? FileManager.default.removeItem(at: file) }
            try Self.check(response)
            // Mapped pages outlive the unlinked file.
            return try Data(contentsOf: file, options: .alwaysMapped)
        } catch let error as URLError {
            throw CatalogError.from(error)
        }
    }
}
