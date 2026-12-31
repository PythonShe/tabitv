import Foundation

/// Finished pictures waiting for their moment on screen.
final class FrameQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var frames: [VideoFrame] = []
    private var shown: VideoFrame?
    private var generation = 0
    private var epoch = 0
    private var closed = false
    private var repeats = false
    private var lastQueued: TimeInterval?
    private var _capacity: Int
    private var _refresh: TimeInterval = 1.0 / 60
    private var _late = 0
    private var _total = 0

    init(capacity: Int = 10) { _capacity = capacity }

    /// Pictures that were replaced before the display could show them.
    var lateFrames: Int { condition.withLock { _late } }
    var totalFrames: Int { condition.withLock { _total } }
    var isRepeating: Bool { condition.withLock { repeats } }
    var count: Int { condition.withLock { frames.count } }
    var firstTime: TimeInterval? { condition.withLock { frames.first?.pts } }
    var lastTime: TimeInterval? { condition.withLock { lastQueued } }
    /// How long whoever takes the pictures shows one.
    var refresh: TimeInterval { condition.withLock { _refresh } }
    var capacity: Int {
        get { condition.withLock { _capacity } }
        set { condition.withLock { _capacity = newValue; condition.broadcast() } }
    }

    /// Adds a picture, waiting for room. False when a flush or close made it
    /// obsolete meanwhile.
    ///
    /// - Parameter epoch: the seek the picture belongs to. One interlaced
    ///   picture becomes two, and a flush between them must reject both.
    @discardableResult
    func append(_ frame: VideoFrame, epoch: Int? = nil) -> Bool {
        condition.withLock {
            if let epoch, epoch != self.epoch { return false }
            let started = generation
            while frames.count >= _capacity, !closed, generation == started { condition.wait() }
            guard !closed, generation == started else { return false }
            // Changing between film and video timing can overlap by a field.
            if let last = lastQueued, frame.pts <= last, frame.pts > last - 0.1 { return true }
            frames.append(frame)
            lastQueued = frame.pts
            _total += 1
            return true
        }
    }

    /// The picture for `time`, or nil when the one on screen stays.
    ///
    /// - Parameter halfRefresh: pictures due within this time count as due,
    ///   so that rounding never holds one back a whole refresh.
    func next(at time: TimeInterval, halfRefresh: TimeInterval) -> VideoFrame? {
        condition.withLock {
            // Displays report it with a little noise.
            if abs(halfRefresh * 2 / _refresh - 1) > 0.02 { _refresh = halfRefresh * 2 }
            var due: VideoFrame?
            while let first = frames.first, first.pts <= time + halfRefresh {
                if due != nil { _late += 1 }
                due = first
                frames.removeFirst()
            }
            guard let due else { return nil }
            repeats = false
            condition.broadcast()
            defer { shown = due }
            // The preview picture is already on screen.
            return shown?.pts == due.pts ? nil : due
        }
    }

    /// The first picture regardless of the clock, so that a new channel
    /// shows something while sound is still buffering.
    func takeFirst() -> VideoFrame? {
        condition.withLock {
            if repeats, let shown {
                repeats = false
                return shown
            }
            guard shown == nil, let first = frames.first else { return nil }
            shown = first
            return first
        }
    }

    /// Hands out the picture on screen once more, for whoever shows the
    /// pictures from now on.
    func repeatShown() { condition.withLock { repeats = shown != nil } }

    /// Lets go of pictures nobody collected, as when the window is hidden.
    func dropLate(before time: TimeInterval) {
        condition.withLock {
            let old = frames.prefix { $0.pts < time }.count
            guard old > 0 else { return }
            frames.removeFirst(old)
            condition.broadcast()
        }
    }

    /// Lets go of what a jump back has put out of reach. Whoever waits for room
    /// would wait until the clock gets there again.
    func dropUnreachable(after time: TimeInterval) {
        condition.withLock {
            guard let first = frames.first, first.pts > time else { return }
            frames.removeAll()
            generation += 1
            lastQueued = nil
            condition.broadcast()
        }
    }

    func flush(epoch: Int? = nil) {
        condition.withLock {
            if let epoch { self.epoch = epoch }
            frames.removeAll()
            generation += 1
            shown = nil
            lastQueued = nil
            condition.broadcast()
        }
    }

    func close() {
        condition.withLock {
            closed = true
            frames.removeAll()
            condition.broadcast()
        }
    }
}
