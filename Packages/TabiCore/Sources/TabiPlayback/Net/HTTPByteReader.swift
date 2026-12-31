import Foundation
import os

/// A blocking byte source over HTTP that survives a bad network.
///
/// The demuxer reads it from its own thread. A live body reconnects and keeps
/// going; a finite body resumes with a range request from the last byte.
/// `URLSession` does the transport, so proxies, HTTP/2 and system trust work.
final class HTTPByteReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Kind { case live, finite }

    struct Response: Sendable {
        var url: URL
        var mimeType: String?
        var length: Int64?
        var acceptsRanges: Bool
    }

    struct Limits: Sendable {
        /// Silence on an open connection before it counts as dead.
        var stall: TimeInterval = 5
        var connect: TimeInterval = 10
        /// A dead channel should say so quickly; an outage in a stream that
        /// already worked is worth waiting out.
        var openGiveUp: TimeInterval = 8
        var highWater = 8 << 20
        var lowWater = 4 << 20
        var retry = RetryPolicy()
    }

    /// One session for every reader, so HLS segments reuse connections.
    static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = .infinity
        config.httpMaximumConnectionsPerHost = 6
        config.urlCache = nil
        config.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return URLSession(configuration: config, delegate: nil, delegateQueue: queue)
    }()

    private let request: StreamRequest
    private let session: URLSession
    private let limits: Limits
    private let condition = NSCondition()

    // Guarded by `condition`.
    private var chunks: [Data] = []
    private var chunkOffset = 0
    private var buffered = 0
    private var task: URLSessionDataTask?
    private var finishedTask: URLSessionTask?
    private var response: Response?
    private var kind: Kind
    private var decidesKind: Bool
    private var bodyEnded = false
    private var failure: StreamError?
    private var cancelled = false
    private var suspended = false
    private var lastByteAt: TimeInterval = 0
    private var connectedAt: TimeInterval?
    private var position: Int64 = 0
    private var skipBytes: Int64 = 0
    private var retry: RetryPolicy
    private var _reconnects = 0
    private var _bytesReceived: Int64 = 0
    private var _isReconnecting = false

    /// - Parameter kind: nil decides from the response: no length and no
    ///   ranges means a live body.
    init(request: StreamRequest, kind: Kind? = nil, startingAt start: Int64 = 0, session: URLSession = HTTPByteReader.sharedSession, limits: Limits = Limits()) {
        self.request = request
        self.kind = kind ?? .finite
        decidesKind = kind == nil
        self.session = session
        self.limits = limits
        retry = limits.retry
        position = start
    }

    // MARK: State for the engine

    /// Goes up each time a live body continues on a new connection.
    var reconnects: Int { condition.withLock { _reconnects } }
    var isReconnecting: Bool { condition.withLock { _isReconnecting } }
    var bytesReceived: Int64 { condition.withLock { _bytesReceived } }
    var isLive: Bool { condition.withLock { kind == .live } }
    var isCancelled: Bool { condition.withLock { cancelled } }

    // MARK: Reading

    /// Connects and waits for the response headers.
    @discardableResult
    func open() throws(StreamError) -> Response {
        condition.lock()
        defer { condition.unlock() }
        retry.giveUpAfter = limits.openGiveUp
        defer { retry = limits.retry }
        while true {
            if cancelled { throw .cancelled }
            startTask()
            if let failure = waitForResponse() {
                stopTask()
                guard failure.isTransient, wait(for: failure) else { throw cancelled ? .cancelled : failure }
                continue
            }
            return response!
        }
    }

    /// Corrects a guess from the headers once the content is known.
    func treat(as kind: Kind) {
        condition.withLock {
            self.kind = kind
            decidesKind = false
        }
    }

    /// Reads at least one byte, or returns 0 at the end of a finite body.
    func read(into buffer: UnsafeMutableRawPointer, count: Int) throws(StreamError) -> Int {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if cancelled { throw .cancelled }
            if buffered > 0 { return take(into: buffer, count: count) }
            if bodyEnded || failure != nil {
                if isAtEnd { return 0 }
                try recover()
                continue
            }
            let deadline = lastByteAt + limits.stall
            if now() >= deadline {
                failure = .timedOut
                continue
            }
            _ = condition.wait(until: Date(timeIntervalSinceNow: deadline - now()))
        }
    }

    /// Waits for `count` bytes, or the end, and returns them unread. Used to
    /// find out what a source is without a second connection.
    func peek(_ count: Int) throws(StreamError) -> Data {
        condition.lock()
        defer { condition.unlock() }
        while buffered < count, !bodyEnded, failure == nil, !cancelled {
            let deadline = lastByteAt + limits.stall
            if now() >= deadline { break }
            _ = condition.wait(until: Date(timeIntervalSinceNow: deadline - now()))
        }
        if cancelled { throw .cancelled }
        if buffered == 0, let failure { throw failure }
        var result = Data()
        for (i, chunk) in chunks.enumerated() where result.count < count {
            result.append(chunk.dropFirst(i == 0 ? chunkOffset : 0).prefix(count - result.count))
        }
        return result
    }

    /// Moves a finite body to `offset`. Returns false when the server cannot.
    func seek(to offset: Int64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard kind == .finite, let response, !cancelled else { return false }
        if offset == position { return true }
        let ahead = offset - position
        if ahead > 0, ahead <= Int64(buffered) {
            discard(Int(ahead))
            return true
        }
        guard response.acceptsRanges, offset >= 0, response.length.map({ offset <= $0 }) ?? true else { return false }
        stopTask()
        guard !cancelled else { return false }
        clearBuffer()
        position = offset
        bodyEnded = offset == response.length
        if !bodyEnded { startTask() }
        return true
    }

    /// Unblocks every waiter and drops the connection. Providers count
    /// connections, so this returns only once ours is closed (or 300 ms).
    func close() {
        condition.lock()
        cancelled = true
        let running = task
        task?.cancel()
        condition.broadcast()
        let deadline = Date(timeIntervalSinceNow: 0.3)
        while let running, finishedTask !== running, condition.wait(until: deadline) {}
        clearBuffer()
        condition.unlock()
    }

    /// The network just came back, or the Mac woke up. Skips the current
    /// retry delay, and a connection that stays silent now is a dead one that
    /// nobody closed.
    func retryNow() {
        condition.withLock {
            skipDelay = true
            isSuspect = true
            lastByteAt = min(lastByteAt, now() - limits.stall + 1)
            condition.broadcast()
        }
    }

    private var skipDelay = false
    private var isSuspect = false

    // MARK: Connection (condition held)

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func startTask() {
        var urlRequest = request.urlRequest()
        // Asked for from the first byte on, because many servers can do it
        // and never say so. A channel is never asked.
        if kind == .finite, !decidesKind || position > 0 {
            urlRequest.setValue("bytes=\(position)-", forHTTPHeaderField: "Range")
        }
        bodyEnded = false
        failure = nil
        suspended = false
        connectedAt = nil
        skipBytes = 0
        isSuspect = false
        lastByteAt = now()
        let task = session.dataTask(with: urlRequest)
        task.delegate = self
        self.task = task
        task.resume()
    }

    /// Waits until the connection is gone: a provider that allows one would
    /// refuse the next.
    private func stopTask() {
        guard let running = task else { return }
        running.cancel()
        let deadline = Date(timeIntervalSinceNow: 0.3)
        while finishedTask !== running, condition.wait(until: deadline) {}
        task = nil
    }

    private func waitForResponse() -> StreamError? {
        let deadline = Date(timeIntervalSinceNow: limits.connect)
        while connectedAt == nil {
            if cancelled { return .cancelled }
            if let failure { return failure }
            if bodyEnded { return .ended }
            if !condition.wait(until: deadline) { return .timedOut }
        }
        return nil
    }

    /// Sleeps for the retry delay. False when out of attempts or cancelled.
    private func wait(for error: StreamError) -> Bool {
        guard let delay = retry.nextDelay(now: now()) else { return false }
        skipDelay = false
        let deadline = Date(timeIntervalSinceNow: delay)
        while !cancelled, !skipDelay, deadline.timeIntervalSinceNow > 0 {
            condition.wait(until: deadline)
        }
        return !cancelled
    }

    /// Continues after the body stopped. Returns once a new connection is up.
    private func recover() throws(StreamError) {
        let error = failure ?? .ended
        if let connectedAt { retry.connectionEnded(afterReceivingFor: lastByteAt - connectedAt) }
        _isReconnecting = true
        defer { _isReconnecting = false }
        var last = error
        while true {
            stopTask()
            guard wait(for: last), !cancelled else { throw cancelled ? .cancelled : last }
            startTask()
            guard let failure = waitForResponse() else { break }
            // Right after a drop a provider may still count the old
            // connection and answer 403 or 429, so those retry here too.
            last = failure
            if failure == .cancelled { throw .cancelled }
        }
        if kind == .live { _reconnects += 1 }
    }

    /// A body shorter than its declared length is a dropped connection.
    private var isAtEnd: Bool {
        guard bodyEnded, failure == nil else { return false }
        // A file opened as a channel ends after exactly what it announced.
        if kind == .live { return _reconnects == 0 && response?.length.map { position == $0 } ?? false }
        return response?.length.map { position >= $0 } ?? true
    }

    private func take(into buffer: UnsafeMutableRawPointer, count: Int) -> Int {
        var copied = 0
        while copied < count, let chunk = chunks.first {
            let n = min(count - copied, chunk.count - chunkOffset)
            chunk.withUnsafeBytes { bytes in
                buffer.advanced(by: copied).copyMemory(from: bytes.baseAddress!.advanced(by: chunkOffset), byteCount: n)
            }
            copied += n
            advance(n, in: chunk)
        }
        finishTaking(copied)
        return copied
    }

    private func discard(_ count: Int) {
        var left = count
        while left > 0, let chunk = chunks.first {
            let n = min(left, chunk.count - chunkOffset)
            left -= n
            advance(n, in: chunk)
        }
        finishTaking(count)
    }

    private func advance(_ n: Int, in chunk: Data) {
        chunkOffset += n
        if chunkOffset == chunk.count {
            chunks.removeFirst()
            chunkOffset = 0
        }
    }

    private func finishTaking(_ count: Int) {
        buffered -= count
        position += Int64(count)
        if suspended, buffered <= limits.lowWater {
            suspended = false
            lastByteAt = now() - (isSuspect ? limits.stall - 1 : 0)
            task?.resume()
        }
    }

    private func clearBuffer() {
        chunks.removeAll()
        chunkOffset = 0
        buffered = 0
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        condition.lock()
        defer { condition.unlock() }
        guard dataTask === task, let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            failure = StreamError(status: http.statusCode)
            condition.broadcast()
            completionHandler(.cancel)
            return
        }
        if position > 0, kind == .finite, http.statusCode == 200 {
            // The server ignored the range and is sending from the start.
            skipBytes = position
        }
        if self.response == nil {
            let partial = http.statusCode == 206
            let length = http.expectedContentLength > 0 ? http.expectedContentLength + (partial ? position : 0) : nil
            self.response = Response(
                url: http.url ?? request.url,
                mimeType: http.mimeType,
                length: length,
                acceptsRanges: partial || http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "bytes"
            )
        }
        if decidesKind, let response = self.response {
            decidesKind = false
            kind = response.length == nil && !response.acceptsRanges ? .live : .finite
        }
        connectedAt = now()
        lastByteAt = now()
        condition.broadcast()
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock()
        defer { condition.unlock() }
        guard dataTask === task, !cancelled else { return }
        isSuspect = false
        lastByteAt = now()
        _bytesReceived += Int64(data.count)
        var data = data
        if skipBytes > 0 {
            let n = min(Int(clamping: skipBytes), data.count)
            skipBytes -= Int64(n)
            data = data.dropFirst(n)
            if data.isEmpty { return }
        }
        // Delegate data is often a chain of regions; flatten it once here so
        // reads are plain copies.
        chunks.append(Data(data))
        buffered += data.count
        if !suspended, buffered >= limits.highWater {
            suspended = true
            dataTask.suspend()
        }
        condition.broadcast()
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        condition.lock()
        defer { condition.unlock() }
        finishedTask = task
        if task === self.task {
            if let error, failure == nil {
                failure = StreamError(error)
            } else {
                bodyEnded = true
            }
        }
        condition.broadcast()
    }
}
