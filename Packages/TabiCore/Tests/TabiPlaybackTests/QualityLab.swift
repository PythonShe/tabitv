import Foundation
import Metal
import Testing
@testable import TabiPlayback

/// Compares the deinterlacer with the truth on footage of your choice:
/// TABI_LAB=a.nv12:b.nv12 (raw 1440x1080 NV12 at 60 pictures a second).
@Suite struct QualityLab {
    static let clips = ProcessInfo.processInfo.environment["TABI_LAB"]?.split(separator: ":").map(String.init) ?? []

    @Test(.enabled(if: !clips.isEmpty), arguments: clips) func deinterlacing(path: String) throws {
        let clip = try Clip(URL(filePath: path))
        let deinterlacer = try #require(Deinterlacer())
        let time = 1001.0 / 30000
        var out: [VideoFrame] = []
        for i in 0 ..< clip.count / 2 { out += deinterlacer.process(clip.interlaced(i, pts: Double(i) * time, duration: time)) }
        var total = 0.0, count = 0
        for frame in out {
            let k = Int((frame.pts / (time / 2)).rounded())
            guard k > 2, k < clip.count - 2 else { continue }
            total += pow(10, -psnr(luma(frame.pixelBuffer), clip.luma(k)) / 10)
            count += 1
        }
        print("LAB \(path.split(separator: "/").last!): \(-10 * log10(total / Double(count))) dB over \(count) pictures")
    }

    /// TABI_ENHANCE=<clean.nv12>:<the same after a bad encoder.nv12>:<at half
    /// size.nv12>, the first two 1280x720 and the last 640x360.
    static let pair = ProcessInfo.processInfo.environment["TABI_ENHANCE"]?.split(separator: ":").map(String.init) ?? []

    @Test(.enabled(if: pair.count == 3)) func enhancement() throws {
        let clean = try Clip(URL(filePath: Self.pair[0]), width: 1280, height: 720)
        let report = try Enhancement.measure(clean: clean, coded: Clip(URL(filePath: Self.pair[1]), width: 1280, height: 720),
                                             small: Clip(URL(filePath: Self.pair[2]), width: 640, height: 360))
        print("LAB \(report)")
    }
}

/// Enlarges a still picture the way the window does, with and without super
/// resolution, and compares both with the original:
/// TABI_STILL=<original.nv12>:<width>:<height>:<small.nv12>:<width>:<height>.
@Suite struct EnlargeLab {
    static let still = ProcessInfo.processInfo.environment["TABI_STILL"]?.split(separator: ":").map(String.init) ?? []

    @Test(.enabled(if: still.count == 6)) func enlarging() throws {
        let n = Self.still.map { Int($0) ?? 0 }
        let truth = try Clip(URL(filePath: Self.still[0]), width: n[1], height: n[2]).frame(0, pts: 0, duration: 1, interlaced: false)
        let small = try Clip(URL(filePath: Self.still[3]), width: n[4], height: n[5]).frame(0, pts: 0, duration: 1, interlaced: false)
        let gpu = try #require(GPU.shared), renderer = try #require(VideoRenderer(gpu: .shared))
        func draw(_ frame: VideoFrame, enhance: Bool) throws -> (picture: [UInt32], time: Double) {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: n[1], height: n[2], mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            let target = try #require(gpu.device.makeTexture(descriptor: d))
            var times: [Double] = []
            for _ in 0 ..< 20 {
                let commands = try #require(gpu.queue.makeCommandBuffer())
                renderer.draw(frame, to: target, enhance: enhance, commands: commands)
                commands.commit()
                commands.waitUntilCompleted()
                times.append((commands.gpuEndTime - commands.gpuStartTime) * 1000)
            }
            var out = [UInt32](repeating: 0, count: n[1] * n[2])
            target.getBytes(&out, bytesPerRow: n[1] * 4, from: MTLRegionMake2D(0, 0, n[1], n[2]), mipmapLevel: 0)
            return (out, times.sorted()[10])
        }
        // Green is most of the brightness.
        func close(_ a: [UInt32], _ b: [UInt32]) -> Double {
            var sum = 0.0
            for i in a.indices { let d = Double((a[i] >> 10) & 1023) - Double((b[i] >> 10) & 1023); sum += d * d }
            return 10 * log10(1023 * 1023 * Double(a.count) / sum)
        }
        let original = try draw(truth, enhance: false).picture
        let scaler = try #require(SuperResolution.Plan(width: n[4], height: n[5], targetHeight: n[2]).flatMap { SuperResolution($0) })
        var times: [Double] = [], large = small
        for _ in 0 ..< 30 { let t = ProcessInfo.processInfo.systemUptime; large = scaler.process(small); times.append((ProcessInfo.processInfo.systemUptime - t) * 1000) }
        var sharpened = large
        sharpened.isEnlarged = false
        for (name, frame, enhance) in [("plain", small, false), ("MetalFX", small, true), ("super resolution", large, true), ("both", sharpened, true)] {
            let made = try draw(frame, enhance: enhance)
            // For the eye: ffmpeg reads these as x2rgb10le.
            if let folder = ProcessInfo.processInfo.environment["TABI_STILL_OUT"] {
                try made.picture.withUnsafeBytes { Data($0) }.write(to: URL(filePath: folder).appending(path: "\(name.prefix(5)).raw"))
            }
            print(String(format: "LAB %@: %.2f dB, drawn in %.2f ms", name, close(made.picture, original), made.time))
        }
        print(String(format: "LAB scaler median %.2f ms", times.sorted()[15]))
    }
}
