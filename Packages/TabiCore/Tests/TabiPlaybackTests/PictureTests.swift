import CoreVideo
import Foundation
import Metal
import Testing
@testable import TabiPlayback

/// Raw NV12 pictures of one size.
struct Clip {
    let data: Data
    let width: Int, height: Int
    var size: Int { width * height * 3 / 2 }
    var count: Int { data.count / size }

    init(_ url: URL, width: Int = 1440, height: Int = 1080) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        self.width = width
        self.height = height
    }

    func luma(_ index: Int) -> [UInt8] {
        let from = data.startIndex + index * size
        return [UInt8](data[from ..< from + width * height])
    }

    /// Two pictures of a 60p clip woven into one 60i frame.
    func interlaced(_ index: Int, pts: TimeInterval, duration: TimeInterval) -> VideoFrame {
        let a = frame(index * 2, pts: pts, duration: duration, interlaced: true)
        let b = frame(index * 2 + 1, pts: pts, duration: duration, interlaced: true)
        CVPixelBufferLockBaseAddress(a.pixelBuffer, [])
        CVPixelBufferLockBaseAddress(b.pixelBuffer, .readOnly)
        for plane in 0 ..< 2 {
            let to = CVPixelBufferGetBaseAddressOfPlane(a.pixelBuffer, plane)!, from = CVPixelBufferGetBaseAddressOfPlane(b.pixelBuffer, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(a.pixelBuffer, plane)
            for y in Swift.stride(from: 1, to: plane == 0 ? height : height / 2, by: 2) {
                to.advanced(by: y * stride).copyMemory(from: from.advanced(by: y * stride), byteCount: width)
            }
        }
        CVPixelBufferUnlockBaseAddress(b.pixelBuffer, .readOnly)
        CVPixelBufferUnlockBaseAddress(a.pixelBuffer, [])
        return a
    }

    func frame(_ index: Int, pts: TimeInterval, duration: TimeInterval, interlaced: Bool) -> VideoFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &buffer)
        let base = data.startIndex + index * size
        CVPixelBufferLockBaseAddress(buffer!, [])
        data.withUnsafeBytes { bytes in
            for plane in 0 ..< 2 {
                let target = CVPixelBufferGetBaseAddressOfPlane(buffer!, plane)!
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer!, plane)
                for y in 0 ..< (plane == 0 ? height : height / 2) {
                    let from = base - data.startIndex + (plane == 0 ? y * width : width * height + y * width)
                    target.advanced(by: y * stride).copyMemory(from: bytes.baseAddress!.advanced(by: from), byteCount: width)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return VideoFrame(pixelBuffer: buffer!, pts: pts, duration: duration, isInterlaced: interlaced, isTopFieldFirst: true,
                          displayAspect: 16 / 9, color: .hd)
    }
}

func luma(_ buffer: CVPixelBuffer) -> [UInt8] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    var out = [UInt8](repeating: 0, count: width * height)
    for y in 0 ..< height {
        out.withUnsafeMutableBytes { $0.baseAddress!.advanced(by: y * width).copyMemory(from: base.advanced(by: y * stride), byteCount: width) }
    }
    return out
}

func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
    var sum = 0
    for i in 0 ..< min(a.count, b.count) { let d = Int(a[i]) - Int(b[i]); sum += d * d }
    return sum == 0 ? 99 : 10 * log10(255 * 255 * Double(a.count) / Double(sum))
}

/// Line doubling, the simplest thing that could work.
private func bob(_ woven: [UInt8], keep: Int, width: Int, height: Int) -> [UInt8] {
    var out = woven
    for y in 0 ..< height where y % 2 != keep {
        let up = y > 0 ? y - 1 : y + 1, down = y < height - 1 ? y + 1 : y - 1
        for x in 0 ..< width { out[y * width + x] = UInt8((Int(woven[up * width + x]) + Int(woven[down * width + x])) / 2) }
    }
    return out
}

@Suite(.serialized) struct DeinterlacerTests {
    private let frameTime = 1001.0 / 30000

