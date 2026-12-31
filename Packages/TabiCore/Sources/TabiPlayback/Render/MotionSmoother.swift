import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

/// When pictures are due so that each refresh of the display, or every second
/// one of a fast display, has its own.
struct SmoothTiming: Sendable {
    struct Tick: Equatable, Sendable {
        var time: TimeInterval
        /// Between the two originals, 0 to 1.
        var phase: Float
    }

    private var due: TimeInterval?

    /// Beyond 120 a second nobody sees a difference, but a step that is no
    /// whole number of refreshes one does.
    static func step(refresh: TimeInterval) -> TimeInterval {
        guard refresh > 0.001, refresh < 0.1 else { return 1.0 / 60 }
        return refresh < 1.0 / 125 ? refresh * 2 : refresh
    }

    mutating func reset() { due = nil }

    /// The moments after `start` up to `end`, and whether the original at the
    /// end falls on one.
    mutating func ticks(from start: TimeInterval, to end: TimeInterval, step: TimeInterval) -> (between: [Tick], showsEnd: Bool) {
        let near = step * 0.06
        var next = due ?? start + step
        if next <= start || next > start + step * 1.1 { next = start + step }
        var ticks: [Tick] = []
        while next < end - near {
            ticks.append(Tick(time: next, phase: Float((next - start) / (end - start))))
            next += step
        }
        let shows = next <= end + near
        due = shows ? end + step : next
        return (ticks, shows)
    }
}

/// Makes the pictures a film camera did not take, with Apple's frame rate
/// conversion. Every source is brought to 1920x1080 first: the models are
/// made for it, and take twice as long for 1440x1080.
///
/// What comes out where nothing explains the movement, as when a caption
/// appears, is replaced by the nearer original.
///
/// Works in two halves for two threads: the vectors of the next pair are
/// looked for while the pictures of this one are made.
final class MotionSmoother: @unchecked Sendable {
    static let width = 1920, height = 1080

    fileprivate struct Picture {
        var frame: VideoFrame
        var rgb: VTFrameProcessorFrame
        var texture: any MTLTexture
    }

    private struct ColorParams {
        var red: Float, blue: Float, chroma: Float, unit: Float
    }

    private struct MendParams {
        var phase: Float
        var useFirst: UInt32
    }

    /// A picture on its way from the first half to the second.
    struct Job: @unchecked Sendable {
        fileprivate var first: Picture?
        fileprivate var second: Picture?
        fileprivate var ticks: [SmoothTiming.Tick] = []
        fileprivate var vectors: Vectors?
        fileprivate var showsEnd = true
        fileprivate var step: TimeInterval = 0
        /// The original, as it came.
        fileprivate var frame: VideoFrame
    }

    fileprivate struct Vectors {
        var ahead: CVPixelBuffer, back: CVPixelBuffer
        var flow: VTFrameProcessorOpticalFlow
    }

    private enum State { case idle, starting, ready, failed }

    private let gpu: GPU
    private let toRGB, toVideo, judge, spread, mend: any MTLComputePipelineState
    private let doubts: any MTLTexture
    private let widerDoubts: any MTLTexture
    private let mended: any MTLTexture
    /// Asks the system. Tests put something else in its place.
    var ask: (VTFrameProcessor, any VTFrameProcessorParameters, TimeInterval) -> Bool? = { $0.run($1, patience: $2) }
    private let flowProcessor = VTFrameProcessor()
    private let frameProcessor = VTFrameProcessor()
    private let flowConfiguration: VTOpticalFlowConfiguration
    private let configuration: VTFrameRateConversionConfiguration
    private let sourcePool = PixelBufferPool()
    private let madePool = PixelBufferPool()
    private let flowPool = PixelBufferPool()
    private let outputPool = PixelBufferPool()
    private let lock = NSLock()
    private var state = State.idle

    // Only for the first half.
    private var previous: Picture?
    private var hasVectors = false
    private var timing = SmoothTiming()
    private var count: Int64 = 0
    // Only for the second half.
    private var hasMade = false

    static func supports(_ frame: VideoFrame) -> Bool {
        VTFrameRateConversionConfiguration.isSupported && VTOpticalFlowConfiguration.isSupported
            && frame.color.transfer == .sdr && frame.width <= 1920 && frame.height <= 1088 && frame.height >= 360
    }

