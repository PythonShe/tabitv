import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import TabiPlayback

@Suite struct SmoothTimingTests {
    private func run(rate: Double, refresh: Double, pictures: Int = 60) -> (times: [Double], originals: Int) {
        var timing = SmoothTiming(), times: [Double] = [], originals = 0
        let step = SmoothTiming.step(refresh: refresh)
        for i in 0 ..< pictures {
            let (ticks, shows) = timing.ticks(from: Double(i) / rate, to: Double(i + 1) / rate, step: step)
            #expect(ticks.allSatisfy { $0.phase > 0 && $0.phase < 1 })
            times += ticks.map(\.time)
            if shows { times.append(Double(i + 1) / rate); originals += 1 }
        }
        return (times, originals)
    }

    @Test(arguments: [(24.0, 120.0, 60), (23.976, 120, 60), (30, 120, 60), (24, 60, 30), (23.976, 59.94, 30), (25, 60, 12), (30, 60, 60), (25, 50, 60)])
    func everyRefreshHasItsPicture(rate: Double, display: Double, originals: Int) {
        let out = run(rate: rate, refresh: 1 / display)
        #expect(out.originals == originals)
        #expect(abs(Double(out.times.count) / (60 / rate) - display) < display * 0.01)
        #expect(zip(out.times, out.times.dropFirst()).allSatisfy { abs(($1 - $0) * display - 1) < 0.08 })
    }

    @Test(arguments: [(24.0, 165.0, 82.5), (30, 165, 82.5), (30, 144, 72), (24, 240, 120)])
    func aFastDisplayShowsEachPictureTwice(rate: Double, display: Double, wanted: Double) {
        let out = run(rate: rate, refresh: 1 / display)
        #expect(abs(Double(out.times.count) / (60 / rate) - wanted) < 1)
        #expect(zip(out.times, out.times.dropFirst()).allSatisfy { abs(($1 - $0) * wanted - 1) < 0.08 })
    }

    private func verdict(_ gaps: [Double], _ differences: [Double]) -> MotionVerdict {
        var verdict = MotionVerdict()
        for i in 0 ..< 60 {
            verdict.note(gap: gaps[i % gaps.count], .init(difference: differences[i % differences.count], replaced: 0.2, histogram: 0))
        }
        return verdict
    }

    @Test func onlyFilmAndDramaGetPicturesInBetween() {
        #expect(verdict([1.0 / 24], [2, 2.2, 1.9]).isFilm)
        #expect(verdict([1001.0 / 30000], [2, 5, 3]).isFilm)
        // Nothing moves, only noise.
        #expect(verdict([1.0 / 24], [0.1, 0.15, 0.02]).isFilm)
        #expect(!verdict([1.0 / 60], [2]).isFilm)
        #expect(!verdict([1.0 / 50], [2]).isFilm)
        // Drawn on twos and on threes, and 24 pictures sent as 30.
        for held in [[3, 0.2], [3, 0.2, 0.25], [2, 2, 2, 2, 0.1]] {
            let verdict = verdict([1.0 / 24], held)
            #expect(verdict.isDrawn && !verdict.isFilm)
        }
        var back = verdict([1.0 / 24], [3, 0.2])
        for _ in 0 ..< 40 { back.note(gap: 1.0 / 24, .init(difference: 2, replaced: 0.2, histogram: 0)) }
        #expect(back.isFilm)
    }

    /// Beside a cut every other picture looks held.
    @Test func cutsDoNotMakeFilmLookDrawn() {
        var film = MotionVerdict(), drawn = MotionVerdict()
        for i in 0 ..< 200 {
            let cut = i % 12 == 5
            film.note(gap: 1.0 / 24, .init(difference: cut ? 40 : 2, replaced: cut ? 35 : 0.2, histogram: 0))
            drawn.note(gap: 1.0 / 24, .init(difference: cut ? 40 : i % 2 == 0 ? 3 : 0.2, replaced: cut ? 35 : 0.2, histogram: 0))
            if i > 40 { #expect(film.isFilm && drawn.isDrawn) }
        }
    }

    @Test func aBusyMomentDoesNotEndItForGood() {
        var load = LoadMeter()
        func run(_ seconds: Double, work: Double) {
            for _ in 0 ..< Int(seconds * 24) { load.note(work: work / 24, media: 1.0 / 24, isAhead: false, running: [.smoothMotion]) }
        }
        run(10, work: 0.5)
        #expect(load.dropped.isEmpty)
        while load.dropped.isEmpty { run(0.05, work: 1.5) }
        #expect(load.dropped == [.smoothMotion])
        run(290, work: 0.3)
        #expect(load.dropped == [.smoothMotion])
        run(15, work: 0.3)
        #expect(load.dropped.isEmpty)
        // The second time it waits longer, unless it is switched on anew.
        while load.dropped.isEmpty { run(0.05, work: 1.5) }
        run(400, work: 0.3)
        #expect(load.dropped == [.smoothMotion])
        load.restoreSmoothMotion()
        #expect(load.dropped.isEmpty)
    }
}

/// With the models of the system, one after the other: they share one engine.
@Suite(.serialized) struct SmoothPictureTests {
    static let width = 1920, height = 1080

