import Foundation

/// Packets waiting for one decoder. The demuxer appends, the decoder takes.
final class PacketQueue: @unchecked Sendable {
    enum Item {
        case packet(MediaPacket)
        /// Everything before this belongs to an older position. Pictures
        /// and sound before `from` are not meant to be seen. `epoch` counts
        /// the seeks, to tell late output of the old position apart.
        case flush(from: TimeInterval, epoch: Int)
        case end
    }

    private let condition = NSCondition()
    private var items: [Item?] = []
    private var head = 0
    private var _bytes = 0
    private var _lastEnd: TimeInterval?
    private var ended = false
    private var closed = false

    var bytes: Int { condition.withLock { _bytes } }
    /// Where the queued media ends on the timeline.
    var lastEnd: TimeInterval? { condition.withLock { _lastEnd } }
    var isEmpty: Bool { condition.withLock { head == items.count } }
    var hasEnded: Bool { condition.withLock { ended } }

    func append(_ packet: MediaPacket) {
        condition.withLock {
            guard !closed else { return }
            items.append(.packet(packet))
            _bytes += packet.size
            _lastEnd = max(_lastEnd ?? -.infinity, packet.dts + packet.duration)
            ended = false
            condition.signal()
        }
    }

    func appendEnd() {
        condition.withLock {
            guard !ended else { return }
            ended = true
            items.append(.end)
            condition.signal()
        }
    }

    /// Drops what is queued and tells the decoder to start over.
    func flush(from time: TimeInterval, epoch: Int) {
        condition.withLock {
            items = [.flush(from: time, epoch: epoch)]
            head = 0
            _bytes = 0
            _lastEnd = nil
            ended = false
            condition.signal()
        }
    }

    func close() {
        condition.withLock {
            closed = true
            items.removeAll()
            head = 0
            _bytes = 0
            condition.broadcast()
        }
    }

    /// Drops packets that end before `time`. For tracks nobody listens to,
    /// which stay queued so that switching to them is instant.
    func trim(before time: TimeInterval) {
        condition.withLock {
            while head < items.count {
                switch items[head] {
                case .packet(let packet)? where packet.dts + packet.duration < time: _bytes -= packet.size
                // A track nobody hears has no decoder to reset.
                case .flush: break
                default: return
                }
                advance()
            }
        }
    }

    /// Takes the next packet if it is due by `time`. For captions.
    func next(dueBy time: TimeInterval) -> Item? {
        condition.withLock {
            guard head < items.count, let item = items[head] else { return nil }
            if case .packet(let packet) = item {
                guard packet.pts <= time else { return nil }
                _bytes -= packet.size
            }
            advance()
            return item
        }
    }

    /// Waits for the next item, up to `timeout`.
    func next(timeout: TimeInterval) -> Item? {
        condition.withLock {
            let deadline = Date(timeIntervalSinceNow: timeout)
            while head == items.count, !closed {
                if !condition.wait(until: deadline) { return nil }
            }
            guard !closed, let item = items[head] else { return nil }
            if case .packet(let packet) = item { _bytes -= packet.size }
            advance()
            return item
        }
    }

    private func advance() {
        items[head] = nil
        head += 1
        // Compacting in batches keeps this O(1) per packet.
        if head > 256, head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
    }
}
