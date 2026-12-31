import Foundation
import Network
@testable import TabiCatalog

/// Serves fixed answers by path, for whole refreshes without a network.
final class Server: @unchecked Sendable {
    struct Answer: Sendable {
        var status = 200
        var body = Data()
        init(_ text: String = "", status: Int = 200) { body = Data(text.utf8); self.status = status }
        init(data: Data) { body = data }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "server")
    private let lock = NSLock()
    private var _handler: @Sendable (String, [String: String]) -> Answer
    var handler: @Sendable (String, [String: String]) -> Answer { lock.withLock { _handler } }
    private var _requests: [String] = []
    private var _queries: [[String: String]] = []
    var requests: [String] { lock.withLock { _requests } }
    var queries: [[String: String]] { lock.withLock { _queries } }

    init(_ handler: @escaping @Sendable (_ path: String, _ query: [String: String]) -> Answer) async throws {
        _handler = handler
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: queue)
        }
        listener.stateUpdateHandler = nil
    }

    deinit { listener.cancel() }

    var root: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
    func answer(_ handler: @escaping @Sendable (String, [String: String]) -> Answer) { lock.withLock { _handler = handler } }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let line = String(decoding: data, as: UTF8.self).split(separator: "\r\n").first,
                  let parts = URLComponents(string: String(line.split(separator: " ")[1])) else { return connection.cancel() }
            let query = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
            let handler = lock.withLock { _requests.append(parts.path); _queries.append(query); return _handler }
            var answer = handler(parts.path, query), extra = ""
            // Players ask for the rest of a file after a seek.
            if answer.status == 200, let range = String(decoding: data, as: UTF8.self).firstMatch(of: /(?i)range: bytes=(\d+)-/), let from = Int(range.1), from < answer.body.count {
                extra = "Content-Range: bytes \(from)-\(answer.body.count - 1)/\(answer.body.count)\r\n"
                answer.status = 206
                answer.body = answer.body.suffix(from: answer.body.startIndex + from)
            }
            let head = "HTTP/1.1 \(answer.status) X\r\n\(extra)Content-Length: \(answer.body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + answer.body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

/// A catalog in a folder of its own.
struct Box: ~Copyable {
    let folder = FileManager.default.temporaryDirectory.appending(path: "tabitv-test-\(UUID().uuidString)")
    let catalog: Catalog
    init() throws { catalog = try Catalog(directory: folder) }
    deinit { try? FileManager.default.removeItem(at: folder) }
}
