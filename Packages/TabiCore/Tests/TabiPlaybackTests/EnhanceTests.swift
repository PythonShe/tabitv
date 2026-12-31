import CoreMedia
import CoreVideo
import Foundation
import Synchronization
import Testing
import VideoToolbox
@testable import TabiPlayback

/// What the Enhance switch does to a picture, against the original.
struct Enhancement: CustomStringConvertible {
    var coded = 0.0, filtered = 0.0
    var flickerCoded = 0.0, flickerFiltered = 0.0
    var stretched = 0.0, restored = 0.0
    /// Fine detail compared with the original, 1 being all of it.
    var detailStretched = 0.0, detailRestored = 0.0

    var description: String {
        String(format: "noise %.2f -> %.2f dB, flicker %.2f -> %.2f, upscale %.2f -> %.2f dB, detail %.2f -> %.2f",
               coded, filtered, flickerCoded, flickerFiltered, stretched, restored, detailStretched, detailRestored)
    }

    static func measure(clean: Clip, coded: Clip, small: Clip) throws -> Self {
        let time = 1.0 / 30
        var out = Self()
        let filter = try #require(NoiseFilter(width: clean.width, height: clean.height, isTenBit: false))
        var filtered: [VideoFrame] = []
        for i in 0 ..< coded.count { filtered += filter.process(coded.frame(i, pts: Double(i) * time, duration: time, interlaced: false)) }
        filtered += filter.finish()
        #expect(filtered.count == coded.count)
        let pictures = filtered.map { luma(plain($0.pixelBuffer)) }
        // The first pictures have nothing to compare with.
        let range = 3 ..< coded.count - 3
        for i in range {
            let truth = clean.luma(i), before = coded.luma(i), next = clean.luma(i + 1)
            out.coded += psnr(before, truth) / Double(range.count)
            out.filtered += psnr(pictures[i], truth) / Double(range.count)
            // Change between pictures that the original does not have.
            out.flickerCoded += flicker(before, coded.luma(i + 1), truth, next) / Double(range.count)
            out.flickerFiltered += flicker(pictures[i], pictures[i + 1], truth, next) / Double(range.count)
        }
        let scaler = try #require(SuperResolution.Plan(width: small.width, height: small.height, targetHeight: 2160).flatMap { SuperResolution($0) })
        for i in range {
            let frame = small.frame(i, pts: Double(i) * time, duration: time, interlaced: false), truth = clean.luma(i).map { min(max($0, 16), 235) }
            // The scaler keeps to the legal range, as the display does.
            func legal(_ p: [UInt8]) -> [UInt8] { p.map { min(max($0, 16), 235) } }
            let restored = legal(luma(plain(scaler.process(frame).pixelBuffer))), stretched = legal(stretch(small.luma(i), small.width, small.height))
            out.stretched += psnr(stretched, truth) / Double(range.count)
            out.restored += psnr(restored, truth) / Double(range.count)
            let all = detail(truth, clean.width)
            out.detailStretched += detail(stretched, clean.width) / all / Double(range.count)
            out.detailRestored += detail(restored, clean.width) / all / Double(range.count)
        }
        return out
    }

