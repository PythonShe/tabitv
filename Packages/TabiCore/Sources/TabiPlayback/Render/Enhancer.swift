import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

private extension VTFrameProcessor {
    /// Runs one frame and waits. For the engine's own threads, which have
    /// nothing else to do meanwhile. Nil when no answer came: some input is
    /// never answered, and a channel must not freeze over it.
    func run(_ parameters: any VTFrameProcessorParameters) -> Bool? {
        final class Outcome: @unchecked Sendable { var ok = false }
        let done = DispatchSemaphore(value: 0)
        let outcome = Outcome()
        process(parameters: parameters) { _, error in
            outcome.ok = error == nil
            done.signal()
        }
        return done.wait(timeout: .now() + 2) == .success ? outcome.ok : nil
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
        item.frame.color.attach(to: buffer)
        var out = item.frame
        out.pixelBuffer = buffer
        return out
    }
}

/// Apple's low-latency super resolution, for channels at 720p and below.
final class SuperResolution {
    private let processor = VTFrameProcessor()
    private let configuration: VTLowLatencySuperResolutionScalerConfiguration
    private let transfer: VTPixelTransferSession
    private let inputPool = PixelBufferPool()
    private let outputPool = PixelBufferPool()
    private let finishedPool = PixelBufferPool()
    private let gpu: GPU
    private let keepRange: any MTLComputePipelineState
    private let keepColour: any MTLComputePipelineState
    private let inputFormat: OSType
    private var steady = SteadyTime()
    private(set) var isStuck = false
    let width: Int, height: Int, scale: Float

    /// The factor to use, or nil when the size is unsupported or the window
    /// would not show the extra detail.
    static func scale(width: Int, height: Int, targetHeight: Int) -> Float? {
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported, targetHeight * 10 > height * 12,
              let low = VTLowLatencySuperResolutionScalerConfiguration.minimumDimensions,
              let high = VTLowLatencySuperResolutionScalerConfiguration.maximumDimensions else { return nil }
        guard width >= low.width, height >= low.height, width <= high.width, height <= high.height else { return nil }
        return VTLowLatencySuperResolutionScalerConfiguration
            .supportedScaleFactors(frameWidth: width, frameHeight: height).max()
    }

    init?(width: Int, height: Int, scale: Float, gpu: GPU? = .shared) {
        guard let gpu, let keepRange = gpu.computePipeline("keep_range"), let keepColour = gpu.computePipeline("keep_colour") else { return nil }
        let configuration = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: width, frameHeight: height, scaleFactor: scale)
        var session: VTPixelTransferSession?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        guard let session, let format = configuration.supportedPixelFormats.first else { return nil }
        do { try processor.startSession(configuration: configuration) } catch { return nil }
        self.configuration = configuration
        transfer = session
        inputFormat = format
        self.gpu = gpu
        self.keepRange = keepRange
        self.keepColour = keepColour
        self.width = width
        self.height = height
        self.scale = scale
    }

    deinit { processor.endSession() }

    /// The scaler reads rows below the picture and refuses a buffer without.
    private func hasRoom(_ buffer: CVPixelBuffer) -> Bool {
        var right = 0, bottom = 0
        CVPixelBufferGetExtendedPixels(buffer, nil, &right, nil, &bottom)
        let wanted = configuration.sourcePixelBufferAttributes
        func rows(_ key: CFString) -> Int { (wanted[key as String] as? NSNumber)?.intValue ?? 0 }
        return right >= rows(kCVPixelBufferExtendedPixelsRightKey) && bottom >= rows(kCVPixelBufferExtendedPixelsBottomKey)
    }

    func process(_ frame: VideoFrame) -> VideoFrame {
        var source = frame.pixelBuffer
        if CVPixelBufferGetPixelFormatType(source) != inputFormat || !hasRoom(source) {
            guard let copy = inputPool.make(width: width, height: height, format: inputFormat, extra: configuration.sourcePixelBufferAttributes),
                  VTPixelTransferSessionTransferImage(transfer, from: source, to: copy) == noErr else { return frame }
            source = copy
        }
        guard !isStuck else { return frame }
        let time = steady.next()
        let outWidth = Int((Float(width) * scale).rounded()), outHeight = Int((Float(height) * scale).rounded())
        guard let buffer = outputPool.make(width: outWidth, height: outHeight, format: inputFormat, extra: configuration.destinationPixelBufferAttributes),
              let input = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time),
              let output = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: time) else { return frame }
        let answer = processor.run(VTLowLatencySuperResolutionScalerParameters(sourceFrame: input, destinationFrame: output))
        isStuck = answer == nil
        guard answer == true, let finished = finish(buffer, source: source) else { return frame }
        frame.color.attach(to: finished)
        var out = frame
        out.pixelBuffer = finished
        return out
    }

    private func finish(_ scaled: CVPixelBuffer, source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let buffer = finishedPool.make(width: CVPixelBufferGetWidth(scaled), height: CVPixelBufferGetHeight(scaled), format: inputFormat),
              let from = gpu.planes(of: scaled), let original = gpu.planes(of: source),
              let target = gpu.planes(of: buffer, usage: [.shaderRead, .shaderWrite]),
              let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        for (pipeline, textures) in [(keepRange, [from.luma, original.luma, target.luma]), (keepColour, [original.chroma, target.chroma])] {
            encoder.setComputePipelineState(pipeline)
            encoder.setTextures(textures, range: 0 ..< textures.count)
            encoder.dispatchThreads(MTLSize(width: textures.last!.width, height: textures.last!.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        }
        encoder.endEncoding()
        commands.commit()
        withExtendedLifetime((from, original, target)) { commands.waitUntilCompleted() }
        return commands.status == .completed ? buffer : nil
    }
}
