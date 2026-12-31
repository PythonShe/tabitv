import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

extension VTFrameProcessor {
    /// Runs one frame and waits. For the engine's own threads, which have
    /// nothing else to do meanwhile. Nil when no answer came: some input is
    /// never answered, and a channel must not freeze over it.
    func run(_ parameters: any VTFrameProcessorParameters, patience: TimeInterval = 2) -> Bool? {
        final class Outcome: @unchecked Sendable { var ok = false }
        let done = DispatchSemaphore(value: 0)
        let outcome = Outcome()
        process(parameters: parameters) { _, error in
            outcome.ok = error == nil
            done.signal()
        }
        return done.wait(timeout: .now() + patience) == .success ? outcome.ok : nil
    }
}

/// Times for VideoToolbox. It waits forever for a picture that is not later
/// than the one before, which film cadence and bad streams can both produce.
private struct SteadyTime {
    private var count: Int64 = 0
    mutating func next() -> CMTime {
        count += 1
        return CMTime(value: count, timescale: 60)
    }
}

/// Apple's temporal noise filter. Broadcast MPEG-2 and low bitrate streams
/// carry mosquito noise around captions and edges; the filter compares
/// neighbouring pictures and removes what does not belong.
///
/// It looks two pictures ahead, so output runs two behind input.
final class NoiseFilter {
    /// Closest to the original over MPEG-2 at 2.5 and 5 Mbit/s of two real
    /// broadcasts, between 0.1 and 1. At 1 it eats detail.
    static let strength: Float = 0.6

    private struct Item {
        var frame: VideoFrame
        var compressed: VTFrameProcessorFrame
    }

    private let processor = VTFrameProcessor()
    private let transfer: VTPixelTransferSession
    private let configuration: VTTemporalNoiseFilterConfiguration
    private let inputPool = PixelBufferPool()
    private let outputPool = PixelBufferPool()
    private let format: OSType
    private let nextCount: Int
    private let previousCount: Int
    private var window: [Item] = []
    private var index = 0
    private var isFresh = true
    private var time = SteadyTime()
    /// No longer answers. Of no use for anything any more.
    private(set) var isStuck = false
    let width: Int, height: Int, isTenBit: Bool

    static func supports(width: Int, height: Int) -> Bool {
        guard VTTemporalNoiseFilterConfiguration.isSupported,
              let low = VTTemporalNoiseFilterConfiguration.minimumDimensions else { return false }
        // 4K takes most of a frame's time and arrives clean enough.
        return width >= low.width && height >= low.height && width <= 1920 && height <= 1088
    }

    /// Starting a session can take a while. Never on the main thread.
    init?(width: Int, height: Int, isTenBit: Bool) {
        format = isTenBit ? kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange
            : kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange
        guard Self.supports(width: width, height: height),
              let configuration = VTTemporalNoiseFilterConfiguration(frameWidth: width, frameHeight: height, sourcePixelFormat: format)
        else { return nil }
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        guard let session else { return nil }
        do { try processor.startSession(configuration: configuration) } catch { return nil }
        transfer = session
        self.configuration = configuration
        nextCount = configuration.nextFrameCount ?? 0
        previousCount = configuration.previousFrameCount ?? 0
        self.width = width
        self.height = height
        self.isTenBit = isTenBit
    }

    deinit { processor.endSession() }

    func process(_ frame: VideoFrame) -> [VideoFrame] {
        guard let buffer = inputPool.make(width: width, height: height, format: format, extra: configuration.sourcePixelBufferAttributes),
              VTPixelTransferSessionTransferImage(transfer, from: frame.pixelBuffer, to: buffer) == noErr,
              let item = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: time.next())
        else { return finish() + [frame] }
        window.append(Item(frame: frame, compressed: item))
        guard window.count - index > nextCount else { return [] }
        return [step()]
    }

    func finish() -> [VideoFrame] {
        var out: [VideoFrame] = []
        while index < window.count { out.append(step()) }
        reset()
        return out
    }

    func reset() {
        window.removeAll()
        index = 0
        isFresh = true
    }

    private func step() -> VideoFrame {
        let item = window[index]
        defer {
            index += 1
            let surplus = index - previousCount
            if surplus > 0 {
                window.removeFirst(surplus)
                index -= surplus
            }
        }
        let next = window[(index + 1)...].prefix(nextCount).map(\.compressed)
        let previous = window[..<index].suffix(previousCount).reversed().map(\.compressed)
        guard let buffer = outputPool.make(width: width, height: height, format: format, extra: configuration.destinationPixelBufferAttributes),
              let target = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: item.compressed.presentationTimeStamp),
              let parameters = VTTemporalNoiseFilterParameters(
                  sourceFrame: item.compressed, nextFrames: Array(next), previousFrames: Array(previous),
                  destinationFrame: target, filterStrength: Self.strength, hasDiscontinuity: isFresh)
        else { return item.frame }
        isFresh = false
        guard !isStuck else { return item.frame }
        let answer = processor.run(parameters)
        isStuck = answer == nil
        guard answer == true else { return item.frame }
        var out = item.frame
        // The copy into the filter's own format changed the range.
        out.color.fullRange = false
        out.color.attach(to: buffer)
        out.pixelBuffer = buffer
        return out
    }
}

