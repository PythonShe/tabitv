import CoreVideo
import Foundation

/// Everything between the decoder and the screen queue: deinterlacing, noise
/// reduction, super resolution. Confined to one engine thread.
final class FrameProcessor {
    struct Settings: Sendable, Equatable {
        var enhance = true
        /// Height of the video area in pixels, to skip work nobody can see.
        var targetHeight = 1080
    }

    var settings = Settings()

    private let deinterlacer = Deinterlacer()
    private var noise: NoiseFilter?
    private var upscaler: SuperResolution?
    private var failedNoise: [Int]?
    private var failedUpscale: [Int]?
    private var load = LoadMeter()
    private var lastTime: TimeInterval?

    /// What the stages are doing, for the debug overlay and tests.
    var activeStages: [String] { (deinterlacer?.isFollowing == true ? ["motion"] : []) + filters }
    private var filters: [String] = []
    var isFilm: Bool { deinterlacer?.cadence.isFilm ?? false }

    func reset() {
        deinterlacer?.reset()
        noise?.reset()
        load.reset()
        lastTime = nil
    }

    func process(_ frame: VideoFrame, output: (VideoFrame) -> Void) {
        let start = ProcessInfo.processInfo.systemUptime
        deinterlacer?.followsMotion = settings.enhance && frame.color.transfer == .sdr && load.level < 2
        for picture in deinterlacer?.process(frame) ?? [frame] where isLater(picture) { enhance(picture, output: output) }
        load.note(work: ProcessInfo.processInfo.systemUptime - start - load.waiting, media: frame.duration,
                  followsMotion: deinterlacer?.isFollowing ?? false)
        load.waiting = 0
    }

    func finish(output: (VideoFrame) -> Void) {
        for picture in deinterlacer?.finish() ?? [] where isLater(picture) { enhance(picture, output: output) }
        for picture in noise?.finish() ?? [] { output(upscale(picture)) }
    }

    /// Changing between film and video timing can overlap by a field. A larger
    /// step back is a new timeline.
    private func isLater(_ picture: VideoFrame) -> Bool {
        if let lastTime, picture.pts <= lastTime + 1e-6, picture.pts > lastTime - 0.1 { return false }
        lastTime = picture.pts
        return true
    }

    /// Time the output callback spent waiting for room, which is not load.
    func noteWaiting(_ time: TimeInterval) { load.waiting += time }

    private func enhance(_ frame: VideoFrame, output: (VideoFrame) -> Void) {
        guard settings.enhance, frame.color.transfer == .sdr, load.level < 3 else {
            for held in noise?.finish() ?? [] { output(held) }
            noise = nil
            upscaler = nil
            filters = []
            output(frame)
            return
        }
        var stages: [String] = []
        let size = [frame.width, frame.height, frame.isTenBit ? 1 : 0]
        if load.level < 1, NoiseFilter.supports(width: frame.width, height: frame.height), failedNoise != size {
            if noise == nil || noise!.width != frame.width || noise!.height != frame.height || noise!.isTenBit != frame.isTenBit {
                for held in noise?.finish() ?? [] { output(upscale(held)) }
                noise = NoiseFilter(width: frame.width, height: frame.height, isTenBit: frame.isTenBit)
                if noise == nil { failedNoise = size }
            }
        } else if noise != nil {
            for held in noise?.finish() ?? [] { output(upscale(held)) }
            noise = nil
        }
        if let noise {
            stages.append("noise")
            for picture in noise.process(frame) { output(upscale(picture)) }
            if noise.isStuck {
                failedNoise = size
                self.noise = nil
            }
        } else {
            output(upscale(frame))
        }
        if upscaler != nil { stages.append("superres") }
        filters = stages
    }

    private func upscale(_ frame: VideoFrame) -> VideoFrame {
        let size = [frame.width, frame.height]
        guard !frame.isTenBit, failedUpscale != size,
              let scale = SuperResolution.scale(width: frame.width, height: frame.height, targetHeight: settings.targetHeight) else {
            upscaler = nil
            return frame
        }
        if upscaler == nil || upscaler!.width != frame.width || upscaler!.height != frame.height || upscaler!.scale != scale {
            upscaler = SuperResolution(width: frame.width, height: frame.height, scale: scale)
            if upscaler == nil { failedUpscale = size }
        }
        defer { if upscaler?.isStuck == true { failedUpscale = size; upscaler = nil } }
        return upscaler?.process(frame) ?? frame
    }
}

/// Watches whether processing keeps up and says how much to leave out.
struct LoadMeter {
    /// 0 everything runs, 1 no noise filter, 2 no motion search either, 3 no
    /// enhancement at all.
    private(set) var level = 0
    var waiting: TimeInterval = 0
    private var average = 0.0
    private var samples = 0

    mutating func reset() {
        average = 0
        samples = 0
        waiting = 0
    }

    mutating func note(work: TimeInterval, media: TimeInterval, followsMotion: Bool) {
        guard media > 0 else { return }
        average = average * 0.95 + (work / media) * 0.05
        samples += 1
        // Starting a session makes the first frames slow; they do not count.
        guard samples > 90 else {
            if samples == 90 { average = work / media }
            return
        }
        if average > 0.8, level < 3 {
            // Without fields there is no motion search to leave out.
            level += level == 1 && !followsMotion ? 2 : 1
            samples = 0
        }
    }
}