    private static func plain(_ buffer: CVPixelBuffer) -> CVPixelBuffer {
        var copy: CVPixelBuffer?, session: VTPixelTransferSession?
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Int]()] as CFDictionary, &copy)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        VTPixelTransferSessionTransferImage(session!, from: buffer, to: copy!)
        return copy!
    }

    private static func flicker(_ a: [UInt8], _ b: [UInt8], _ trueA: [UInt8], _ trueB: [UInt8]) -> Double {
        var sum = 0
        for i in 0 ..< a.count { sum += abs((Int(b[i]) - Int(a[i])) - (Int(trueB[i]) - Int(trueA[i]))) }
        return Double(sum) / Double(a.count)
    }

    /// Twice the size with linear steps, as any player does it.
    private static func stretch(_ p: [UInt8], _ width: Int, _ height: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0 ..< height * 2 {
            let fy = max(0, (Double(y) + 0.5) / 2 - 0.5), y0 = Int(fy), y1 = min(height - 1, y0 + 1), wy = fy - Double(y0)
            for x in 0 ..< width * 2 {
                let fx = max(0, (Double(x) + 0.5) / 2 - 0.5), x0 = Int(fx), x1 = min(width - 1, x0 + 1), wx = fx - Double(x0)
                let top = Double(p[y0 * width + x0]) * (1 - wx) + Double(p[y0 * width + x1]) * wx
                let low = Double(p[y1 * width + x0]) * (1 - wx) + Double(p[y1 * width + x1]) * wx
                out[y * width * 2 + x] = UInt8((top * (1 - wy) + low * wy).rounded())
            }
        }
        return out
    }

    private static func detail(_ p: [UInt8], _ width: Int) -> Double {
        var sum = 0
        for y in 1 ..< p.count / width - 1 { for x in 1 ..< width - 1 {
            let i = y * width + x
            sum += abs(4 * Int(p[i]) - Int(p[i - 1]) - Int(p[i + 1]) - Int(p[i - width]) - Int(p[i + width]))
        } }
        return Double(sum)
    }
}

@Suite(.serialized) struct EnhanceTests {
    @Test func enhanceComesCloserToTheOriginal() throws {
        let size = "1280x720", rate = "30"
        func raw(_ name: String, _ input: [String], _ filter: String) throws -> URL {
            try Fixtures.make(name, input + ["-vf", filter + ",format=nv12", "-frames:v", "16", "-f", "rawvideo"])
        }
        // Slow movement over fine structure, a little soft like a camera.
        let clean = try raw("enhance-clean.nv12", ["-f", "lavfi", "-i", "mandelbrot=size=\(size):rate=\(rate):start_scale=0.4:end_scale=0.2"], "gblur=sigma=0.6,limiter=16:235")
        let source = ["-f", "rawvideo", "-pix_fmt", "nv12", "-s", size, "-r", rate, "-i", clean.path]
        let coded = try Fixtures.make("enhance-poor.ts", source + ["-c:v", "mpeg2video", "-b:v", "1200k", "-maxrate", "1500k", "-bufsize", "600k", "-g", "15", "-bf", "2", "-f", "mpegts"])
        let result = try Enhancement.measure(clean: Clip(clean, width: 1280, height: 720),
                                             coded: Clip(raw("enhance-poor.nv12", ["-i", coded.path], "null"), width: 1280, height: 720),
                                             small: Clip(raw("enhance-small.nv12", source, "scale=640:360:flags=area"), width: 640, height: 360))
        print("ENHANCE \(result)")
        #expect(result.filtered > result.coded - 0.3)
        #expect(result.flickerFiltered < result.flickerCoded)
        #expect(result.detailRestored > result.detailStretched * 1.2)
        // A fractal has detail nobody can guess, so this only catches a
        // broken picture. Broadcasts gain half a decibel, see docs/research.md.
        #expect(result.restored > 30)
    }

