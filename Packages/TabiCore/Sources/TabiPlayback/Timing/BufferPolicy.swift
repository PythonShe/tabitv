import Foundation

/// Decides when to start, when to wait, and how fast to play so that a live
/// stream survives an unstable network.
///
/// Channels start with little buffered so that changing channel feels
/// instant. Playing a touch slower than real time then builds a cushion, and
/// every stall makes the wanted cushion bigger.
struct BufferPolicy: Sendable {
    struct Limits: Sendable {
        var start: TimeInterval = 0.4
        var firstTarget: TimeInterval = 3
        var maxTarget: TimeInterval = 12
        /// Slowdown while below the target. Pitch is preserved and nobody
        /// notices 2 percent.
        var slowRate = 0.98
        var fastRate = 1.02
        /// Playback further behind than target plus this catches up.
        var excess: TimeInterval = 8
        /// Calm time before the target shrinks one step.
        var calm: TimeInterval = 120
    }

    var limits = Limits()
    var isLive: Bool
    private(set) var target: TimeInterval
    private(set) var stalls = 0
    private var lastStall: TimeInterval?
    private var isRestoring = false
    private var isCatchingUp = false

    init(isLive: Bool, limits: Limits = Limits()) {
        self.isLive = isLive
        self.limits = limits
        target = limits.firstTarget
    }

    /// Seconds that must be buffered before the clock may run.
    var resumeThreshold: TimeInterval {
        stalls == 0 ? limits.start : min(1.0 * Double(1 << min(stalls - 1, 3)), limits.maxTarget / 2)
    }

    mutating func stalled(now: TimeInterval) {
        stalls += 1
        lastStall = now
        target = min(target * 1.6, limits.maxTarget)
    }

    /// The playback rate for the current cushion. Movies always play at 1.
    mutating func rate(buffered: TimeInterval, now: TimeInterval) -> Double {
        guard isLive else { return 1 }
        if let last = lastStall, now - last > limits.calm, target > limits.firstTarget {
            target = max(target / 1.6, limits.firstTarget)
            lastStall = now
            stalls = max(0, stalls - 1)
        }
        // Hysteresis: a rate that flips every second would be audible.
        if buffered < target * 0.6 { isRestoring = true }
        if buffered >= target { isRestoring = false }
        if buffered > target + limits.excess { isCatchingUp = true }
        if buffered < target + limits.excess * 0.5 { isCatchingUp = false }
        return isRestoring ? limits.slowRate : isCatchingUp ? limits.fastRate : 1
    }
}
