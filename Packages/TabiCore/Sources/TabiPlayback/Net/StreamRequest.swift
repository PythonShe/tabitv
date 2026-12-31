import Foundation

/// Where a stream is and what to send with the request.
///
/// Stream URLs carry provider credentials, so every printable form of this
/// type is redacted.
public struct StreamRequest: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var url: URL
    public var headers: [String: String]

    public init(url: URL, headers: [String: String] = [:]) {
        self.url = url
        self.headers = headers
    }

    public var description: String { "stream(\(url.scheme ?? "?"))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }

    func urlRequest(for target: URL? = nil) -> URLRequest {
        var request = URLRequest(url: target ?? url)
        request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        // Range and byte counts are meaningless on a compressed body.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    static let defaultUserAgent = "tabitv/1.0"
}

/// Why playback could not start or continue, in terms a person can act on.
public enum StreamError: Error, Sendable, Equatable {
    case cancelled
    case offline
    case unreachable
    case timedOut
    /// 401 or 403: wrong credentials, a region block or an expired account.
    case denied(status: Int)
    case notFound
    case server(status: Int)
    case notAStream
    case unsupported
    /// Protected by a DRM system we have no license for.
    case protected
    case ended

    /// Retrying the same request can plausibly work.
    public var isTransient: Bool {
        switch self {
        case .offline, .unreachable, .timedOut, .ended: true
        case .server(let status): status != 501
        case .cancelled, .denied, .notFound, .notAStream, .unsupported, .protected: false
        }
    }

    init(status: Int) {
        switch status {
        case 401, 403, 407: self = .denied(status: status)
        case 404, 410: self = .notFound
        default: self = .server(status: status)
        }
    }

    init(_ error: any Error) {
        if let error = error as? StreamError { self = error; return }
        guard let error = error as? URLError else { self = .unreachable; return }
        self = switch error.code {
        case .cancelled: .cancelled
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: .offline
        case .timedOut: .timedOut
        case .userAuthenticationRequired: .denied(status: 401)
        case .badURL, .unsupportedURL: .notAStream
        default: .unreachable
        }
    }
}