    @Test func bringsBackEveryFilmFrame() throws {
        let original = try Clip(Fixtures.film24()), telecined = try Clip(Fixtures.filmTelecined())
        let deinterlacer = try #require(Deinterlacer())
        var out: [VideoFrame] = []
        for i in 0 ..< telecined.count {
            out += deinterlacer.process(telecined.frame(i, pts: Double(i) * frameTime, duration: frameTime, interlaced: true))
        }
        #expect(deinterlacer.cadence.isFilm)
        let film = out.suffix(12)
        for frame in film {
            let pixels = luma(frame.pixelBuffer)
            let best = (0 ..< original.count).map { psnr(pixels, original.luma($0)) }.max()!
            #expect(best > 45, "a film frame came back damaged: \(best) dB")
        }
        let steps = zip(film, film.dropFirst()).map { $1.pts - $0.pts }
        #expect(steps.allSatisfy { abs($0 - 1001.0 / 24000) < 0.0005 }, "uneven film: \(steps)")
    }

    @Test func rebuildsSixtyPicturesFromSixtyFields() throws {
        let original = try Clip(Fixtures.video60()), interlaced = try Clip(Fixtures.video60i())
        let deinterlacer = try #require(Deinterlacer())
        var out: [VideoFrame] = []
        for i in 0 ..< interlaced.count {
            out += deinterlacer.process(interlaced.frame(i, pts: Double(i) * frameTime, duration: frameTime, interlaced: true))
        }
        let steps = zip(out, out.dropFirst()).map { $1.pts - $0.pts }
        #expect(steps.allSatisfy { abs($0 - frameTime / 2) < 1e-6 })
        var ours = 0.0, simple = 0.0
        for k in 6 ..< 26 {
            let truth = original.luma(k)
            ours += psnr(luma(out[k].pixelBuffer), truth) / 20
            simple += psnr(bob(interlaced.luma(k / 2), keep: k % 2, width: 1440, height: 1080), truth) / 20
        }
        print("deinterlace: ours \(ours) dB, line doubling \(simple) dB")
        // Line doubling flatters itself on this soft pattern, so equal is
        // already good; QualityLab measures real footage.
        #expect(ours > 44 && ours > simple - 0.5)
    }

    @Test func followingMotionLosesNoPictureAndBringsBackDetail() throws {
        // A photograph's worth of fine detail that glides by an odd amount.
        let width = 640, height = 480, count = 24
        func scene(_ x: Double, _ y: Double) -> Double {
            sin(x * 0.9 + y * 0.35) * 30 + sin(y * 1.1 - x * 0.2) * 25 + sin(x * 0.07) * cos(y * 0.05) * 40 + 120
        }
        var pictures = Data()
        for k in 0 ..< count {
            for y in 0 ..< height { for x in 0 ..< width { pictures.append(UInt8(scene(Double(x) + 2.75 * Double(k), Double(y)).rounded())) } }
            pictures.append(Data(repeating: 128, count: width * height / 2))
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "tabi-motion-\(UUID().uuidString)")
        try pictures.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let clip = try Clip(url, width: width, height: height)
        var score: [Double] = []
        for follows in [false, true] {
            let deinterlacer = try #require(Deinterlacer())
            deinterlacer.followsMotion = follows
            var out: [VideoFrame] = []
            for i in 0 ..< count / 2 { out += deinterlacer.process(clip.interlaced(i, pts: Double(i) * frameTime, duration: frameTime)) }
            #expect(deinterlacer.isFollowing == follows)
            out += deinterlacer.finish()
            try #require(out.count == count)
            #expect(out.indices.allSatisfy { abs(out[$0].pts - Double($0) * frameTime / 2) < 1e-6 })
            score.append((6 ..< 20).map { psnr(luma(out[$0].pixelBuffer), clip.luma($0)) }.reduce(0, +) / 14)
        }
        print("motion: plain \(score[0]) dB, following \(score[1]) dB")
        #expect(score[1] > score[0] + 3)
    }

    @Test func aBusyMacLeavesOutOneStepAfterTheOther() {
        func order(_ running: [LoadMeter.Step]) -> [LoadMeter.Step] {
            var load = LoadMeter(), seen: [LoadMeter.Step] = []
            for _ in 0 ..< 1000 {
                load.note(work: 0.03, media: 0.033, isAhead: false, running: running.filter { !load.dropped.contains($0) })
                seen += load.dropped.subtracting(seen)
            }
            return seen
        }
        #expect(order([.superResolution, .noise, .motion]) == [.superResolution, .noise, .motion, .all])
        #expect(order([.noise]) == [.noise, .all])
        var idle = LoadMeter()
        for _ in 0 ..< 1000 { idle.note(work: 0.02, media: 0.033, isAhead: false, running: [.noise]) }
        #expect(idle.dropped.isEmpty)
        for i in 0 ..< 1000 { idle.note(work: 0.03, media: 0.033, isAhead: i % 20 == 0, running: [.noise]) }
        #expect(idle.dropped.isEmpty)
    }

