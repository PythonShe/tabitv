import CoreVideo
import Foundation

/// Everything between the decoder and the screen queue: deinterlacing, noise
/// reduction, super resolution. Confined to one engine thread, but the output
/// may be called from another one. Pictures arrive there in order, and one
/// that has to wait there holds up the rest.
final class FrameProcessor {
    typealias Output = @Sendable (VideoFrame) -> Void

    struct Settings: Sendable, Equatable {
        var enhance = true
        /// Height of the video area in pixels, to skip work nobody can see.
        var targetHeight = 1080
    }

    var settings = Settings()

    private let deinterlacer = Deinterlacer()
    private var noise: NoiseFilter?
    private let upscaler = UpscaleStage()
    private var failedNoise: [Int]?
    private var load = LoadMeter()
    private var waited: TimeInterval = 0
    /// The part of it that was for the screen.
    private var held: TimeInterval = 0
    private var lastTime: TimeInterval?

    /// What the stages are doing, for the debug overlay and tests.
    var activeStages: [String] { (deinterlacer?.isFollowing == true ? ["motion"] : []) + filters }
    private var filters: [String] = []
    var isFilm: Bool { deinterlacer?.cadence.isFilm ?? false }

    /// Pictures under way may still come out before this returns.
    func reset() {
        deinterlacer?.reset()
        noise?.reset()
        upscaler.drain()
        load.reset()
        lastTime = nil
    }

    func process(_ frame: VideoFrame, output: @escaping Output) {
        let start = ProcessInfo.processInfo.systemUptime
        waited = 0
        held = 0
        deinterlacer?.followsMotion = settings.enhance && frame.color.transfer == .sdr && !load.dropped.contains(.motion)
        for picture in deinterlacer?.process(frame) ?? [frame] where isLater(picture) { enhance(picture, output: output) }
        let work = ProcessInfo.processInfo.systemUptime - start - waited
        // Both threads have the length of the frame, each for itself.
        let theirs = upscaler.takeTimes()
        load.note(work: max(work, theirs.busy), media: frame.duration, isAhead: held + theirs.held > 0.001, running: running(height: frame.height))
    }

    /// Everything has come out when this returns.
    func finish(output: @escaping Output) {
        for picture in deinterlacer?.finish() ?? [] where isLater(picture) { enhance(picture, output: output) }
        for picture in noise?.finish() ?? [] { upscale(picture, output: output) }
        upscaler.drain()
    }

    /// Changing between film and video timing can overlap by a field. A larger
    /// step back is a new timeline.
    private func isLater(_ picture: VideoFrame) -> Bool {
        if let lastTime, picture.pts <= lastTime + 1e-6, picture.pts > lastTime - 0.1 { return false }
        lastTime = picture.pts
        return true
    }

    /// What can be left out, the least missed first. A full HD picture loses
    /// little without super resolution, a small one most of all.
    private func running(height: Int) -> [LoadMeter.Step] {
        var steps: [LoadMeter.Step] = noise == nil ? [] : [.noise]
        if deinterlacer?.isFollowing == true { steps.append(.motion) }
        if upscaler.isRunning { steps.insert(.superResolution, at: height > 720 ? 0 : steps.count) }
        return steps
    }

    private func enhance(_ frame: VideoFrame, output: @escaping Output) {
        guard settings.enhance, frame.color.transfer == .sdr, !load.dropped.contains(.all) else {
            for held in noise?.finish() ?? [] { deliver(held, output) }
            noise = nil
            filters = []
            deliver(frame, output)
            upscaler.stop()
            return
        }
        var stages: [String] = []
        let size = [frame.width, frame.height, frame.isTenBit ? 1 : 0]
        if !load.dropped.contains(.noise), NoiseFilter.supports(width: frame.width, height: frame.height), failedNoise != size {
            if noise == nil || noise!.width != frame.width || noise!.height != frame.height || noise!.isTenBit != frame.isTenBit {
                for held in noise?.finish() ?? [] { upscale(held, output: output) }
                noise = NoiseFilter(width: frame.width, height: frame.height, isTenBit: frame.isTenBit)
                if noise == nil { failedNoise = size }
            }
        } else if noise != nil {
            for held in noise?.finish() ?? [] { upscale(held, output: output) }
            noise = nil
        }
        if let noise {
            stages.append("noise")
            for picture in noise.process(frame) { upscale(picture, output: output) }
            if noise.isStuck {
                failedNoise = size
                self.noise = nil
            }
        } else {
            upscale(frame, output: output)
        }
        if upscaler.isRunning { stages.append("superres") }
        filters = stages
    }

