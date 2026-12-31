import Foundation

/// Turns the timestamps in a stream into one timeline that only moves forward.
///
/// Broadcast timestamps wrap, jump at programme borders and restart when a
/// connection drops. Every stream of a programme jumps at the same place but
/// not in the same packet, so streams share segments: the first one to jump
/// opens a segment, the others join it.
struct TimelineMapper: Sendable {
    struct Limits: Sendable {
        /// Audio, video and captions interleave within this distance.
        var backwardTolerance: TimeInterval = 1
        var forwardTolerance: TimeInterval = 4
        /// A server that replays its burst after a reconnect sends at most
        /// this much again.
        var replayWindow: TimeInterval = 45
        /// How long after a reconnect a step back still counts as a replay.
        var replayWatch: TimeInterval = 5
    }

    enum Result: Equatable, Sendable {
        case time(TimeInterval)
        /// Already played before the connection dropped.
        case duplicate
    }

    private struct Segment { var offset: TimeInterval }

    private struct Track {
        var segment = 0
        var lastRaw: TimeInterval
        var lastDuration: TimeInterval = 0
        /// Dropping replayed packets until the raw time passes this.
        var skipUntil: TimeInterval?
        /// Media time left in which a step back is a replay.
        var watchesReplay: TimeInterval = 0
    }

    var limits = Limits()
    private var segments: [Segment] = []
    private var tracks: [Int: Track] = [:]
    /// The furthest end time handed out, where a new segment begins.
    private(set) var end: TimeInterval = 0

    /// The live source continues on a new connection.
    mutating func sourceReconnected() {
        for id in tracks.keys { tracks[id]?.watchesReplay = limits.replayWatch }
    }

    /// Forgets everything; used after a seek.
    mutating func reset(startingAt time: TimeInterval = 0) {
        self = TimelineMapper(limits: limits)
        end = time
    }

    /// Maps the decode time of the next packet of `track`.
    mutating func map(track id: Int, raw: TimeInterval, duration: TimeInterval) -> Result {
        guard var track = tracks[id] else {
            // A new track belongs to the newest segment.
            if segments.isEmpty { segments.append(Segment(offset: end - raw)) }
            let index = segments.indices.last { isPlausible(raw + segments[$0].offset) } ?? openSegment(raw: raw)
            tracks[id] = Track(segment: index, lastRaw: raw, lastDuration: duration)
            return finish(raw + segments[index].offset, duration)
        }
        defer { tracks[id] = track }

        if let until = track.skipUntil {
            if raw <= until, raw > until - limits.replayWindow { return .duplicate }
            track.skipUntil = nil
            if raw > until, raw - until < limits.forwardTolerance {
                track.lastRaw = raw
                track.lastDuration = duration
                return finish(raw + segments[track.segment].offset, duration)
            }
        }

        let step = raw - track.lastRaw
        let jumped = step < -limits.backwardTolerance || step > limits.forwardTolerance
        if jumped {
            if track.watchesReplay > 0, step < 0, step > -limits.replayWindow {
                track.watchesReplay = 0
                track.skipUntil = track.lastRaw
                return .duplicate
            }
            let newest = segments.count - 1
            if newest > track.segment, isPlausible(raw + segments[newest].offset) {
                track.segment = newest
            } else if step < 0 || abs(raw + segments[track.segment].offset - end) > limits.forwardTolerance {
                track.segment = openSegment(raw: raw)
            }
            // Otherwise only this track was silent while the others went on.
        }
        track.watchesReplay = max(0, track.watchesReplay - max(0, duration))
        track.lastRaw = raw
        track.lastDuration = duration
        return finish(raw + segments[track.segment].offset, duration)
    }

    /// Maps a presentation time next to a decode time already mapped, or a
    /// caption time that should not move the timeline.
    func offset(forTrack id: Int) -> TimeInterval? {
        if let track = tracks[id] { return segments[track.segment].offset }
        return segments.last?.offset
    }

    private func isPlausible(_ time: TimeInterval) -> Bool {
        time > end - limits.forwardTolerance * 2 && time < end + limits.forwardTolerance * 2
    }

    private mutating func openSegment(raw: TimeInterval) -> Int {
        segments.append(Segment(offset: end - raw))
        return segments.count - 1
    }

    private mutating func finish(_ time: TimeInterval, _ duration: TimeInterval) -> Result {
        end = max(end, time + max(0, duration))
        return .time(time)
    }
}