/// Apple's low-latency super resolution. It doubles pictures of up to 960
/// pixels a side, so larger ones go through it in overlapping tiles.
///
/// For one thread at a time.
final class SuperResolution: @unchecked Sendable {
    /// How a picture is cut.
    struct Plan: Equatable {
        var width: Int, height: Int, scale: Int
        var columns = 1, rows = 1
        var tileWidth: Int, tileHeight: Int
        var stepX = 0, stepY = 0
        var tiles: Int { columns * rows }

        private typealias Scaler = VTLowLatencySuperResolutionScalerConfiguration
        private static let overlap = 32

        /// Nil when the size is unsupported or the window would not show the
        /// extra detail.
        init?(width: Int, height: Int, targetHeight: Int) {
            guard Scaler.isSupported, targetHeight * 10 > height * 12 else { return nil }
            self.width = width
            self.height = height
            (tileWidth, tileHeight) = (width, height)
            scale = 0
            func best(_ width: Int, _ height: Int) -> Int? {
                guard let low = Scaler.minimumDimensions, let high = Scaler.maximumDimensions,
                      width >= low.width, height >= low.height, width <= high.width, height <= high.height else { return nil }
                return Scaler.supportedScaleFactors(frameWidth: width, frameHeight: height).filter { $0 == $0.rounded() && $0 >= 2 }.max().map { Int($0) }
            }
            if let whole = best(width, height) {
                scale = whole
                return
            }
            // More tiles, or smaller ones, take longer than a frame lasts.
            func cut(_ length: Int) -> (count: Int, size: Int, step: Int) {
                let count = length <= 960 ? 1 : (length - Self.overlap + 927) / 928
                let size = ((length + Self.overlap * (count - 1) + count - 1) / count + 3) / 4 * 4
                // Whole blocks of the coder and of its colour.
                return (count, size, count == 1 ? 0 : (length - size) / (count - 1) / 2 * 2)
            }
            let across = cut(width), down = cut(height)
            guard across.count * down.count <= 6, let found = best(across.size, down.size) else { return nil }
            scale = found
            (columns, tileWidth, stepX) = across
            (rows, tileHeight, stepY) = down
        }
    }

    private struct Tiles {
        var count: SIMD2<Int32>, step: SIMD2<Int32>, size: SIMD2<Int32>
        var overlap: SIMD2<Float>
    }

    private let processors: [VTFrameProcessor]
    private let configuration: VTLowLatencySuperResolutionScalerConfiguration
    private let inputPool = PixelBufferPool()
    private let outputPool = PixelBufferPool()
    private let finishedPool = PixelBufferPool()
    private let gpu: GPU
    private let cut: any MTLComputePipelineState
    private let join: any MTLComputePipelineState
    private let keepColour: any MTLComputePipelineState
    private let format: OSType
    private var steady = SteadyTime()
    private let lock = NSLock()
    private var stuck = false
    /// No longer answers. Safe to ask from any thread.
    var isStuck: Bool { lock.withLock { stuck } }
    let plan: Plan

    /// Starting a session can take a while. Never on the main thread.
    init?(_ plan: Plan, gpu: GPU? = .shared) {
        guard let gpu, let cut = gpu.computePipeline("cut_tile"), let join = gpu.computePipeline("join_tiles"),
              let keepColour = gpu.computePipeline("keep_colour") else { return nil }
        func make() -> VTLowLatencySuperResolutionScalerConfiguration {
            .init(frameWidth: plan.tileWidth, frameHeight: plan.tileHeight, scaleFactor: Float(plan.scale))
        }
        configuration = make()
        guard let format = configuration.supportedPixelFormats.first(where: { $0 == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }) else { return nil }
        // Two sessions do half as much again as one; more add nothing.
        processors = (0 ..< min(2, plan.tiles)).compactMap { _ in
            let processor = VTFrameProcessor()
            return (try? processor.startSession(configuration: make())).map { processor }
        }
        guard processors.count == min(2, plan.tiles) else {
            processors.forEach { $0.endSession() }
            return nil
        }
        self.format = format
        self.gpu = gpu
        self.cut = cut
        self.join = join
        self.keepColour = keepColour
        self.plan = plan
    }

