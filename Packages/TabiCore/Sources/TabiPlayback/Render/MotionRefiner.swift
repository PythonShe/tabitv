import CoreVideo
import Foundation
import Metal
import VideoToolbox

/// Fills the lines a field did not carry with those its neighbours did,
/// moved to where they belong. Plain interpolation has to guess them wherever
/// something moves.
///
/// Works on its own thread, a few pictures behind, so that it runs beside the
/// other stages and not in front of them.
final class MotionRefiner: @unchecked Sendable {
    /// Pictures under way at most. More would only hold memory.
    private static let depth = 4

    private struct Picture {
        var frame: VideoFrame
        var textures: PlaneTextures
        /// The lines that were sent.
        var keep: UInt32
    }

    private struct Params {
        var keep: UInt32
        var good: Float
        var bad: Float
    }

    let width: Int, height: Int
    private let gpu: GPU
    private let search: any MTLComputePipelineState
    private let follow: any MTLComputePipelineState
    private let backVectors: any MTLTexture
    private let aheadVectors: any MTLTexture
    private let session: VTMotionEstimationSession
    private let pool = PixelBufferPool()
    private let queue = DispatchQueue(label: "tabi.motion", qos: .userInteractive)
    private let room = DispatchSemaphore(value: MotionRefiner.depth)
    // Only touched on the queue.
    private var previous: Picture?
    private var current: Picture?
    // Guarded by the lock.
    private let lock = NSLock()
    private var done: [VideoFrame] = []

    /// Starting a session can take a while. Never on the main thread.
    init?(width: Int, height: Int, gpu: GPU? = .shared) {
        let fine = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: (width + 7) / 8, height: (height + 7) / 8, mipmapped: false)
        fine.usage = [.shaderRead, .shaderWrite]
        fine.storageMode = .private
        guard let gpu, let search = gpu.computePipeline("refine_vectors"), let follow = gpu.computePipeline("follow_motion"),
              let backVectors = gpu.device.makeTexture(descriptor: fine), let aheadVectors = gpu.device.makeTexture(descriptor: fine),
              let session = try? VTMotionEstimationSession(width: UInt32(width), height: UInt32(height),
                                                           motionVectorSize: .blockSize16x16, useMultiPassSearch: true)
        else { return nil }
        self.width = width
        self.height = height
        self.gpu = gpu
        self.search = search
        self.follow = follow
        self.backVectors = backVectors
        self.aheadVectors = aheadVectors
        self.session = session
    }

    /// Takes a picture whose `keep` lines were sent and returns those that
    /// are ready, in order.
    func process(_ frame: VideoFrame, keep: UInt32) -> [VideoFrame] {
        room.wait()
        queue.async { [self] in
            step(frame, keep: keep)
            room.signal()
        }
        return take()
    }

    /// Returns everything still under way. The run of fields ends here.
    func finish() -> [VideoFrame] {
        queue.sync {
            if let current { emit(current.frame) }
            previous = nil
            current = nil
        }
        return take()
    }

    private func take() -> [VideoFrame] {
        lock.withLock {
            defer { done.removeAll() }
            return done
        }
    }

    private func emit(_ frame: VideoFrame) { lock.withLock { done.append(frame) } }

    private func step(_ frame: VideoFrame, keep: UInt32) {
        guard let textures = gpu.planes(of: frame.pixelBuffer) else {
            if let current { emit(current.frame) }
            previous = nil
            current = nil
            return emit(frame)
        }
        let next = Picture(frame: frame, textures: textures, keep: keep)
        defer { current = next }
        guard let current else { return }
        // The refined picture serves the next one, so what was sent once
        // stays as long as it can be followed.
        let refined = previous.flatMap { refine(current, previous: $0, next: next) } ?? current
        previous = refined
        emit(refined.frame)
    }

    private func refine(_ current: Picture, previous: Picture, next: Picture) -> Picture? {
        let source = current.frame
        guard let (back, ahead) = vectors(of: source.pixelBuffer, previous.frame.pixelBuffer, next.frame.pixelBuffer),
              let backTexture = texture(of: back), let aheadTexture = texture(of: ahead),
              let buffer = pool.make(width: width, height: height, format: CVPixelBufferGetPixelFormatType(source.pixelBuffer)),
              let target = gpu.planes(of: buffer, usage: [.shaderRead, .shaderWrite]),
              let commands = gpu.queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        var params = Params(keep: current.keep, good: 8.0 / 255, bad: 28.0 / 255)
        encoder.setBytes(&params, length: MemoryLayout<Params>.size, index: 0)
        encoder.setComputePipelineState(search)
        for (other, coarse, fine) in [(previous, backTexture, backVectors), (next, aheadTexture, aheadVectors)] {
            encoder.setTextures([current.textures.luma, other.textures.luma, coarse, fine], range: 0 ..< 4)
            encoder.dispatchThreads(MTLSize(width: fine.width, height: fine.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        encoder.setComputePipelineState(follow)
        encoder.setTextures([previous.textures.luma, current.textures.luma, next.textures.luma, backVectors, aheadVectors, target.luma], range: 0 ..< 6)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        encoder.endEncoding()
        // The eye does not miss the lines of the colour.
        guard let copy = commands.makeBlitCommandEncoder() else { return nil }
        copy.copy(from: current.textures.chroma, to: target.chroma)
        copy.endEncoding()
        commands.commit()
        // The estimator and later stages read the result outside this queue.
        // Until then the session must not use the vectors' memory again.
        withExtendedLifetime((back, ahead)) { commands.waitUntilCompleted() }
        guard commands.status == .completed else { return nil }
        source.color.attach(to: buffer)
        var out = current
        out.frame.pixelBuffer = buffer
        out.textures = target
        return out
    }

    /// Where each block of a picture was in the one before and will be in the
    /// one after. Waits; the queue has nothing else to do.
    private func vectors(of picture: CVPixelBuffer, _ previous: CVPixelBuffer, _ next: CVPixelBuffer) -> (CVPixelBuffer, CVPixelBuffer)? {
        final class Outcome: @unchecked Sendable { var back: CVPixelBuffer?, ahead: CVPixelBuffer? }
        let outcome = Outcome(), ready = DispatchSemaphore(value: 0), session = session
        // Nothing writes to these pictures any more.
        nonisolated(unsafe) let (picture, previous, next) = (picture, previous, next)
        let now = CVReadOnlyPixelBuffer(unsafeBuffer: picture)
        let before = CVReadOnlyPixelBuffer(unsafeBuffer: previous), after = CVReadOnlyPixelBuffer(unsafeBuffer: next)
        Task.detached(priority: .userInitiated) {
            defer { ready.signal() }
            async let back = session.motion(of: now, comparedTo: before)
            async let ahead = session.motion(of: now, comparedTo: after)
            guard let found = try? await (back, ahead) else { return }
            found.0.motionVector.withUnsafeBuffer { outcome.back = $0 }
            found.1.motionVector.withUnsafeBuffer { outcome.ahead = $0 }
        }
        ready.wait()
        guard let back = outcome.back, let ahead = outcome.ahead else { return nil }
        return (back, ahead)
    }

    private func texture(of vectors: CVPixelBuffer) -> (any MTLTexture)? {
        guard let surface = CVPixelBufferGetIOSurface(vectors)?.takeUnretainedValue() else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: CVPixelBufferGetWidth(vectors),
                                                         height: CVPixelBufferGetHeight(vectors), mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        return gpu.device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
    }
}
