import Foundation

/// Finds film inside interlaced video.
///
/// Anime, drama and film reach Japanese viewers as 24 pictures a second
/// spread over 60 fields. Each frame can be put back together without any
/// loss from its first field and either its own second field or the one
/// before; the pattern of which repeats every five frames.
struct CadenceDetector: Sendable {
    /// What the shader measured in one frame.
    struct Metrics: Sendable, Equatable {
        /// Combed pixels in the worst 16x16 block, weaving the frame's own
        /// fields, and weaving with the previous second field.
        var current: UInt32
        var previous: UInt32
        var totalCurrent: UInt32 = 0
        var totalPrevious: UInt32 = 0
    }

    enum Match: Sendable, Equatable { case current, previous }

    enum Decision: Sendable, Equatable {
        /// True interlaced motion: one picture per field.
        case interpolate
        /// One whole picture, shown `shift` fields from the frame's time.
        case weave(Match, shift: Double)
        /// A film picture that was already shown.
        case drop
    }

    /// Same meaning as in common field matchers: this many combed pixels of
    /// 256 make a block visibly combed.
    static let blockLimit: UInt32 = 64

    private struct Sample { var currentClean, previousClean: Bool }

    private var history: [Sample] = []
    /// Frames since the repeated one, while the 3:2 pattern holds.
    private(set) var phase: Int?
    private var overlayMisses = 0
    /// Both fields of a frame show the same moment, 25 or 30 times a second.
    private var whole: Match?
    /// Frames in a row that say nothing for it any more.
    private var idle = 0

    var isFilm: Bool { phase != nil }

    mutating func reset() { self = CadenceDetector() }

    mutating func decide(_ metrics: Metrics) -> Decision {
        let sample = Sample(currentClean: metrics.current < Self.blockLimit, previousClean: metrics.previous < Self.blockLimit)
        history.append(sample)
        if history.count > 15 { history.removeFirst() }

        if let last = phase {
            let now = (last + 1) % 5
            if fits(sample, phase: now) {
                overlayMisses = 0
                phase = now
                return film(now)
            }
            // A crawling caption over film combs in every weave. Keep the
            // pattern while the predicted weave is clearly the better one.
            if !sample.currentClean, !sample.previousClean, overlayMisses < 60, favours(metrics, phase: now) {
                overlayMisses += 1
                phase = now
                return film(now)
            }
            phase = nil
            overlayMisses = 0
        } else if let found = findPhase() {
            phase = found
            whole = nil
            return film(found)
        }

        // One clean frame proves nothing: slow motion combs too little to be
        // seen, and weaving it would halve its pictures.
        if let match = whole {
            // The other weave no longer looks worse: a still picture, or slow
            // motion of sixty fields after a cut.
            let (own, other) = match == .current ? (metrics.totalCurrent, metrics.totalPrevious) : (metrics.totalPrevious, metrics.totalCurrent)
            idle = isClean(sample, match == .current ? .previous : .current) && UInt64(own) * 2 >= UInt64(other) ? idle + 1 : 0
            if !isClean(sample, match) || idle >= 12 { whole = nil }
        }
        if whole == nil {
            idle = 0
            whole = findWhole()
        }
        return whole.map { .weave($0, shift: 0) } ?? .interpolate
    }

    private func isClean(_ sample: Sample, _ match: Match) -> Bool { match == .current ? sample.currentClean : sample.previousClean }

    /// The one weave that was clean for ten frames while the other combed.
    private func findWhole() -> Match? {
        let recent = history.suffix(10)
        guard recent.count == 10 else { return nil }
        return [Match.current, .previous].first { match in
            recent.allSatisfy { isClean($0, match) } && recent.count { !isClean($0, match == .current ? .previous : .current) } >= 6
        }
    }

    /// Phase 0 repeats the picture before it. The shifts put the four film
    /// pictures at even distances over the five frames.
    private func film(_ phase: Int) -> Decision {
        switch phase {
        case 0: .drop
        case 1: .weave(.previous, shift: -1)
        case 2: .weave(.current, shift: -0.5)
        case 3: .weave(.current, shift: 0)
        default: .weave(.current, shift: 0.5)
        }
    }

    private func fits(_ sample: Sample, phase: Int) -> Bool {
        phase <= 1 ? sample.previousClean : sample.currentClean
    }

    private func favours(_ m: Metrics, phase: Int) -> Bool {
        let wanted = phase <= 1 ? m.totalPrevious : m.totalCurrent
        let other = phase <= 1 ? m.totalCurrent : m.totalPrevious
        return UInt64(wanted) * 2 < UInt64(other)
    }

    /// The only phase that explains ten frames in a row, given enough frames
    /// that rule the others out. Still pictures fit everything and prove
    /// nothing.
    private func findPhase() -> Int? {
        guard history.count >= 10 else { return nil }
        let recent = Array(history.suffix(10))
        var found: Int?
        for candidate in 0 ..< 5 {
            var proof = 0
            let explains = recent.indices.allSatisfy { i in
                let phase = ((candidate - (recent.count - 1 - i)) % 5 + 5) % 5
                if phase <= 1, !recent[i].currentClean { proof += 1 }
                return fits(recent[i], phase: phase)
            }
            guard explains, proof >= 3 else { continue }
            if found != nil { return nil }
            found = candidate
        }
        return found
    }
}