    private func upscale(_ frame: VideoFrame, output: @escaping Output) {
        guard !frame.isTenBit, !load.dropped.contains(.superResolution),
              let plan = SuperResolution.Plan(width: frame.width, height: frame.height, targetHeight: settings.targetHeight),
              upscaler.prepare(plan) else {
            deliver(frame, output)
            upscaler.stop()
            return
        }
        let start = ProcessInfo.processInfo.systemUptime
        upscaler.process(frame, output: output)
        waited += ProcessInfo.processInfo.systemUptime - start
    }

    /// Past the scaler, once that is empty.
    private func deliver(_ frame: VideoFrame, _ output: Output) {
        let start = ProcessInfo.processInfo.systemUptime
        upscaler.drain()
        let empty = ProcessInfo.processInfo.systemUptime
        output(frame)
        // Waiting for room is not load.
        let end = ProcessInfo.processInfo.systemUptime
        waited += end - start
        held += end - empty
    }
}

/// Runs super resolution on a thread of its own, beside the noise filter:
/// one after the other they take longer than a frame of full HD lasts.
private final class UpscaleStage: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tabi.upscale", qos: .userInteractive)
    /// Pictures under way at most.
    private let room = DispatchSemaphore(value: 2)
    // Only touched by the owner.
    private var scaler: SuperResolution?
    private var failed: SuperResolution.Plan?
    // Guarded by the lock.
    private let lock = NSLock()
    private var busy: TimeInterval = 0
    private var held: TimeInterval = 0
    private var stuck = false

    var isRunning: Bool { scaler != nil }

    /// False when such pictures cannot be enlarged.
    func prepare(_ plan: SuperResolution.Plan) -> Bool {
        if lock.withLock({ stuck }) {
            drain()
            failed = scaler?.plan
            scaler = nil
            lock.withLock { stuck = false }
        }
        guard failed != plan else { return false }
        if scaler?.plan != plan {
            drain()
            scaler = SuperResolution(plan)
            if scaler == nil { failed = plan }
        }
        return scaler != nil
    }

    func process(_ frame: VideoFrame, output: @escaping FrameProcessor.Output) {
        guard let scaler else { return output(frame) }
        room.wait()
        queue.async { [self] in
            autoreleasepool {
                let start = ProcessInfo.processInfo.systemUptime
                let made = scaler.process(frame)
                let end = ProcessInfo.processInfo.systemUptime
                output(made)
                lock.withLock {
                    busy += end - start
                    held += ProcessInfo.processInfo.systemUptime - end
                    stuck = stuck || scaler.isStuck
                }
            }
            room.signal()
        }
    }

    func drain() { queue.sync {} }

    func stop() {
        guard scaler != nil else { return }
        drain()
        scaler = nil
    }

    /// Time spent working, and time the output took, since the last call.
    func takeTimes() -> (busy: TimeInterval, held: TimeInterval) {
        lock.withLock {
            defer { (busy, held) = (0, 0) }
            return (busy, held)
        }
    }
}

/// Watches whether processing keeps up and says what to leave out.
struct LoadMeter {
    enum Step { case superResolution, noise, motion, all }

    private(set) var dropped: Set<Step> = []
    private var average = 0.0
    private var samples = 0
    private var behind = 0

    mutating func reset() {
        behind = 0
        average = 0
        samples = 0
    }

    /// - Parameters:
    ///   - isAhead: the pictures had to wait for the screen, so all is well,
    ///     however busy the stages look while they fill its queue.
    ///   - running: what could go, the least missed first.
    mutating func note(work: TimeInterval, media: TimeInterval, isAhead: Bool, running: [Step]) {
        guard media > 0 else { return }
        behind = isAhead ? 0 : behind + 1
        average = average * 0.95 + (work / media) * 0.05
        samples += 1
        // Starting a session makes the first frames slow; they do not count.
        guard samples > 90 else {
            if samples == 90 { average = work / media }
            return
        }
        if average > 0.8, behind > 30, !dropped.contains(.all) {
            dropped.insert(running.first { !dropped.contains($0) } ?? .all)
            samples = 0
        }
    }
}
