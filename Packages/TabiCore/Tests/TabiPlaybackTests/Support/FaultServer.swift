import Foundation
import Network

/// A small HTTP server that misbehaves on purpose.
final class FaultServer: @unchecked Sendable {
    /// What one connection does after its headers.
    struct Script: Sendable {
        var status = 200
        var contentType = "video/mp2t"
        var body = Data()
        var start = 0
        /// Bytes per second; nil sends as fast as the client reads.
        var rate: Double?
        /// Sent at once before the pacing begins, as IPTV servers do.
        var burst = 0
        /// Closes the connection after this many bytes.
        var dropAfter: Int?
        /// Goes silent after this many bytes and keeps the connection open.
        var stallAfter: Int?
        var sendsLength = false
        var acceptsRanges = false
        /// Answers ranges without ever announcing them.
        var hidesRanges = false
        /// Claims ranges but answers them with the whole body.
        var ignoresRanges = false
        /// Keeps the client waiting for the headers.
        var delay: TimeInterval = 0
    }

    typealias Handler = @Sendable (_ connection: Int, _ path: String, _ headers: [String: String]) -> Script

    private let listener: NWListener
    private let queue = DispatchQueue(label: "fault-server")
    private let handler: Handler
    private let lock = NSLock()
    private var _connections = 0
    private var _open = 0
    private var _mostOpen = 0

    var connections: Int { lock.withLock { _connections } }
    var mostOpen: Int { lock.withLock { _mostOpen } }
    var openNow: Int { lock.withLock { _open } }

    init(_ handler: @escaping Handler) async throws {
        self.handler = handler
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        await withCheckedContinuation { ready in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: queue)
        }
        listener.stateUpdateHandler = nil
    }

    deinit { listener.cancel() }

    func url(_ path: String = "/live") -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }

    private func accept(_ connection: NWConnection) {
        lock.withLock { _open += 1; _mostOpen = max(_mostOpen, _open) }
        let closed = Once { [weak self] in self?.lock.withLock { self?._open -= 1 } }
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: closed.run()
            default: break
            }
        }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data else { return connection.cancel() }
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
            let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2 { headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces) }
            }
            let index = lock.withLock { _connections += 1; return _connections }
            respond(connection, handler(index, path, headers), headers)
        }
    }

    private func respond(_ connection: NWConnection, _ script: Script, _ headers: [String: String]) {
        var script = script
        var status = script.status
        var extra = ""
        if script.acceptsRanges {
            if !script.hidesRanges { extra += "Accept-Ranges: bytes\r\n" }
            if !script.ignoresRanges, let range = headers["range"], let from = Int(range.dropFirst("bytes=".count).prefix { $0.isNumber }) {
                script.start = from
                status = 206
                extra += "Content-Range: bytes \(from)-\(script.body.count - 1)/\(script.body.count)\r\n"
            }
        }
        if script.sendsLength { extra += "Content-Length: \(script.body.count - script.start)\r\n" }
        let head = "HTTP/1.1 \(status) X\r\nContent-Type: \(script.contentType)\r\nConnection: close\r\n\(extra)\r\n"
        // Notices the client hanging up.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
        queue.asyncAfter(deadline: .now() + script.delay) { [script, weak self] in
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in
                self?.pump(connection, script, sent: 0, began: ProcessInfo.processInfo.systemUptime)
            })
        }
    }

    private func pump(_ connection: NWConnection, _ script: Script, sent: Int, began: TimeInterval) {
        if let limit = script.dropAfter, sent >= limit { return connection.cancel() }
        if let limit = script.stallAfter, sent >= limit { return }
        let left = script.body.count - script.start - sent
        guard left > 0 else {
            return connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
        var size = min(left, 16 << 10)
        if let rate = script.rate {
            let due = script.burst + Int((ProcessInfo.processInfo.systemUptime - began) * rate) - sent
            guard due > 0 else {
                queue.asyncAfter(deadline: .now() + 0.01) { [weak self] in self?.pump(connection, script, sent: sent, began: began) }
                return
            }
            size = min(size, due)
        }
        let from = script.body.startIndex + script.start + sent
        connection.send(content: script.body[from ..< from + size], completion: .contentProcessed { [weak self] error in
            guard error == nil else { return connection.cancel() }
            self?.queue.async { self?.pump(connection, script, sent: sent + size, began: began) }
        })
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    init(_ action: @escaping () -> Void) { self.action = action }
    func run() { lock.withLock { defer { action = nil }; return action }?() }
}
