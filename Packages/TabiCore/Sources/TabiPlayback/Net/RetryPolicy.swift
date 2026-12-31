import Foundation

/// How long to wait before the next connection attempt, and when to stop.
struct RetryPolicy: Sendable {
    var delays: [TimeInterval] = [0, 0.5, 1, 2, 4, 8]
    /// Give up after this long without a single useful connection.
    var giveUpAfter: TimeInterval = 60
    /// A connection that lasted this long proves the source works, so the
    /// next failure starts from the shortest delay again.
    var healthyAfter: TimeInterval = 3

    private(set) var failures = 0
    private var failingSince: TimeInterval?

    /// The delay before the next attempt, or nil when it is time to give up.
    mutating func nextDelay(now: TimeInterval) -> TimeInterval? {
        let since = failingSince ?? now
        failingSince = since
        let delay = delays[min(failures, delays.count - 1)]
        failures += 1
        return now + delay - since > giveUpAfter ? nil : delay
    }

    mutating func connectionEnded(afterReceivingFor duration: TimeInterval) {
        if duration >= healthyAfter { reset() }
    }

    mutating func reset() {
        failures = 0
        failingSince = nil
    }
}
