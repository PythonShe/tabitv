import Foundation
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