    private func pattern(_ width: Int, _ height: Int, _ value: (Int, Int) -> Double) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer!, []) }
        for plane in 0 ..< 2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer!, plane)!.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRowOfPlane(buffer!, plane)
            for y in 0 ..< height / (plane + 1) { for x in 0 ..< width { base[y * stride + x] = plane == 0 ? UInt8(value(x, y).rounded()) : 128 } }
        }
        return buffer!
    }

    /// Runs `body` on a thread of its own, which it may never leave.
    private func returns(within time: TimeInterval, _ body: @escaping @Sendable () -> Void) async -> Bool {
        await withCheckedContinuation { answer in
            let done = DispatchSemaphore(value: 0)
            Thread { body(); done.signal() }.start()
            DispatchQueue.global().async { answer.resume(returning: done.wait(timeout: .now() + time) == .success) }
        }
    }

    /// The first film picture can fall on the time of the last field before
    /// it. The noise filter never answers to the same time twice, and the
    /// channel froze.
    @Test(arguments: 0 ..< 5) func filmMayStartAnywhereInItsPattern(start: Int) async {
        let width = 720, height = 480, step = 1001.0 / 30000
        let frames = (start ..< start + 25).map { k in
            let fields = [(0, 0), (1, 1), (1, 2), (2, 3), (3, 3)][k % 5], base = Double(k / 5 * 4)
            let picture = pattern(width, height) { x, y in
                120 + 60 * sin((Double(x) + (base + Double(y & 1 == 0 ? fields.0 : fields.1)) * 12) * 0.2) * cos(Double(y) * 0.1)
            }
            return VideoFrame(pixelBuffer: picture, pts: Double(k - start) * step, duration: step, isInterlaced: true, displayAspect: 4 / 3, color: .hd)
        }
        let times = Mutex<[TimeInterval]>([]), film = Mutex(false)
        #expect(await returns(within: 10) {
            let processor = FrameProcessor()
            for frame in frames { processor.process(frame) { picture in times.withLock { $0.append(picture.pts) } } }
            film.withLock { $0 = processor.isFilm }
            processor.finish { picture in times.withLock { $0.append(picture.pts) } }
        })
        let out = times.withLock { $0 }
        #expect(film.withLock { $0 } && out.count > 20)
        #expect(zip(out, out.dropFirst()).allSatisfy { $0 < $1 })
    }

    @Test func picturesWithTheSameTimeStopNothing() async {
        let picture = pattern(640, 360) { x, y in 120 + 60 * sin(Double(x) * 0.3 + Double(y) * 0.4) }
        let frames = (0 ..< 20).map { VideoFrame(pixelBuffer: picture, pts: Double($0 / 2) / 30, duration: 1.0 / 30, displayAspect: 16 / 9, color: .hd) }
        let count = Mutex(0)
        #expect(await returns(within: 10) {
            let processor = FrameProcessor(), filter = NoiseFilter(width: 640, height: 360, isTenBit: false)
            for frame in frames {
                processor.process(frame) { _ in count.withLock { $0 += 1 } }
                _ = filter?.process(frame)
            }
            processor.finish { _ in count.withLock { $0 += 1 } }
        })
        #expect(count.withLock { $0 } == 10)
    }

    @Test func strongColoursStayStrongAndInPlace() throws {
        let width = 640, height = 360
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        for y in 0 ..< height { memset(CVPixelBufferGetBaseAddressOfPlane(buffer!, 0)! + y * CVPixelBufferGetBytesPerRowOfPlane(buffer!, 0), 63, width) }
        // Red on the left, blue on the right.
        for y in 0 ..< height / 2 {
            let row = (CVPixelBufferGetBaseAddressOfPlane(buffer!, 1)! + y * CVPixelBufferGetBytesPerRowOfPlane(buffer!, 1)).assumingMemoryBound(to: UInt8.self)
            for x in 0 ..< width / 2 { row[x * 2] = x < width / 4 ? 102 : 240; row[x * 2 + 1] = x < width / 4 ? 240 : 118 }
        }
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        let scaler = try #require(SuperResolution.Plan(width: width, height: height, targetHeight: 720).flatMap { SuperResolution($0) })
        let out = scaler.process(VideoFrame(pixelBuffer: buffer!, pts: 0, duration: 1, displayAspect: 16 / 9, color: .hd)).pixelBuffer
        #expect(CVPixelBufferGetWidth(out) == width * 2)
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let row = (CVPixelBufferGetBaseAddressOfPlane(out, 1)! + height / 2 * CVPixelBufferGetBytesPerRowOfPlane(out, 1)).assumingMemoryBound(to: UInt8.self)
        #expect(abs(Int(row[100 * 2]) - 102) <= 1 && abs(Int(row[100 * 2 + 1]) - 240) <= 1)
        #expect(abs(Int(row[540 * 2]) - 240) <= 1 && abs(Int(row[540 * 2 + 1]) - 118) <= 1)
        // Sample 160 was the first blue one and sat on pixel 320, now 640.
        #expect(row[322 * 2] > 230 && row[317 * 2] < 112)
    }

    /// A decoder's own buffers have no spare rows below the picture, and the
    /// scaler used to hand those pictures back untouched.
    @Test(arguments: [(480, 270, 1), (640, 360, 1), (720, 480, 1), (720, 576, 1), (1024, 576, 2), (1280, 720, 2), (1440, 1080, 4), (1920, 1080, 6), (1920, 1088, 6)])
    func everySizeUpToFullIsEnlarged(width: Int, height: Int, tiles: Int) throws {
        #expect(SuperResolution.Plan(width: width, height: height, targetHeight: height) == nil)
        let plan = try #require(SuperResolution.Plan(width: width, height: height, targetHeight: 2160))
        #expect(plan.tiles == tiles)
        #expect(plan.stepX * (plan.columns - 1) + plan.tileWidth >= width && plan.stepY * (plan.rows - 1) + plan.tileHeight >= height)
        let scaler = try #require(SuperResolution(plan))
        // Waves one can compute at any size, so that a seam has nowhere to hide.
        func wave(_ x: Double, _ y: Double) -> Double { 125 + 50 * sin(x * 0.5 + y * 0.21) + 30 * cos(y * 0.6 - x * 0.13) }
        let out = scaler.process(VideoFrame(pixelBuffer: pattern(width, height) { wave(Double($0) + 0.5, Double($1) + 0.5) }, pts: 0, duration: 1, displayAspect: 16 / 9, color: .hd))
        let scale = Double(plan.scale)
        #expect(out.isEnlarged && out.width == width * plan.scale && out.height == height * plan.scale)
        let made = luma(out.pixelBuffer)
        var worst = 0.0, sum = 0.0, count = 0.0
        for y in stride(from: 0, to: out.height, by: 5) { for x in stride(from: 0, to: out.width, by: 3) {
            let error = abs(Double(made[y * out.width + x]) - wave((Double(x) + 0.5) / scale, (Double(y) + 0.5) / scale))
            sum += error
            count += 1
            if min(x, y) > 8, x < out.width - 8, y < out.height - 8 { worst = max(worst, error) }
        } }
        let mean = sum / count
        print("ENLARGE \(width)x\(height): mean \(mean), worst \(worst)")
        #expect(plan.scale == 2 ? mean < 3.3 && worst < 14 : mean < 6.5 && worst < 18)
    }

    /// Computer screens and some films use all 256 values. The filters may
    /// change that, but then the picture has to say so.
    @Test func fullRangeKeepsItsBlack() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        for plane in 0 ..< 2 { memset(CVPixelBufferGetBaseAddressOfPlane(buffer!, plane)!, plane == 0 ? 0 : 128, CVPixelBufferGetBytesPerRowOfPlane(buffer!, plane) * 720 / (plane + 1)) }
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        let out = Mutex<[VideoFrame]>([])
        let processor = FrameProcessor()
        processor.settings.targetHeight = 2160
        for i in 0 ..< 6 {
            processor.process(VideoFrame(pixelBuffer: buffer!, pts: Double(i) / 30, duration: 1.0 / 30, displayAspect: 16 / 9, color: ColorInfo(fullRange: true))) { picture in out.withLock { $0.append(picture) } }
        }
        processor.finish { picture in out.withLock { $0.append(picture) } }
        #expect(processor.activeStages.contains("noise"))
        let last = try #require(out.withLock { $0.last })
        #expect(last.isEnlarged && Int(luma(last.pixelBuffer)[5000]) == (last.color.fullRange ? 0 : 16))
    }
}