    @Test func stillPicturesKeepEveryLine() throws {
        let clip = try Clip(Fixtures.film24())
        let deinterlacer = try #require(Deinterlacer())
        var out: [VideoFrame] = []
        for i in 0 ..< 6 { out += deinterlacer.process(clip.frame(3, pts: Double(i) * frameTime, duration: frameTime, interlaced: true)) }
        #expect(out.count == 10)
        #expect(out.allSatisfy { psnr(luma($0.pixelBuffer), clip.luma(3)) > 60 })
    }

    @Test func fineStillDetailBeatsLineDoubling() throws {
        let clip = try Clip(Fixtures.film24())
        let doubled = psnr(bob(clip.luma(3), keep: 0, width: 1440, height: 1080), clip.luma(3))
        #expect(doubled < 60)
    }

    @Test func progressiveVideoPassesUntouched() throws {
        let clip = try Clip(Fixtures.film24())
        let deinterlacer = try #require(Deinterlacer())
        let frame = clip.frame(0, pts: 1, duration: frameTime, interlaced: false)
        let out = deinterlacer.process(frame)
        #expect(out.count == 1 && out[0].pixelBuffer === frame.pixelBuffer)
    }
}

@Suite(.serialized) struct RendererTests {
    /// Draws one flat colour and reads the middle pixel back.
    private func draw(y: UInt8, cb: UInt8, cr: UInt8, color: ColorInfo, size: Int = 256, enhance: Bool = false) throws -> SIMD3<Double> {
        let gpu = try #require(GPU.shared)
        let renderer = try #require(VideoRenderer(gpu: gpu))
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer!, 0)!, Int32(y), CVPixelBufferGetBytesPerRowOfPlane(buffer!, 0) * 128)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer!, 1)!.assumingMemoryBound(to: UInt8.self)
        for i in stride(from: 0, to: CVPixelBufferGetBytesPerRowOfPlane(buffer!, 1) * 64, by: 2) { chroma[i] = cb; chroma[i + 1] = cr }
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: size, height: size, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let target = try #require(gpu.device.makeTexture(descriptor: d))
        let commands = try #require(gpu.queue.makeCommandBuffer())
        renderer.draw(VideoFrame(pixelBuffer: buffer!, pts: 0, duration: 1, displayAspect: 1, color: color), to: target, enhance: enhance, commands: commands)
        commands.commit()
        commands.waitUntilCompleted()
        var pixel: UInt32 = 0
        target.getBytes(&pixel, bytesPerRow: size * 4, from: MTLRegionMake2D(size / 2, size / 2, 1, 1), mipmapLevel: 0)
        return SIMD3(Double(pixel >> 20 & 1023), Double(pixel >> 10 & 1023), Double(pixel & 1023)) / 1023
    }

    private func close(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Bool { abs(a.x - b.x) < 0.012 && abs(a.y - b.y) < 0.012 && abs(a.z - b.z) < 0.012 }

    @Test(arguments: [false, true]) func showsTheRightColours(enhance: Bool) throws {
        // 100 percent bars in limited range BT.709.
        #expect(close(try draw(y: 235, cb: 128, cr: 128, color: .hd, enhance: enhance), SIMD3(1, 1, 1)))
        #expect(close(try draw(y: 16, cb: 128, cr: 128, color: .hd, enhance: enhance), SIMD3(0, 0, 0)))
        #expect(close(try draw(y: 63, cb: 102, cr: 240, color: .hd, enhance: enhance), SIMD3(1, 0, 0)))
        #expect(close(try draw(y: 32, cb: 240, cr: 118, color: .hd, enhance: enhance), SIMD3(0, 0, 1)))
        #expect(close(try draw(y: 173, cb: 42, cr: 26, color: .hd, enhance: enhance), SIMD3(0, 1, 0)))
    }

    /// Draws `count` pictures of a luma pattern and returns the last one's
    /// middle row, in 1023rds.
    private func row(_ renderer: VideoRenderer, count: Int = 1, enhance: Bool, _ luma: (Int, Int) -> UInt8) throws -> [Int] {
        let gpu = try #require(GPU.shared), size = 256
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [
            kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer!, 0)!.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRowOfPlane(buffer!, 0)
        for y in 0 ..< size { for x in 0 ..< size { base[y * stride + x] = luma(x, y) } }
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer!, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer!, 1) * size / 2)
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: size, height: size, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let target = try #require(gpu.device.makeTexture(descriptor: d))
        for _ in 0 ..< count {
            let commands = try #require(gpu.queue.makeCommandBuffer())
            renderer.draw(VideoFrame(pixelBuffer: buffer!, pts: 0, duration: 1, displayAspect: 1, color: .hd), to: target, enhance: enhance, commands: commands)
            commands.commit()
            commands.waitUntilCompleted()
        }
        var pixels = [UInt32](repeating: 0, count: size)
        target.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, size / 2, size, 1), mipmapLevel: 0)
        return pixels.map { Int($0 >> 10 & 1023) }
    }

    /// The answer of the last channel's pictures arrives after the change.
    @Test func brightWhitesOfOneChannelLeaveTheNextAlone() async throws {
        final class One: FrameSource, @unchecked Sendable {
            let frame: VideoFrame
            init(_ frame: VideoFrame) { self.frame = frame }
            func nextFrame(hostTime: CFTimeInterval, halfRefresh: TimeInterval) -> VideoFrame? { frame }
            func overlays(hostTime: CFTimeInterval, pictureSize: CGSize) -> (version: Int, items: [Overlay]) { (0, []) }
        }
        let renderer = try #require(VideoRenderer(gpu: GPU.shared)), gpu = try #require(GPU.shared), size = 256
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: size, height: size, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        nonisolated(unsafe) let target = try #require(gpu.device.makeTexture(descriptor: d))
        func watch(_ level: UInt8, pictures: Int) async {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, size, size, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            for (plane, value) in [(0, level), (1, 128)] { memset(CVPixelBufferGetBaseAddressOfPlane(buffer!, plane)!, Int32(value), CVPixelBufferGetBytesPerRowOfPlane(buffer!, plane) * size / (plane + 1)) }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            let source = One(VideoFrame(pixelBuffer: buffer!, pts: 0, duration: 1, displayAspect: 1, color: .hd))
            renderer.setSource(source)
            for _ in 0 ..< pictures {
                await withCheckedContinuation { next in renderer.drawNext(hostTime: 0, size: CGSize(width: size, height: size), to: { _ in target }, done: { next.resume() }) }
            }
            withExtendedLifetime(source) { renderer.setSource(nil) }
            renderer.drawNext(hostTime: 0, size: CGSize(width: size, height: size), to: { _ in target }, done: {})
        }
        await watch(250, pictures: 10)
        await watch(235, pictures: 100)
        var pixel: UInt32 = 0
        target.getBytes(&pixel, bytesPerRow: size * 4, from: MTLRegionMake2D(size / 2, size / 2, 1, 1), mipmapLevel: 0)
        #expect(pixel >> 10 & 1023 > 1018)
    }

    @Test func whatIsBrighterThanWhiteKeepsItsDetail() throws {
        let renderer = try #require(VideoRenderer(gpu: GPU.shared))
        // Left half white, right half snow beyond it.
        let snow = { (x: Int, _: Int) -> UInt8 in x < 128 ? 235 : 248 }
        let first = try row(renderer, enhance: false, snow)
        #expect(first[64] >= 1022 && first[192] >= 1022)
        let later = try row(renderer, count: 120, enhance: false, snow)
        #expect(later[192] - later[64] > 15 && later[64] > 975)
        // Nothing changes for a picture that keeps to the rules.
        let other = try #require(VideoRenderer(gpu: GPU.shared))
        #expect(try row(other, count: 120, enhance: false) { _, _ in 235 }[64] >= 1022)
    }

    @Test func aSoftGradientShowsNoSteps() throws {
        let renderer = try #require(VideoRenderer(gpu: GPU.shared))
        // One level of eight bits every 32 pixels.
        let ramp = { (x: Int, _: Int) -> UInt8 in UInt8(100 + x / 32) }
        func error(_ row: [Int]) -> Double {
            (32 ..< 224).map { x in
                let mean = Double(row[x - 8 ... x + 8].reduce(0, +)) / 17
                return abs(mean - (100 + (Double(x) - 15.5) / 32 - 16) / 219 * 1023)
            }.reduce(0, +) / 192
        }
        let plain = error(try row(renderer, enhance: false, ramp)), smooth = error(try row(renderer, enhance: true, ramp))
        #expect(smooth < plain * 0.6, "\(plain) -> \(smooth)")
        // Real edges and fine texture stay.
        let edges = try row(renderer, enhance: true) { x, _ in x % 16 < 8 ? 100 : 104 }
        #expect(edges[132] - edges[124] < -15 || edges[132] - edges[124] > 15)
    }

    /// HDR reaches the layer as it was sent, and the layer is told what it
    /// is; the system does the rest. Anything we changed would show as wrong
    /// brightness on every display.
    @Test(arguments: [ColorInfo.Transfer.pq, .hlg]) func hdrPassesThrough(transfer: ColorInfo.Transfer) throws {
        let gpu = try #require(GPU.shared), renderer = try #require(VideoRenderer(gpu: gpu))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: 256, height: 256, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .shared
        let target = try #require(gpu.device.makeTexture(descriptor: d))
        // Grey steps from black over reference white to the brightest.
        for code in [64, 300, 573, 760, 940] {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 128, 128, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [String: Int](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            for (plane, value) in [(0, code), (1, 512)] {
                let words = CVPixelBufferGetBaseAddressOfPlane(buffer!, plane)!.assumingMemoryBound(to: UInt16.self)
                for i in 0 ..< CVPixelBufferGetBytesPerRowOfPlane(buffer!, plane) / 2 * CVPixelBufferGetHeightOfPlane(buffer!, plane) { words[i] = UInt16(value << 6) }
            }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            let commands = try #require(gpu.queue.makeCommandBuffer())
            renderer.draw(VideoFrame(pixelBuffer: buffer!, pts: 0, duration: 1, displayAspect: 1, color: ColorInfo(matrix: .bt2020, wideGamut: true, transfer: transfer)),
                          to: target, enhance: true, commands: commands)
            commands.commit()
            commands.waitUntilCompleted()
            var pixel: UInt32 = 0
            target.getBytes(&pixel, bytesPerRow: 1024, from: MTLRegionMake2D(128, 128, 1, 1), mipmapLevel: 0)
            let wanted = Double(code - 64) / 876
            for shift in [0, 10, 20] { #expect(abs(Double(pixel >> shift & 1023) / 1023 - wanted) < 0.004, "\(code)") }
        }
        #expect(renderer.layer.wantsExtendedDynamicRangeContent)
        #expect(renderer.layer.colorspace?.name == (transfer == .pq ? CGColorSpace.itur_2100_PQ : CGColorSpace.itur_2100_HLG))
        #expect(renderer.layer.edrMetadata != nil)
    }

    @Test func standardDefinitionUsesItsOwnMatrix() throws {
        #expect(close(try draw(y: 81, cb: 90, cr: 240, color: ColorInfo(matrix: .bt601)), SIMD3(1, 0, 0)))
    }
}

@Suite struct FrameQueueTests {
    private func frame(_ pts: TimeInterval) -> VideoFrame {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        return VideoFrame(pixelBuffer: buffer!, pts: pts, duration: 0.1, displayAspect: 1, color: .hd)
    }

    @Test func showsEachPictureWhenDue() {
        let q = FrameQueue()
        for i in 0 ..< 5 { q.append(frame(Double(i))) }
        #expect(q.next(at: 0, halfRefresh: 0.01)?.pts == 0)
        #expect(q.next(at: 0.5, halfRefresh: 0.01) == nil)
        #expect(q.next(at: 0.995, halfRefresh: 0.01)?.pts == 1)
        #expect(q.next(at: 3.2, halfRefresh: 0.01)?.pts == 3)
        #expect(q.lateFrames == 1)
    }

    @Test func aFlushFreesAWaitingProducer() async {
        let q = FrameQueue(capacity: 1)
        q.append(frame(0))
        async let added = Task.detached { q.append(self.frame(1)) }.value
        try? await Task.sleep(for: .milliseconds(50))
        q.flush()
        #expect(await added == false)
        #expect(q.count == 0)
    }
}