    init?(gpu: GPU? = .shared) {
        func texture(_ format: MTLPixelFormat, _ width: Int, _ height: Int) -> (any MTLTexture)? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            return gpu?.device.makeTexture(descriptor: d)
        }
        guard let gpu, let toRGB = gpu.computePipeline("video_to_rgb"), let toVideo = gpu.computePipeline("rgb_to_video"),
              let judge = gpu.computePipeline("judge_made"), let spread = gpu.computePipeline("spread_doubts"), let mend = gpu.computePipeline("mend_made"),
              let doubts = texture(.rg16Float, Self.width / 8, Self.height / 8),
              let widerDoubts = texture(.rg16Float, Self.width / 8, Self.height / 8), let mended = texture(.rgba16Float, Self.width, Self.height),
              let flow = VTOpticalFlowConfiguration(frameWidth: Self.width, frameHeight: Self.height, qualityPrioritization: .normal, revision: .revision1),
              let conversion = VTFrameRateConversionConfiguration(frameWidth: Self.width, frameHeight: Self.height, usePrecomputedFlow: true,
                                                                  qualityPrioritization: .normal, revision: .revision1)
        else { return nil }
        self.gpu = gpu
        self.toRGB = toRGB
        self.toVideo = toVideo
        self.judge = judge
        self.spread = spread
        self.mend = mend
        self.doubts = doubts
        self.widerDoubts = widerDoubts
        self.mended = mended
        flowConfiguration = flow
        configuration = conversion
    }

    deinit {
        if state == .ready {
            flowProcessor.endSession()
            frameProcessor.endSession()
        }
    }

    // MARK: Starting

    var isReady: Bool { lock.withLock { state == .ready } }
    var hasFailed: Bool { lock.withLock { state == .failed } }

    /// Gets ready in the background. The first time ever the system compiles
    /// the models, which takes ten seconds.
    func start() {
        guard lock.withLock({ () -> Bool in
            defer { if state == .idle { state = .starting } }
            return state == .idle
        }) else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            let isUp = (try? flowProcessor.startSession(configuration: flowConfiguration)) != nil
                && (try? frameProcessor.startSession(configuration: configuration)) != nil
            let works = isUp && isWarm()
            lock.withLock { state = works ? .ready : .failed }
        }
    }

    /// The first pictures take longest. Nobody waits for these.
    private func isWarm() -> Bool {
        guard let one = makeSource(), let two = makeSource() else { return false }
        guard let vectors = search(one.rgb, two.rgb, patience: 60) else { return false }
        return convert(one.rgb, two.rgb, vectors, phases: [0.5], patience: 60) != nil
    }

    // MARK: Pictures

    /// Only while neither half is at work.
    func reset() {
        // Before that the warm-up is using them, and there is nothing to forget.
        guard isReady else { return }
        previous = nil
        hasVectors = false
        hasMade = false
        timing.reset()
    }

    /// The first half: takes the next original.
    ///
    /// - Parameter change: what is new since the last one, nil if unknown.
    func prepare(_ frame: VideoFrame, change: MotionVerdict.Change?, step: TimeInterval) -> Job {
        var job = Job(step: step, frame: frame)
        let next = load(frame)
        defer { previous = next }
        job.second = next
        guard let next, let previous, MotionVerdict.fits(frame.pts - previous.frame.pts), let change, !change.isCut, !change.isStill else {
            hasVectors = false
            timing.reset()
            return job
        }
        let (ticks, showsEnd) = timing.ticks(from: previous.frame.pts, to: frame.pts, step: step)
        guard !ticks.isEmpty else {
            job.showsEnd = showsEnd
            return job
        }
        job.vectors = search(previous.rgb, next.rgb, patience: 1)
        hasVectors = job.vectors != nil
        guard hasVectors else {
            // Rather the original at its time than a gap.
            timing.reset()
            return job
        }
        job.first = previous
        job.ticks = ticks
        job.showsEnd = showsEnd
        return job
    }

    /// The second half: what is to be shown after the original before, up to
    /// this one.
    func finish(_ job: Job) -> [VideoFrame] {
        guard let first = job.first, let second = job.second, let vectors = job.vectors else {
            hasMade = false
            return job.showsEnd ? [job.second.map(shown) ?? job.frame] : []
        }
        let made = between(first, second, vectors, job.ticks, step: job.step)
        hasMade = !made.isEmpty
        return made + (job.showsEnd || made.isEmpty ? [shown(second)] : [])
    }

    /// The original in the size of the made ones. Changing sizes would make
    /// the renderer start over with every picture.
    private func shown(_ picture: Picture) -> VideoFrame {
        let frame = picture.frame
        guard frame.width != Self.width || frame.height != Self.height,
              let (made, target) = makeOutput(like: frame), let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder()
        else { return frame }
        store(picture.texture, target, frame, encoder)
        encoder.endEncoding()
        return run(commands, keeping: [target]) ? made : frame
    }

    private func load(_ frame: VideoFrame) -> Picture? {
        guard let planes = gpu.planes(of: frame.pixelBuffer), let (rgb, texture) = makeSource(),
              let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        var params = color(of: frame)
        encoder.setComputePipelineState(toRGB)
        encoder.setTextures([planes.luma, planes.chroma, texture], range: 0 ..< 3)
        encoder.setBytes(&params, length: MemoryLayout<ColorParams>.size, index: 0)
        dispatch(encoder, texture.width, texture.height)
        encoder.endEncoding()
        return run(commands, keeping: [planes]) ? Picture(frame: frame, rgb: rgb, texture: texture) : nil
    }

    private func between(_ a: Picture, _ b: Picture, _ vectors: Vectors, _ ticks: [SmoothTiming.Tick], step: TimeInterval) -> [VideoFrame] {
        guard let answer = convert(a.rgb, b.rgb, vectors, phases: ticks.map(\.phase), patience: 1),
              let ahead = texture(vectors.ahead, .rg16Float), let back = texture(vectors.back, .rg16Float),
              let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return [] }
        var out: [VideoFrame] = [], targets: [PlaneTextures] = []
        for (tick, buffer) in zip(ticks, answer) {
            guard let made = texture(buffer, .rgba16Float), let (empty, target) = makeOutput(like: a.frame) else { break }
            var params = MendParams(phase: tick.phase, useFirst: tick.phase <= 0.5 ? 1 : 0)
            encoder.setComputePipelineState(judge)
            encoder.setBytes(&params, length: MemoryLayout<MendParams>.size, index: 0)
            encoder.setTextures([a.texture, b.texture, made, ahead, back, doubts], range: 0 ..< 6)
            dispatch(encoder, doubts.width, doubts.height)
            encoder.setComputePipelineState(spread)
            for turn in 0 ..< 8 {
                encoder.setTextures(turn % 2 == 0 ? [doubts, widerDoubts] : [widerDoubts, doubts], range: 0 ..< 2)
                dispatch(encoder, doubts.width, doubts.height)
            }
            encoder.setComputePipelineState(mend)
            encoder.setTextures([a.texture, b.texture, made, doubts, mended], range: 0 ..< 5)
            dispatch(encoder, mended.width, mended.height)
            store(mended, target, a.frame, encoder)
            var frame = empty
            frame.pts = tick.time
            frame.duration = step
            out.append(frame)
            targets.append(target)
        }
        encoder.endEncoding()
        return run(commands, keeping: targets) && out.count == ticks.count ? out : []
    }

    private func search(_ a: VTFrameProcessorFrame, _ b: VTFrameProcessorFrame, patience: TimeInterval) -> Vectors? {
        func flow() -> CVPixelBuffer? {
            flowPool.make(width: Self.width / 4, height: Self.height / 4, format: kCVPixelFormatType_TwoComponent16Half,
                          extra: flowConfiguration.destinationPixelBufferAttributes)
        }
        guard let ahead = flow(), let back = flow(), let vectors = VTFrameProcessorOpticalFlow(forwardFlow: ahead, backwardFlow: back),
              let work = VTOpticalFlowParameters(sourceFrame: a, nextFrame: b, submissionMode: hasVectors ? .sequential : .random, destinationOpticalFlow: vectors),
              answers(flowProcessor, work, patience) else { return nil }
        return Vectors(ahead: ahead, back: back, flow: vectors)
    }

    private func convert(_ a: VTFrameProcessorFrame, _ b: VTFrameProcessorFrame, _ vectors: Vectors, phases: [Float], patience: TimeInterval) -> [CVPixelBuffer]? {
        var made: [CVPixelBuffer] = [], targets: [VTFrameProcessorFrame] = []
        for phase in phases {
            let time = CMTimeAdd(a.presentationTimeStamp, CMTimeMultiplyByFloat64(CMTimeSubtract(b.presentationTimeStamp, a.presentationTimeStamp), multiplier: Double(phase)))
            guard let buffer = madePool.make(width: Self.width, height: Self.height, format: kCVPixelFormatType_64RGBAHalf,
                                             extra: configuration.destinationPixelBufferAttributes),
                  let target = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: time) else { return nil }
            made.append(buffer)
            targets.append(target)
        }
        guard let work = VTFrameRateConversionParameters(sourceFrame: a, nextFrame: b, opticalFlow: vectors.flow, interpolationPhase: phases,
                                                         submissionMode: hasMade ? .sequential : .random, destinationFrames: targets),
              answers(frameProcessor, work, patience) else { return nil }
        return made
    }

    private func answers(_ processor: VTFrameProcessor, _ work: any VTFrameProcessorParameters, _ patience: TimeInterval) -> Bool {
        // One that is stuck stays so. Every picture on its way would wait again.
        guard !hasFailed else { return false }
        let answer = ask(processor, work, patience)
        if answer == nil { lock.withLock { state = .failed } }
        return answer == true
    }

    // MARK: Helpers

    private func makeSource() -> (rgb: VTFrameProcessorFrame, texture: any MTLTexture)? {
        // The times only need to rise.
        count += 1
        guard let buffer = sourcePool.make(width: Self.width, height: Self.height, format: kCVPixelFormatType_64RGBAHalf, extra: configuration.sourcePixelBufferAttributes),
              let texture = texture(buffer, .rgba16Float),
              let frame = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: CMTime(value: count * 1000, timescale: 24000)) else { return nil }
        return (frame, texture)
    }

    private func makeOutput(like frame: VideoFrame) -> (VideoFrame, PlaneTextures)? {
        guard let buffer = outputPool.make(width: Self.width, height: Self.height, format: PixelBufferPool.format(tenBit: frame.isTenBit, fullRange: frame.color.fullRange)),
              let target = gpu.planes(of: buffer, usage: .shaderWrite) else { return nil }
        frame.color.attach(to: buffer)
        var out = frame
        out.pixelBuffer = buffer
        return (out, target)
    }

    private func store(_ rgb: any MTLTexture, _ target: PlaneTextures, _ frame: VideoFrame, _ encoder: any MTLComputeCommandEncoder) {
        var params = color(of: frame)
        encoder.setComputePipelineState(toVideo)
        encoder.setTextures([rgb, target.luma, target.chroma], range: 0 ..< 3)
        encoder.setBytes(&params, length: MemoryLayout<ColorParams>.size, index: 0)
        dispatch(encoder, target.chroma.width, target.chroma.height)
    }

    /// The models take colours of 0 to 1. The codes of the video fit in as
    /// they are, with room for what goes beyond white.
    private func color(of frame: VideoFrame) -> ColorParams {
        let (red, blue): (Float, Float) = switch frame.color.matrix {
        case .bt601: (0.299, 0.114)
        case .bt709: (0.2126, 0.0722)
        case .bt2020: (0.2627, 0.0593)
        }
        return ColorParams(red: red, blue: blue, chroma: frame.color.fullRange ? 1 : 219.0 / 224, unit: frame.isTenBit ? 65535.0 / 64 / 1020 : 1)
    }

    private func texture(_ buffer: CVPixelBuffer, _ format: MTLPixelFormat) -> (any MTLTexture)? {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer), mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .shared
        return gpu.device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
    }

    private func dispatch(_ encoder: any MTLComputeCommandEncoder, _ width: Int, _ height: Int) {
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
    }

    private func run(_ commands: any MTLCommandBuffer, keeping planes: [PlaneTextures]) -> Bool {
        commands.commit()
        withExtendedLifetime(planes) { commands.waitUntilCompleted() }
        return commands.status == .completed
    }
}
