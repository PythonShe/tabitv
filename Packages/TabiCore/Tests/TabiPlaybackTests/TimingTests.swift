import CoreVideo
import Foundation
import Testing
@testable import TabiPlayback

@Suite struct TimelineTests {
    private func feed(_ mapper: inout TimelineMapper, _ track: Int, _ raws: [TimeInterval], duration: TimeInterval = 0.033) -> [TimeInterval?] {
        raws.map { if case .time(let t) = mapper.map(track: track, raw: $0, duration: duration) { t } else { nil } }
    }

    @Test func startsAtZeroAndRunsOn() {
        var m = TimelineMapper()
        let out = feed(&m, 0, [1000, 1000.033, 1000.066])
        #expect(out[0] == 0)
        #expect(abs(out[2]! - 0.066) < 1e-6)
    }

    @Test func aForwardJumpLeavesNoGap() {
        var m = TimelineMapper()
        _ = feed(&m, 0, [10, 10.033])
        let out = feed(&m, 0, [9000, 9000.033])
        #expect(abs(out[0]! - 0.066) < 1e-6)
        #expect(out[1]! > out[0]!)
    }

    @Test func soundAndPictureJoinTheSameSegment() {
        var m = TimelineMapper()
        _ = feed(&m, 0, [100, 100.033])
        _ = feed(&m, 1, [100.01], duration: 0.021)
        // The picture jumps first, sound follows with its own stamp.
        let video = feed(&m, 0, [500])[0]!
        let audio = feed(&m, 1, [499.8], duration: 0.021)[0]!
        #expect(abs((video - audio) - 0.2) < 1e-6)
    }

    @Test func replayedPacketsAreDroppedAfterAReconnect() {
        var m = TimelineMapper()
        _ = feed(&m, 0, stride(from: 100.0, through: 110, by: 0.5).map(\.self))
        m.sourceReconnected()
        let out = feed(&m, 0, stride(from: 107.0, through: 111, by: 0.5).map(\.self))
        #expect(out.prefix(7).allSatisfy { $0 == nil })
        #expect(abs(out[7]! - 10.5) < 1e-6)
    }

    @Test func aGapInOneTrackKeepsItInSync() {
        var m = TimelineMapper()
        _ = feed(&m, 0, [100], duration: 0.5)
        _ = feed(&m, 1, [100], duration: 0.5)
        _ = feed(&m, 0, stride(from: 100.5, through: 110, by: 0.5).map(\.self), duration: 0.5)
        let sound = feed(&m, 1, [110, 110.5], duration: 0.5)
        #expect(sound == [10, 10.5])
    }

    @Test func aStepBackLongAfterAReconnectIsNotAReplay() {
        var m = TimelineMapper()
        _ = feed(&m, 0, [100])
        m.sourceReconnected()
        _ = feed(&m, 0, stride(from: 100.5, through: 120, by: 0.5).map(\.self), duration: 0.5)
        #expect(feed(&m, 0, [100]).first! != nil)
    }

    @Test func aBackwardJumpWithoutReconnectKeepsPlaying() {
        var m = TimelineMapper()
        _ = feed(&m, 0, [100, 100.033])
        let out = feed(&m, 0, [50, 50.033])
        #expect(out.allSatisfy { $0 != nil })
        #expect(out[0]! >= 0.06)
    }

    @Test func manyJumpsNeverMoveBackwards() {
        var m = TimelineMapper()
        var last = -1.0
        for base in [5.0, 95_000, 12, 40_000, 3] {
            for i in 0 ..< 50 {
                guard case .time(let t) = m.map(track: 0, raw: base + Double(i) / 30, duration: 1 / 30) else { continue }
                #expect(t > last)
                last = t
            }
        }
        #expect(abs(last - 249.0 / 30) < 0.01)
    }
}

