import Foundation

/// A stage with a thread of its own, so that it runs beside the others and
/// not in front of them. Pictures leave it in the order they came.
final class StageThread: @unchecked Sendable {
    private let queue: DispatchQueue
    /// Pictures under way at most. More would only hold memory.
    private let room = DispatchSemaphore(value: 2)
    private let lock = NSLock()
    private var busy: TimeInterval = 0
    private var held: TimeInterval = 0

    init(_ name: String) { queue = DispatchQueue(label: name, qos: .userInteractive) }

    /// - Parameter pass: hands the result on. It may wait there, which is not
    ///   work.
    func run<Result>(_ work: @escaping @Sendable () -> Result, pass: @escaping @Sendable (Result) -> Void) {
        room.wait()
        queue.async { [self] in
            autoreleasepool {
                let start = ProcessInfo.processInfo.systemUptime
                let made = work()
                let end = ProcessInfo.processInfo.systemUptime
                pass(made)
                lock.withLock {
                    busy += end - start
                    held += ProcessInfo.processInfo.systemUptime - end
                }
            }
            room.signal()
        }
    }

    /// Everything has come out when this returns.
    func drain() { queue.sync {} }

    /// Time spent working, and passing the results on, since the last call.
    func takeTimes() -> (busy: TimeInterval, held: TimeInterval) {
        lock.withLock {
            defer { (busy, held) = (0, 0) }
            return (busy, held)
        }
    }
}