    deinit { processors.forEach { $0.endSession() } }

    func process(_ frame: VideoFrame) -> VideoFrame {
        guard !isStuck, !frame.isTenBit, let source = gpu.planes(of: frame.pixelBuffer), let inputs = cut(source), let made = enlarge(inputs),
              let finished = join(made, source) else { return frame }
        frame.color.attach(to: finished)
        var out = frame
        out.pixelBuffer = finished
        out.isEnlarged = true
        return out
    }

    /// Always a copy: the scaler reads rows below the picture, which a
    /// decoder's buffers do not have.
    private func cut(_ source: PlaneTextures) -> [CVPixelBuffer]? {
        let buffers = (0 ..< plan.tiles).compactMap { _ in
            inputPool.make(width: plan.tileWidth, height: plan.tileHeight, format: format, extra: configuration.sourcePixelBufferAttributes)
        }
        let targets = buffers.compactMap { gpu.planes(of: $0, usage: .shaderWrite) }
        guard targets.count == plan.tiles, let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(cut)
        for (i, target) in targets.enumerated() {
            for (from, to, unit) in [(source.luma, target.luma, 1), (source.chroma, target.chroma, 2)] {
                var origin = SIMD2<Int32>(Int32(i % plan.columns * plan.stepX / unit), Int32(i / plan.columns * plan.stepY / unit))
                encoder.setTextures([from, to], range: 0 ..< 2)
                encoder.setBytes(&origin, length: MemoryLayout<SIMD2<Int32>>.size, index: 0)
                encoder.dispatchThreads(MTLSize(width: to.width, height: to.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            }
        }
        encoder.endEncoding()
        guard finish(commands, keeping: targets + [source]) else { return nil }
        buffers.forEach { CVPixelBufferFillExtendedPixels($0) }
        return buffers
    }

    private func enlarge(_ inputs: [CVPixelBuffer]) -> [CVPixelBuffer]? {
        final class Outcome: @unchecked Sendable {
            let lock = NSLock()
            var failed = false
        }
        let outcome = Outcome(), group = DispatchGroup()
        var outputs: [CVPixelBuffer] = []
        for (i, input) in inputs.enumerated() {
            let time = steady.next()
            guard let buffer = outputPool.make(width: plan.tileWidth * plan.scale, height: plan.tileHeight * plan.scale, format: format,
                                               extra: configuration.destinationPixelBufferAttributes),
                  let from = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: time),
                  let to = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: time) else { return nil }
            outputs.append(buffer)
            group.enter()
            processors[i % processors.count].process(parameters: VTLowLatencySuperResolutionScalerParameters(sourceFrame: from, destinationFrame: to)) { _, error in
                if error != nil { outcome.lock.withLock { outcome.failed = true } }
                group.leave()
            }
        }
        guard group.wait(timeout: .now() + 2) == .success else {
            lock.withLock { stuck = true }
            return nil
        }
        return outcome.lock.withLock { outcome.failed } ? nil : outputs
    }

    private func join(_ made: [CVPixelBuffer], _ source: PlaneTextures) -> CVPixelBuffer? {
        let tiles = made.compactMap { gpu.planes(of: $0) }
        guard tiles.count == plan.tiles,
              let buffer = finishedPool.make(width: plan.width * plan.scale, height: plan.height * plan.scale, format: format),
              let target = gpu.planes(of: buffer, usage: [.shaderRead, .shaderWrite]),
              let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        let step = SIMD2(Int32(plan.stepX * plan.scale), Int32(plan.stepY * plan.scale)), size = SIMD2(Int32(plan.tileWidth * plan.scale), Int32(plan.tileHeight * plan.scale))
        var params = Tiles(count: SIMD2(Int32(plan.columns), Int32(plan.rows)), step: step, size: size, overlap: SIMD2<Float>(size &- step))
        encoder.setComputePipelineState(join)
        // Every slot needs something in it.
        encoder.setTextures((0 ..< 6).map { tiles[min($0, tiles.count - 1)].luma } + [source.luma, target.luma], range: 0 ..< 8)
        encoder.setBytes(&params, length: MemoryLayout<Tiles>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: target.luma.width, height: target.luma.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        encoder.setComputePipelineState(keepColour)
        encoder.setTextures([source.chroma, target.chroma], range: 0 ..< 2)
        encoder.dispatchThreads(MTLSize(width: target.chroma.width, height: target.chroma.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        encoder.endEncoding()
        return finish(commands, keeping: tiles + [source, target]) ? buffer : nil
    }

    private func finish(_ commands: any MTLCommandBuffer, keeping planes: [PlaneTextures]) -> Bool {
        commands.commit()
        withExtendedLifetime(planes) { commands.waitUntilCompleted() }
        return commands.status == .completed
    }
}