@Suite struct RetryTests {
    @Test func backsOffAndGivesUp() {
        var p = RetryPolicy()
        #expect(p.nextDelay(now: 0) == 0)
        #expect(p.nextDelay(now: 1) == 0.5)
        #expect(p.nextDelay(now: 2) == 1)
        for t in 3 ... 6 { _ = p.nextDelay(now: Double(t)) }
        #expect(p.nextDelay(now: 30) == 8)
        #expect(p.nextDelay(now: 55) == nil)
    }

    @Test func aHealthyConnectionStartsOver() {
        var p = RetryPolicy()
        for t in 0 ..< 5 { _ = p.nextDelay(now: Double(t)) }
        p.connectionEnded(afterReceivingFor: 1)
        #expect(p.nextDelay(now: 5)! > 0)
        p.connectionEnded(afterReceivingFor: 10)
        #expect(p.nextDelay(now: 100) == 0)
    }
}

@Suite struct BufferPolicyTests {
    @Test func startsQuicklyThenBuildsACushion() {
        var p = BufferPolicy(isLive: true)
        #expect(p.resumeThreshold < 0.5)
        #expect(p.rate(buffered: 0.5, now: 0) < 1)
        #expect(p.rate(buffered: 2.5, now: 1) < 1)
        #expect(p.rate(buffered: 3.1, now: 2) == 1)
        #expect(p.rate(buffered: 2.5, now: 3) == 1)
    }

    @Test func everyStallAsksForMore() {
        var p = BufferPolicy(isLive: true)
        var last = p.target
        for i in 1 ... 4 {
            p.stalled(now: Double(i))
            #expect(p.target >= last)
            last = p.target
        }
        #expect(p.target <= p.limits.maxTarget)
        #expect(p.resumeThreshold >= 1)
        #expect(p.resumeThreshold <= p.limits.maxTarget / 2)
    }

    @Test func calmLowersTheTargetAgain() {
        var p = BufferPolicy(isLive: true)
        p.stalled(now: 0)
        let raised = p.target
        _ = p.rate(buffered: 20, now: 200)
        #expect(p.target < raised)
    }

    @Test func moviesPlayAtNormalSpeed() {
        var p = BufferPolicy(isLive: false)
        #expect(p.rate(buffered: 0.1, now: 0) == 1)
        #expect(p.rate(buffered: 100, now: 0) == 1)
    }
}

@Suite struct CadenceTests {
    private func metrics(_ c: Bool, _ p: Bool) -> CadenceDetector.Metrics {
        .init(current: c ? 0 : 200, previous: p ? 0 : 200, totalCurrent: c ? 10 : 9000, totalPrevious: p ? 10 : 9000)
    }

    /// What 3:2 film measures as, starting at the repeated frame.
    private let film: [(Bool, Bool)] = [(false, true), (false, true), (true, false), (true, false), (true, false)]

    @Test func locksOntoFilmAndSpacesItEvenly() {
        var d = CadenceDetector()
        var times: [Double] = []
        for i in 0 ..< 60 {
            let (c, p) = film[i % 5]
            if case .weave(_, let shift) = d.decide(metrics(c, p)), d.isFilm { times.append(Double(i) * 2 + shift) }
        }
        #expect(d.isFilm)
        let steps = zip(times, times.dropFirst()).map { $1 - $0 }
        #expect(steps.count > 30)
        #expect(steps.allSatisfy { abs($0 - 2.5) < 1e-9 })
    }

