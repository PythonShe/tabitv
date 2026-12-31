import Foundation
import Metal

/// Decides what may have pictures made in between: film and drama, 24 to 30
/// whole pictures a second. Drawn animation holds each drawing for two or
/// three of them; there a figure would glide, stop and glide again.
struct MotionVerdict: Sendable {
    /// What changed from one picture to the next, over a small grey copy.
    struct Change: Sendable, Equatable {
        /// Mean difference of 255, as it is, and allowing for small movement.
        var difference: Double
        var replaced: Double
        /// Share of the brightnesses that is distributed anew.
        var histogram: Double

        /// One scene ends and another begins. Tuned on 9,120 pairs without a
        /// cut and 132 with one.
        var isCut: Bool { replaced > 10.5 || (replaced > 5.25 && histogram > 0.1) }
        var isStill: Bool { difference < 0.01 }
    }

    private static let rates = 22.0 ... 31.5
    private var fitting = 0
    private var others = 0
    private var history: [Double] = []
    private(set) var isDrawn = false
    private(set) var isFilm = false
    /// Film it could be, so that the models can load meanwhile.
    var isLikely: Bool { fitting >= 6 }

    static func fits(_ gap: TimeInterval) -> Bool { gap > 0 && rates.contains(1 / gap) }

    mutating func note(gap: TimeInterval, _ change: Change) {
        if Self.fits(gap) {
            fitting += 1
            others = 0
        } else {
            others += 1
            if others >= 6 { fitting = 0 }
        }
        // Beside a cut every picture looks held.
        if !change.isCut { history.append(change.difference) }
        if history.count > 26 { history.removeFirst() }
        // A picture held while its neighbours change. Noise alone never makes
        // one difference a fraction of the next.
        let repeats = history.indices.dropFirst().dropLast().count { i in
            let around = max(history[i - 1], history[i + 1])
            return around > 0.4 && history[i] < around * 0.25
        }
        if repeats >= 4 { isDrawn = true } else if repeats == 0, history.count > 25 { isDrawn = false }
        isFilm = fitting >= 26 && !isDrawn
    }
}

/// Measures the change between pictures on the GPU.
final class MotionWatch {
    private static let size = (width: 160, height: 90)
    private let gpu: GPU
    private let shrink: any MTLComputePipelineState
    private let compare: any MTLComputePipelineState
    private let counters: any MTLBuffer
    private var small: [any MTLTexture]
    private var last: TimeInterval?
    private(set) var verdict = MotionVerdict()

    init?(gpu: GPU? = .shared) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: Self.size.width, height: Self.size.height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let gpu, let shrink = gpu.computePipeline("shrink_luma"), let compare = gpu.computePipeline("compare_pictures"),
              let one = gpu.device.makeTexture(descriptor: d), let two = gpu.device.makeTexture(descriptor: d),
              let counters = gpu.device.makeBuffer(length: 66 * 4, options: .storageModeShared) else { return nil }
        self.gpu = gpu
        self.shrink = shrink
        self.compare = compare
        self.counters = counters
        small = [one, two]
    }

    func reset() {
        last = nil
        verdict = MotionVerdict()
    }

    /// The change since the picture before, nil for the first.
    func note(_ frame: VideoFrame) -> MotionVerdict.Change? {
        guard let planes = gpu.planes(of: frame.pixelBuffer), let commands = gpu.queue.makeCommandBuffer(),
              let encoder = commands.makeComputeCommandEncoder() else { return nil }
        memset(counters.contents(), 0, counters.length)
        let grid = MTLSize(width: Self.size.width, height: Self.size.height, depth: 1), group = MTLSize(width: 16, height: 10, depth: 1)
        small.swapAt(0, 1)
        encoder.setComputePipelineState(shrink)
        encoder.setTextures([planes.luma, small[1]], range: 0 ..< 2)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: group)
        if last != nil {
            encoder.setComputePipelineState(compare)
            encoder.setTextures([small[0], small[1]], range: 0 ..< 2)
            encoder.setBuffer(counters, offset: 0, index: 0)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: group)
        }
        encoder.endEncoding()
        commands.commit()
        withExtendedLifetime(planes) { commands.waitUntilCompleted() }
        defer { last = frame.pts }
        guard commands.status == .completed, let last else { return nil }
        let values = UnsafeBufferPointer(start: counters.contents().assumingMemoryBound(to: UInt32.self), count: 66)
        let pixels = Double(Self.size.width * Self.size.height)
        let moved = (0 ..< 32).reduce(0) { $0 + abs(Int(values[2 + $1]) - Int(values[34 + $1])) }
        let change = MotionVerdict.Change(difference: Double(values[0]) / pixels / 1023 * 255, replaced: Double(values[1]) / pixels / 1023 * 255,
                                          histogram: Double(moved) / pixels / 2)
        verdict.note(gap: frame.pts - last, change)
        return change
    }
}
