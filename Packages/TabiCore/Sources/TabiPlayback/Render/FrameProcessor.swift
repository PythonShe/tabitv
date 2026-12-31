import CoreVideo
import Foundation

/// Everything between the decoder and the screen queue: deinterlacing, noise
/// reduction, then super resolution or pictures in between. Confined to one
/// engine thread, but the output may be called from another one. Pictures
/// arrive there in order, and one that has to wait there holds up the rest.
final class FrameProcessor {
    typealias Output = @Sendable (VideoFrame) -> Void

    struct Settings: Sendable, Equatable {
        var enhance = true
        /// Make pictures in between for film and drama.
        var smooth = false
        /// Height of the video area in pixels, to skip work nobody can see.
        var targetHeight = 1080
    }

    var settings = Settings() {
        didSet { if settings.smooth, !oldValue.smooth { load.restoreSmoothMotion() } }
    }
    /// How long the display shows one picture.
    var refresh: TimeInterval = 1.0 / 60
    /// Pictures the screen queue should hold: a third of a second.
    var wantedQueue: Int { isSmoothing ? max(10, Int(0.335 / SmoothTiming.step(refresh: refresh))) : 10 }

    private let deinterlacer = Deinterlacer()
    private var noise: NoiseFilter?
    private var failedNoise: [Int]?
    private var scaler: SuperResolution?
    private var failedPlan: SuperResolution.Plan?
    private var watch: MotionWatch?
    private var smoother: MotionSmoother?
    private var isSmoothing = false
    private var isCool = true
    private var sinceHeatCheck = 0
    /// Super resolution or smooth motion: beside the noise filter, because one
    /// after the other they take longer than a frame of full HD lasts. Only
    /// one of them runs, or each made picture would need the other as well.
    private let last = StageThread("tabi.finish")
    /// The first half of smooth motion, which hands over to the last stage.
    private let search = StageThread("tabi.vectors")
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
        drain()
        smoother?.reset()
        watch?.reset()
        isSmoothing = false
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
        // Every thread has the length of the frame, each for itself.
        let theirs = last.takeTimes()
        load.note(work: max(work, theirs.busy, search.takeTimes().busy), media: frame.duration, isAhead: held + theirs.held > 0.001, running: running(height: frame.height))
    }

    /// Everything has come out when this returns.
    func finish(output: @escaping Output) {
        for picture in deinterlacer?.finish() ?? [] where isLater(picture) { enhance(picture, output: output) }
        for picture in noise?.finish() ?? [] { complete(picture, output: output) }
        drain()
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
        if isSmoothing { steps.insert(.smoothMotion, at: 0) }
        if scaler != nil { steps.insert(.superResolution, at: height > 720 ? 0 : steps.count) }
        return steps
    }

    private func isEnhanced(_ frame: VideoFrame) -> Bool {
        settings.enhance && frame.color.transfer == .sdr && !load.dropped.contains(.all)
    }

    private func enhance(_ frame: VideoFrame, output: @escaping Output) {
        let size = [frame.width, frame.height, frame.isTenBit ? 1 : 0]
        if isEnhanced(frame), !load.dropped.contains(.noise), NoiseFilter.supports(width: frame.width, height: frame.height), failedNoise != size {
            if noise == nil || noise!.width != frame.width || noise!.height != frame.height || noise!.isTenBit != frame.isTenBit {
                for held in noise?.finish() ?? [] { complete(held, output: output) }
                noise = NoiseFilter(width: frame.width, height: frame.height, isTenBit: frame.isTenBit)
                if noise == nil { failedNoise = size }
            }
        } else if noise != nil {
            for held in noise?.finish() ?? [] { complete(held, output: output) }
            noise = nil
        }
        if let noise {
            for picture in noise.process(frame) { complete(picture, output: output) }
            if noise.isStuck {
                failedNoise = size
                self.noise = nil
            }
        } else {
            complete(frame, output: output)
        }
        filters = (noise == nil ? [] : ["noise"]) + (scaler == nil ? [] : ["superres"]) + (isSmoothing ? ["smooth"] : [])
    }

    /// The last step, whichever it is.
    private func complete(_ frame: VideoFrame, output: @escaping Output) {
        let start = ProcessInfo.processInfo.systemUptime
        if let (smoother, change) = smoothing(frame) {
            isSmoothing = true
            scaler = nil
            search.run { [step = SmoothTiming.step(refresh: refresh)] in
                smoother.prepare(frame, change: change, step: step)
            } pass: { [last] job in
                last.run { smoother.finish(job) } pass: { $0.forEach(output) }
            }
        } else if let scaler = scaling(frame) {
            endSmoothing()
            last.run { scaler.process(frame) } pass: { output($0) }
        } else {
            endSmoothing()
            return deliver(frame, output)
        }
        waited += ProcessInfo.processInfo.systemUptime - start
    }

    private func endSmoothing() {
        guard isSmoothing else { return }
        isSmoothing = false
        drain()
        smoother?.reset()
    }

    private func drain() {
        search.drain()
        last.drain()
    }

    private func scaling(_ frame: VideoFrame) -> SuperResolution? {
        if let scaler, scaler.isStuck {
            failedPlan = scaler.plan
            self.scaler = nil
        }
        guard isEnhanced(frame), !frame.isTenBit, !load.dropped.contains(.superResolution),
              let plan = SuperResolution.Plan(width: frame.width, height: frame.height, targetHeight: settings.targetHeight), failedPlan != plan else {
            scaler = nil
            return nil
        }
        if scaler?.plan != plan {
            scaler = SuperResolution(plan)
            if scaler == nil { failedPlan = plan }
        }
        return scaler
    }

    /// What makes the pictures in between, once it is ready and the video is
    /// known to be worth it.
    private func smoothing(_ frame: VideoFrame) -> (MotionSmoother, MotionVerdict.Change?)? {
        guard settings.smooth, !load.dropped.contains(.smoothMotion), isCoolEnough(), MotionSmoother.supports(frame), smoother?.hasFailed != true,
              // A slower display has no room for more pictures.
              SmoothTiming.step(refresh: refresh) < 0.025 else {
            watch = nil
            // The models take 300 MB. What is under way keeps them until then.
            if !settings.smooth { smoother = nil }
            return nil
        }
        if watch == nil { watch = MotionWatch() }
        let change = watch?.note(frame)
        if smoother == nil, watch?.verdict.isLikely == true {
            smoother = MotionSmoother()
            smoother?.start()
        }
        guard let smoother, smoother.isReady, watch?.verdict.isFilm == true else { return nil }
        return (smoother, change)
    }

    private func isCoolEnough() -> Bool {
        if sinceHeatCheck == 0 {
            let info = ProcessInfo.processInfo
            // Back only when it has cooled down for good, or it would come and go.
            let limit = isCool ? ProcessInfo.ThermalState.serious : .fair
            isCool = !info.isLowPowerModeEnabled && info.thermalState.rawValue < limit.rawValue
        }
        sinceHeatCheck = (sinceHeatCheck + 1) % 120
        return isCool
    }

    /// Past the last stage, once that is empty.
    private func deliver(_ frame: VideoFrame, _ output: Output) {
        let start = ProcessInfo.processInfo.systemUptime
        drain()
        let empty = ProcessInfo.processInfo.systemUptime
        output(frame)
        // Waiting for room is not load.
        let end = ProcessInfo.processInfo.systemUptime
        waited += end - start
        held += end - empty
    }
}

/// Watches whether processing keeps up and says what to leave out.
struct LoadMeter {
    enum Step { case smoothMotion, superResolution, noise, motion, all }

    private(set) var dropped: Set<Step> = []
    private var average = 0.0
    private var samples = 0
    private var behind = 0
    /// Smooth motion was asked for by name, so one busy moment does not end it
    /// for a whole film. Each new try waits twice as long.
    private var pause: TimeInterval = 300
    private var rested: TimeInterval = 0

    mutating func restoreSmoothMotion() {
        dropped.remove(.smoothMotion)
        pause = 300
        rested = 0
    }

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
        if dropped == [.smoothMotion] {
            rested += media
            if rested >= pause {
                dropped = []
                rested = 0
                pause *= 2
            }
        }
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