    @Test func realInterlaceIsInterpolated() {
        var d = CadenceDetector()
        for _ in 0 ..< 30 { #expect(d.decide(metrics(false, false)) == .interpolate) }
        #expect(!d.isFilm)
    }

    @Test func stillPicturesProveNothing() {
        var d = CadenceDetector()
        for _ in 0 ..< 30 { #expect(d.decide(metrics(true, true)) == .interpolate) }
        #expect(!d.isFilm)
    }

    /// Slow motion combs so little that single frames look whole.
    @Test func slowMotionKeepsAllItsPictures() {
        var d = CadenceDetector()
        for i in 0 ..< 60 { #expect(d.decide(metrics(i % 4 != 0, i % 3 == 0)) == .interpolate) }
        d.reset()
        for i in 0 ..< 60 { #expect(d.decide(metrics(true, i % 2 == 0)) == .interpolate) }
    }

    @Test func filmSurvivesAStillSceneAndEndsAtVideo() {
        var d = CadenceDetector()
        for i in 0 ..< 20 { _ = d.decide(metrics(film[i % 5].0, film[i % 5].1)) }
        #expect(d.isFilm)
        for _ in 20 ..< 30 { _ = d.decide(metrics(true, true)) }
        #expect(d.isFilm)
        #expect(d.decide(metrics(false, false)) == .interpolate)
        #expect(!d.isFilm)
    }

    @Test func thirtyFramePicturesAreWovenWhole() {
        var d = CadenceDetector()
        for _ in 0 ..< 9 { #expect(d.decide(metrics(true, false)) == .interpolate) }
        for _ in 0 ..< 20 { #expect(d.decide(metrics(true, false)) == .weave(.current, shift: 0)) }
        // A still moment changes nothing, real interlace does at once.
        for _ in 0 ..< 10 { #expect(d.decide(metrics(true, true)) == .weave(.current, shift: 0)) }
        for _ in 0 ..< 20 { #expect(d.decide(metrics(true, false)) == .weave(.current, shift: 0)) }
        #expect(d.decide(metrics(false, false)) == .interpolate)
        #expect(!d.isFilm)
    }

    @Test func slowMotionAfterACutIsNotTakenForWholePictures() {
        var d = CadenceDetector()
        for _ in 0 ..< 20 { _ = d.decide(metrics(true, false)) }
        #expect(d.decide(metrics(true, false)) == .weave(.current, shift: 0))
        for _ in 0 ..< 12 { _ = d.decide(metrics(true, true)) }
        for _ in 0 ..< 20 { #expect(d.decide(metrics(true, true)) == .interpolate) }
    }
}

@Suite struct RefreshTests {
    /// 60 pictures a second on 165 refreshes stay for two or three of them,
    /// also when a callback goes missing now and then.
    @Test func leftOutRefreshesDoNotMovePictures() {
        let step = 1.0 / 165
        func longest(_ missing: Set<Int>) -> (shown: [Int], late: Int) {
            var refresh = RefreshLength()
            let queue = FrameQueue(capacity: 100)
            for i in 0 ..< 60 { queue.append(VideoFrame(pixelBuffer: blank, pts: Double(i) / 60, duration: 1.0 / 60, displayAspect: 1, color: .hd)) }
            var shown: [Int] = []
            for k in 0 ..< 160 where !missing.contains(k) {
                refresh.note(1 + Double(k) * step)
                if queue.next(at: Double(k) * step, halfRefresh: refresh.length / 2) != nil { shown.append(k) }
            }
            return (shown, queue.lateFrames)
        }
        let whole = longest([]), gaps = longest([40, 81, 82, 120])
        #expect(zip(whole.shown.dropFirst(3), whole.shown.dropFirst(4)).allSatisfy { (2 ... 3).contains($1 - $0) })
        // Only a picture due in the gap itself moves.
        #expect(Set(whole.shown).symmetricDifference(gaps.shown).allSatisfy { [40, 41, 81, 82, 83, 120, 121].contains($0) })
        #expect(gaps.late == 0)
    }

    @Test func aSlowerDisplayIsNoticed() {
        var refresh = RefreshLength(), time = 1.0
        for _ in 0 ..< 20 { time += 1.0 / 120; refresh.note(time) }
        #expect(abs(refresh.length - 1.0 / 120) < 1e-6)
        time += 5
        refresh.note(time)
        #expect(abs(refresh.length - 1.0 / 120) < 1e-6)
        for _ in 0 ..< 6 { time += 1.0 / 60; refresh.note(time) }
        #expect(abs(refresh.length - 1.0 / 60) < 1e-6)
    }

    private let blank: CVPixelBuffer = {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return buffer!
    }()
}