    private func picture(_ time: Double, width: Int = width, _ value: (Double, Double) -> Double) -> VideoFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, Self.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer!, []) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer!, 0)!.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRowOfPlane(buffer!, 0)
        for y in 0 ..< Self.height { for x in 0 ..< width { base[y * stride + x] = UInt8(value(Double(x) * Double(Self.width) / Double(width), Double(y))) } }
        let colour = CVPixelBufferGetBaseAddressOfPlane(buffer!, 1)!.assumingMemoryBound(to: UInt8.self), wide = CVPixelBufferGetBytesPerRowOfPlane(buffer!, 1)
        for y in 0 ..< Self.height / 2 { for x in 0 ..< width / 2 { colour[y * wide + x * 2] = 90; colour[y * wide + x * 2 + 1] = 170 } }
        return VideoFrame(pixelBuffer: buffer!, pts: time, duration: 1.0 / 24, displayAspect: 16 / 9, color: .hd)
    }

    /// Blobs of many sizes, so that nothing looks like its neighbour.
    private func scene(_ x: Double, _ y: Double) -> Double {
        120 + 35 * sin(x * 0.021 + 1.3 * sin(y * 0.013)) + 30 * sin(y * 0.034 + 1.7 * sin(x * 0.0097)) + 20 * sin((x + y * 1.7) * 0.057)
    }

    private func ready() async throws -> MotionSmoother {
        let smoother = try #require(MotionSmoother())
        smoother.start()
        // The very first time the system compiles its models.
        for _ in 0 ..< 600 where !smoother.isReady && !smoother.hasFailed { try await Task.sleep(for: .milliseconds(100)) }
        try #require(smoother.isReady)
        return smoother
    }

    private let changed = MotionVerdict.Change(difference: 3, replaced: 1, histogram: 0.01)

    private func difference(_ a: VideoFrame, _ b: VideoFrame, x: Range<Int>, y: Range<Int>) -> Double {
        let one = luma(a.pixelBuffer), two = luma(b.pixelBuffer)
        var sum = 0
        for j in y { for i in x { sum += abs(Int(one[j * Self.width + i]) - Int(two[j * Self.width + i])) } }
        return Double(sum) / Double(x.count * y.count)
    }

    @Test(arguments: [1920, 1440]) func whatMovesIsFoundHalfway(width: Int) async throws {
        let smoother = try await ready()
        func at(_ k: Double) -> VideoFrame { picture(k / 24, width: width) { x, y in scene(x - k * 24, y - k * 8) } }
        _ = smoother.finish(smoother.prepare(at(0), change: nil, step: 1.0 / 48))
        _ = smoother.finish(smoother.prepare(at(1), change: changed, step: 1.0 / 48))
        let out = smoother.finish(smoother.prepare(at(2), change: changed, step: 1.0 / 48))
        try #require(out.count == 2)
        #expect(abs(out[0].pts - 1.5 / 24) < 1e-9 && abs(out[1].pts - 2.0 / 24) < 1e-9)
        #expect(out.allSatisfy { $0.width == Self.width && $0.height == Self.height })
        let truth = picture(0) { x, y in scene(x - 36, y - 12) }
        let inside = (x: 200 ..< 1720, y: 150 ..< 930)
        let made = difference(out[0], truth, x: inside.x, y: inside.y), held = difference(out[1], truth, x: inside.x, y: inside.y)
        print("SMOOTH \(width): made \(made), held \(held)")
        #expect(made < 2 && made * 5 < held)
        // Colour comes through unchanged.
        CVPixelBufferLockBaseAddress(out[0].pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out[0].pixelBuffer, .readOnly) }
        let colour = (CVPixelBufferGetBaseAddressOfPlane(out[0].pixelBuffer, 1)! + 270 * CVPixelBufferGetBytesPerRowOfPlane(out[0].pixelBuffer, 1)).assumingMemoryBound(to: UInt8.self)
        #expect(abs(Int(colour[900]) - 90) <= 1 && abs(Int(colour[901]) - 170) <= 1)
    }

    /// Conversion alone shows a caption half there for a moment.
    @Test func aCaptionAppearsAtOnce() async throws {
        let smoother = try await ready()
        func at(_ k: Double, caption: Bool) -> VideoFrame {
            picture(k / 24) { x, y in
                caption && y > 850 && y < 950 && x > 500 && x < 1400 && Int(x) % 60 < 35 && Int(y) % 50 < 38 ? 235 : scene(x - k * 6, y)
            }
        }
        _ = smoother.finish(smoother.prepare(at(0, caption: false), change: nil, step: 1.0 / 96))
        _ = smoother.finish(smoother.prepare(at(1, caption: false), change: changed, step: 1.0 / 96))
        let out = smoother.finish(smoother.prepare(at(2, caption: true), change: changed, step: 1.0 / 96))
        try #require(out.count == 4)
        let area = (x: 500 ..< 1400, y: 850 ..< 950)
        for (i, frame) in out.prefix(3).enumerated() {
            let without = difference(frame, at(1 + Double(i + 1) / 4, caption: false), x: area.x, y: area.y)
            let with = difference(frame, at(1 + Double(i + 1) / 4, caption: true), x: area.x, y: area.y)
            print("CAPTION \(i): \(without) from none, \(with) from there")
            #expect(min(without, with) < 9)
        }
    }

    /// Pictures already on their way must not each wait for it.
    @Test func whatIsStuckIsAskedOnce() async throws {
        let smoother = try await ready(), asked = Mutex(0)
        smoother.ask = { _, _, _ in
            asked.withLock { $0 += 1 }
            return nil
        }
        var times: [TimeInterval] = []
        for k in 0 ..< 4 {
            let frame = picture(Double(k) / 24) { x, y in scene(x - Double(k) * 8, y) }
            times += smoother.finish(smoother.prepare(frame, change: k == 0 ? nil : changed, step: 1.0 / 96)).map(\.pts)
        }
        #expect(asked.withLock { $0 } == 1 && smoother.hasFailed)
        #expect(times == (0 ..< 4).map { Double($0) / 24 })
    }

    @Test func nothingIsMadeAcrossACut() async throws {
        let smoother = try await ready()
        let one = picture(0) { x, y in scene(x, y) }, two = picture(1.0 / 24) { x, y in 255 - scene(y * 1.7, x) }
        let watch = try #require(MotionWatch())
        #expect(watch.note(one) == nil)
        let change = try #require(watch.note(two))
        #expect(change.isCut)
        _ = smoother.finish(smoother.prepare(one, change: nil, step: 1.0 / 120))
        #expect(smoother.finish(smoother.prepare(two, change: change, step: 1.0 / 120)).map(\.pts) == [two.pts])
        let next = picture(2.0 / 24) { x, y in 255 - scene(y * 1.7, x - 8) }
        let small = try #require(watch.note(next))
        #expect(!small.isCut && !small.isStill)
        #expect(smoother.finish(smoother.prepare(next, change: small, step: 1.0 / 120)).count == 5)
    }

    @Test func filmTurnsSmoothByItselfAndBack() async throws {
        let still = (0 ..< 8).map { k in picture(0) { x, y in scene(x - Double(k) * 10, y) } }
        let times = Mutex<[TimeInterval]>([])
        let seen = await withCheckedContinuation { (done: CheckedContinuation<(Bool, Int, [String], Int), Never>) in
            Thread {
                let processor = FrameProcessor()
                processor.settings.smooth = true
                processor.refresh = 1.0 / 120
                var count = 0, feedTime = 0.0
                func feed(_ duration: TimeInterval) {
                    var frame = still[count % 14 < 8 ? count % 14 : 14 - count % 14]
                    frame.pts = feedTime
                    frame.duration = duration
                    feedTime += duration
                    count += 1
                    processor.process(frame) { made in times.withLock { $0.append(made.pts) } }
                }
                while !processor.activeStages.contains("smooth"), count < 3000 {
                    feed(1.0 / 24)
                    Thread.sleep(forTimeInterval: 0.02)
                }
                let started = processor.activeStages.contains("smooth"), queue = processor.wantedQueue
                for _ in 0 ..< 24 { feed(1.0 / 24) }
                let mark = times.withLock { $0.count }
                for _ in 0 ..< 60 { feed(1.0 / 60) }
                let after = processor.activeStages
                processor.finish { made in times.withLock { $0.append(made.pts) } }
                done.resume(returning: (started, queue, after, mark))
            }.start()
        }
        #expect(seen.0 && seen.1 > 30)
        #expect(!seen.2.contains("smooth"))
        let out = times.withLock { $0 }
        #expect(zip(out, out.dropFirst()).allSatisfy { $0 < $1 })
        // A second of film as 120 pictures, the last few still on their way.
        let film = out[..<seen.3].suffix(60)
        #expect(zip(film, film.dropFirst()).allSatisfy { abs($1 - $0 - 1.0 / 120) < 1e-3 })
    }
}
