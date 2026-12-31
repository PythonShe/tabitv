import CoreGraphics
import Foundation

/// Rendered captions on the timeline. Filled ahead of time on the engine's
/// queue, so the display thread only looks things up.
final class CaptionStore: @unchecked Sendable {
    private struct Entry {
        var start: TimeInterval
        var end: TimeInterval
        var overlays: [Overlay]
        var version: Int
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var counter = 0

    /// Shows `overlays` from `start` until `end` or the next entry. An empty
    /// list clears the screen.
    func add(_ overlays: [Overlay], start: TimeInterval, end: TimeInterval, replaces: Bool) {
        lock.withLock {
            counter += 1
            if replaces {
                for i in entries.indices where entries[i].end > start { entries[i].end = start }
            }
            entries.append(Entry(start: start, end: end, overlays: overlays, version: counter))
            if entries.count > 64 { entries.removeFirst(entries.count - 64) }
        }
    }

    func current(at time: TimeInterval) -> (version: Int, items: [Overlay]) {
        lock.withLock {
            // Pictures of text are large, and a seek brings its own.
            if let first = entries.first, first.end < time - 5 { entries.removeAll { $0.end < time - 5 } }
            let live = entries.filter { $0.start <= time && time < $0.end && !$0.overlays.isEmpty }
            var hasher = Hasher()
            live.forEach { hasher.combine($0.version) }
            return (live.isEmpty ? 0 : hasher.finalize(), live.flatMap(\.overlays))
        }
    }

    var count: Int { lock.withLock { entries.count } }
    func clear() { lock.withLock { entries.removeAll() } }
}
