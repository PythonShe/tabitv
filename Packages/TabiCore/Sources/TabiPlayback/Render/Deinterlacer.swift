import CoreVideo
import Foundation
import Metal

/// Turns interlaced frames into whole pictures: film back to its original
/// 24, real 60-field motion to 60 pictures a second.
///
/// Output runs one frame behind input, because motion needs the next field.
final class Deinterlacer {
    private struct Input {
        var frame: VideoFrame
        var textures: PlaneTextures
    }

    private struct FieldParams {
        var firstParity: UInt32
        var keepParity: UInt32
        var mode: UInt32
        var repair: UInt32
    }

    private let gpu: GPU
    private let analyze: any MTLComputePipelineState
    private let rebuild: any MTLComputePipelineState
    private let results: any MTLBuffer
    private let pool = PixelBufferPool()
    private var previous: Input?
    private var current: Input?
    private(set) var cadence = CadenceDetector()
    private var refiner: MotionRefiner?
    private var failedRefiner: [Int]?
    /// Also follow motion, for the detail plain interpolation cannot know.
    var followsMotion = false
    var isFollowing: Bool { refiner != nil }

    init?(gpu: GPU? = .shared) {
        guard let gpu, let analyze = gpu.computePipeline("analyze_fields"), let rebuild = gpu.computePipeline("deinterlace"),
              let results = gpu.device.makeBuffer(length: 64, options: .storageModeShared) else { return nil }
        self.gpu = gpu
        self.analyze = analyze
        self.rebuild = rebuild
        self.results = results
    }

    func reset() {
        previous = nil
        current = nil
        cadence.reset()
        _ = refiner?.finish()
    }

    /// Takes the next decoded frame and returns the pictures that are now
    /// complete.
    func process(_ frame: VideoFrame) -> [VideoFrame] {
        // A new size, or a progressive stretch, ends the run of fields.
        if let last = current?.frame, !frame.isInterlaced || last.width != frame.width || last.height != frame.height
            || CVPixelBufferGetPixelFormatType(last.pixelBuffer) != CVPixelBufferGetPixelFormatType(frame.pixelBuffer) {
            let rest = finish()
            return rest + process(frame)
        }
        guard frame.isInterlaced else { return [frame] }
        guard let textures = gpu.planes(of: frame.pixelBuffer) else { return [frame] }
        let next = Input(frame: frame, textures: textures)
        defer {
            previous = current
            current = next
        }
        guard let current else { return [] }
        return follow(rebuild(previous: previous ?? current, current: current, next: next))
    }

    /// Returns what is still waiting for a next frame.
    func finish() -> [VideoFrame] {
        defer { reset() }
        guard let current else { return [] }
        return follow(rebuild(previous: previous ?? current, current: current, next: current)) + (refiner?.finish() ?? [])
    }

    /// Only pictures made from one field each have lines to look for.
    private func follow(_ pictures: [VideoFrame]) -> [VideoFrame] {
        guard followsMotion, let first = pictures.first else {
            let rest = refiner?.finish() ?? []
            if !followsMotion { refiner = nil }
            return rest + pictures
        }
        guard pictures.count == 2 else { return (refiner?.finish() ?? []) + pictures }
        var out: [VideoFrame] = []
        let size = [first.width, first.height]
        if failedRefiner != size, refiner.map({ [$0.width, $0.height] }) != size {
            out = refiner?.finish() ?? []
            refiner = MotionRefiner(width: first.width, height: first.height, gpu: gpu)
            failedRefiner = refiner == nil ? size : nil
        }
        guard let refiner else { return out + pictures }
        let keep: UInt32 = first.isTopFieldFirst ? 0 : 1
        return out + refiner.process(pictures[0], keep: keep) + refiner.process(pictures[1], keep: 1 - keep)
    }

    private func rebuild(previous: Input, current: Input, next: Input) -> [VideoFrame] {
        let frame = current.frame
        let first: UInt32 = frame.isTopFieldFirst ? 0 : 1
        guard let metrics = measure(previous: previous, current: current, first: first) else { return [frame] }
        let field = frame.duration / 2
        switch cadence.decide(metrics) {
        case .drop:
            return []
        case .weave(let match, let shift):
            var out = make(previous, current, next, first: first, keep: first, mode: match == .current ? 1 : 2,
                           repair: (match == .current ? metrics.current : metrics.previous) >= CadenceDetector.blockLimit)
            out?.pts += shift * field
            if cadence.isFilm { out?.duration = field * 2.5 }
            return out.map { [$0] } ?? []
        case .interpolate:
            var one = make(previous, current, next, first: first, keep: first, mode: 0)
            var two = make(previous, current, next, first: first, keep: 1 - first, mode: 0)
            one?.duration = field
            two?.duration = field
            two?.pts += field
            return [one, two].compactMap { $0 }
        }
    }

    private func measure(previous: Input, current: Input, first: UInt32) -> CadenceDetector.Metrics? {
        guard let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        results.contents().initializeMemory(as: UInt32.self, repeating: 0, count: 16)
        var params = FieldParams(firstParity: first, keepParity: first, mode: 0, repair: 0)
        encoder.setComputePipelineState(analyze)
        encoder.setTexture(current.textures.luma, index: 0)
        encoder.setTexture(previous.textures.luma, index: 1)
        encoder.setBuffer(results, offset: 0, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<FieldParams>.size, index: 1)
        encoder.setThreadgroupMemoryLength(16, index: 0)
        let luma = current.textures.luma
        encoder.dispatchThreadgroups(MTLSize(width: luma.width / 16, height: luma.height / 16, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }
        let values = results.contents().assumingMemoryBound(to: UInt32.self)
        return .init(current: values[0], previous: values[1], totalCurrent: values[2], totalPrevious: values[3])
    }

    private func make(_ previous: Input, _ current: Input, _ next: Input, first: UInt32, keep: UInt32, mode: UInt32,
                      repair: Bool = false) -> VideoFrame? {
        let source = current.frame
        let format = PixelBufferPool.format(tenBit: source.isTenBit, fullRange: source.color.fullRange)
        guard let buffer = pool.make(width: source.width, height: source.height, format: format),
              let target = gpu.planes(of: buffer, usage: [.shaderRead, .shaderWrite]),
              let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(rebuild)
        for isLuma in [true, false] {
            func plane(_ t: PlaneTextures) -> any MTLTexture { isLuma ? t.luma : t.chroma }
            var params = FieldParams(firstParity: first, keepParity: keep, mode: mode, repair: repair ? 1 : 0)
            encoder.setTexture(plane(previous.textures), index: 0)
            encoder.setTexture(plane(current.textures), index: 1)
            encoder.setTexture(plane(next.textures), index: 2)
            encoder.setTexture(plane(target), index: 3)
            encoder.setBytes(&params, length: MemoryLayout<FieldParams>.size, index: 1)
            let out = plane(target)
            encoder.dispatchThreads(MTLSize(width: out.width, height: out.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        }
        encoder.endEncoding()
        let inputs = [previous.textures, current.textures, next.textures, target]
        commands.addCompletedHandler { _ in withExtendedLifetime(inputs) {} }
        commands.commit()
        // Later stages read the result outside this queue.
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }
        source.color.attach(to: buffer)
        var out = source
        out.pixelBuffer = buffer
        out.isInterlaced = false
        return out
    }
}
