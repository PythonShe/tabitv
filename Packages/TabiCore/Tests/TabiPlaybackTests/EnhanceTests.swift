import CoreMedia
import CoreVideo
import Foundation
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
        let scaler = try #require(SuperResolution(width: small.width, height: small.height, scale: 2))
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
        let scaler = try #require(SuperResolution(width: width, height: height, scale: 2))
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
    @Test(arguments: [(640, 360, 1280), (720, 480, 1440), (720, 576, 1440), (1280, 720, 1920)])
    func everySizeBelowFullIsEnlarged(width: Int, height: Int, wide: Int) throws {
        let scale = try #require(SuperResolution.scale(width: width, height: height, targetHeight: 2160))
        let scaler = try #require(SuperResolution(width: width, height: height, scale: scale))
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [String: Int]()] as CFDictionary, &buffer)
        let out = scaler.process(VideoFrame(pixelBuffer: buffer!, pts: 0, duration: 1, displayAspect: 16 / 9, color: .hd))
        #expect(out.width == wide)
    }
}
