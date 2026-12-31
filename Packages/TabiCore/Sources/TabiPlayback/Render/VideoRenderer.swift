import CoreGraphics
import CoreVideo
import Foundation
import Metal
import MetalFX
import QuartzCore
import simd

/// Something drawn over the picture, placed in fractions of it.
struct Overlay: @unchecked Sendable {
    var image: CGImage
    var rect: CGRect
}

/// Where the renderer gets its pictures. Called on the display thread.
protocol FrameSource: AnyObject, Sendable {
    /// The picture to show at `hostTime`, or nil to keep the current one.
    func nextFrame(hostTime: CFTimeInterval, halfRefresh: TimeInterval) -> VideoFrame?
    /// The captions for `hostTime`, with a number that changes when they do.
    func overlays(hostTime: CFTimeInterval, pictureSize: CGSize) -> (version: Int, items: [Overlay])
}

/// How long the display shows one picture. A callback the system left out makes
/// one step twice as long; taken at its word, the next picture would come early
/// and the one after it late.
struct RefreshLength {
    private var last: CFTimeInterval = 0
    private var steps: [CFTimeInterval] = []
    private(set) var length: CFTimeInterval = 1 / 60

    mutating func note(_ time: CFTimeInterval) {
        defer { last = time }
        let step = time - last
        // Slower than any display: the link was paused.
        guard last > 0, step > 1.0 / 400, step < 0.1 else { return }
        steps.append(step)
        if steps.count > 9 { steps.removeFirst() }
        length = steps.sorted()[steps.count / 2]
    }
}

/// Draws finished pictures into a Metal layer, paced by the display.
///
/// The layer always has the shape of the picture, so letterboxing is the
/// view's job and resizing a window never waits for a new drawable.
public final class VideoRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    public let layer = CAMetalLayer()

    private let gpu: GPU
    private let convert: any MTLComputePipelineState
    private let resizeRows: any MTLComputePipelineState
    private let present: any MTLRenderPipelineState
    private let overlay: any MTLRenderPipelineState
    private let lock = NSLock()
    private var thread: Thread?
    private var link: CAMetalDisplayLink?

    // Guarded by `lock`.
    private weak var source: (any FrameSource)?
    private var needsRedraw = true
    private var wantsClear = false
    private var enhance = true

    // Display thread only.
    private var frame: VideoFrame?
    private var picture: (any MTLTexture)?
    private var scaled: (any MTLTexture)?
    private var widened: (any MTLTexture)?
    private var scaler: (any MTLFXSpatialScaler)?
    private var scalerKey: [Int] = []
    private var layerColor: LayerColor?
    /// The source goes beyond white, for the shoulder. The GPU answers later,
    /// maybe after a change of channel, so answers name their source. Both
    /// guarded by the lock.
    private var goesBeyondWhite = false
    private var whiteSource = 0
    private var shoulder: Float = 0
    private var overlayTextures: [(texture: any MTLTexture, rect: CGRect)] = []
    private var overlayVersion = -1
    private var frameIndex: UInt32 = 0
    private var refresh = RefreshLength()
    private var _presented = 0

    private static let pixelFormat = MTLPixelFormat.bgr10a2Unorm

    override public convenience init() {
        self.init(gpu: GPU.shared)!
    }

    init?(gpu: GPU?) {
        guard let gpu, let convert = gpu.computePipeline("convert_color"),
              let resizeRows = gpu.computePipeline("resize_rows") else { return nil }
        func pipeline(_ fragment: String, blend: Bool) -> (any MTLRenderPipelineState)? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = gpu.library.makeFunction(name: "quad_vertex")
            d.fragmentFunction = gpu.library.makeFunction(name: fragment)
            let target = d.colorAttachments[0]!
            target.pixelFormat = Self.pixelFormat
            if blend {
                target.isBlendingEnabled = true
                target.sourceRGBBlendFactor = .one
                target.destinationRGBBlendFactor = .oneMinusSourceAlpha
                target.sourceAlphaBlendFactor = .one
                target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? gpu.device.makeRenderPipelineState(descriptor: d)
        }
        guard let present = pipeline("present_fragment", blend: false),
              let overlay = pipeline("overlay_fragment", blend: true) else { return nil }
        self.gpu = gpu
        self.convert = convert
        self.resizeRows = resizeRows
        self.present = present
        self.overlay = overlay
        super.init()
        layer.device = gpu.device
        layer.pixelFormat = Self.pixelFormat
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.allowsNextDrawableTimeout = true
        layer.isOpaque = true
        layer.contentsGravity = .resize
        layer.colorspace = Self.space(wideGamut: false)
    }

    deinit { stop() }

    /// Pictures drawn so far.
    public var presentedFrames: Int { lock.withLock { _presented } }

    func setSource(_ source: (any FrameSource)?) {
        lock.withLock {
            self.source = source
            wantsClear = true
            needsRedraw = true
        }
    }

    func setEnhance(_ on: Bool) {
        lock.withLock { enhance = on; needsRedraw = true }
    }

    /// Call after changing the size of the layer.
    public func setDrawableSize(_ size: CGSize) {
        guard size.width >= 1, size.height >= 1, layer.drawableSize != size else { return }
        layer.drawableSize = size
        lock.withLock { needsRedraw = true }
    }

    public func start() {
        guard thread == nil else { return }
        let thread = Thread { [weak self] in
            guard let link = self?.makeLink() else { return }
            link.add(to: .current, forMode: .default)
            while !Thread.current.isCancelled {
                autoreleasepool { _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.25)) }
            }
            link.invalidate()
        }
        thread.name = "tabitv.display"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    public func stop() {
        thread?.cancel()
        thread = nil
    }

    private func makeLink() -> CAMetalDisplayLink {
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.delegate = self
        // Two refreshes leave the GPU enough time at 165 Hz; the clock maps
        // to the presentation time, so this does not affect sync.
        link.preferredFrameLatency = 2
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 240, preferred: 120)
        self.link = link
        return link
    }

    // MARK: Display thread

    public func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        refresh.note(update.targetPresentationTimestamp)
        let texture = update.drawable.texture
        guard advance(to: update.targetPresentationTimestamp, halfRefresh: refresh.length / 2, size: CGSize(width: texture.width, height: texture.height)),
              let commands = gpu.queue.makeCommandBuffer() else { return }
        draw(frame, to: texture, enhance: lock.withLock { enhance }, commands: commands)
        commands.present(update.drawable)
        commands.commit()
        if frame != nil { lock.withLock { _presented += 1 } }
    }

    /// Takes what is due from the source; true when there is something to draw.
    private func advance(to hostTime: CFTimeInterval, halfRefresh: TimeInterval, size: CGSize) -> Bool {
        let (source, redraw, clear) = lock.withLock {
            defer { needsRedraw = false; wantsClear = false }
            return (self.source, needsRedraw, wantsClear)
        }
        if clear {
            frame = nil
            lock.withLock {
                goesBeyondWhite = false
                whiteSource += 1
            }
            shoulder = 0
            overlayTextures = []
            overlayVersion = -1
        }
        var dirty = redraw
        if let next = source?.nextFrame(hostTime: hostTime, halfRefresh: halfRefresh) {
            frame = next
            dirty = true
        }
        if let source, frame != nil {
            let current = source.overlays(hostTime: hostTime, pictureSize: size)
            if current.version != overlayVersion {
                overlayVersion = current.version
                overlayTextures = current.items.compactMap { item in makeTexture(item.image).map { ($0, item.rect) } }
                dirty = true
            }
        }
        return dirty
    }

    /// Draws what is due at `hostTime` for somebody other than the layer.
    /// `target` is asked for a texture only when there is a new picture.
    func drawNext(hostTime: CFTimeInterval, size: CGSize, to target: (VideoFrame) -> (any MTLTexture)?, done: @escaping @Sendable () -> Void) {
        guard advance(to: hostTime, halfRefresh: 1 / 120, size: size), let frame, let texture = target(frame),
              let commands = gpu.queue.makeCommandBuffer() else { return }
        draw(frame, to: texture, enhance: lock.withLock { enhance }, commands: commands)
        commands.addCompletedHandler { _ in done() }
        commands.commit()
    }

    /// Draws one picture. Also the entry point for offscreen tests.
    func draw(_ frame: VideoFrame?, to target: any MTLTexture, enhance: Bool, commands: any MTLCommandBuffer) {
        guard let frame, let planes = gpu.planes(of: frame.pixelBuffer), let picture = pictureTexture(frame),
              let beyondWhite = gpu.device.makeBuffer(length: 4, options: .storageModeShared) else {
            clear(target, commands)
            return
        }
        updateLayer(for: frame)
        frameIndex &+= 1
        watchWhite(beyondWhite, pixels: frame.width * frame.height, commands)

        if let encoder = commands.makeComputeCommandEncoder() {
            var params = Self.colorParams(frame.color, tenBit: frame.isTenBit, width: frame.width)
            params.frameIndex = frameIndex
            if frame.color.transfer == .sdr {
                params.shoulder = shoulder
                if enhance { params.deband = (frame.isTenBit ? 0.6 : 1.6) / 255 }
            }
            encoder.setComputePipelineState(convert)
            encoder.setTexture(planes.luma, index: 0)
            encoder.setTexture(planes.chroma, index: 1)
            encoder.setTexture(picture, index: 2)
            encoder.setBytes(&params, length: MemoryLayout<ColorParams>.stride, index: 0)
            encoder.setBuffer(beyondWhite, offset: 0, index: 1)
            encoder.dispatchThreads(MTLSize(width: picture.width, height: picture.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
            encoder.endEncoding()
        }

        var shown = picture
        let grows = target.width > picture.width && target.height > picture.height
        if enhance, grows, !frame.isEnlarged, frame.color.transfer == .sdr, let output = upscale(picture, width: target.width, height: target.height, commands) {
            shown = output
        }
        if shown.width != target.width, let output = resize(shown, width: target.width, commands) { shown = output }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        var full = SIMD4<Float>(-1, 1, 2, 2)
        var params = PresentParams(height: Float(target.height), ditherAmount: 1.0 / 1023, frameIndex: frameIndex)
        encoder.setRenderPipelineState(present)
        encoder.setVertexBytes(&full, length: 16, index: 0)
        encoder.setFragmentTexture(shown, index: 0)
        encoder.setFragmentBytes(&params, length: MemoryLayout<PresentParams>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        // Reference white, so captions do not glare in HDR.
        var white: Float = switch frame.color.transfer { case .sdr: 1; case .hlg: 0.75; case .pq: 0.58 }
        for item in overlayTextures {
            var rect = SIMD4<Float>(Float(item.rect.minX * 2 - 1), Float(1 - item.rect.minY * 2),
                                    Float(item.rect.width * 2), Float(item.rect.height * 2))
            encoder.setRenderPipelineState(overlay)
            encoder.setVertexBytes(&rect, length: 16, index: 0)
            encoder.setFragmentTexture(item.texture, index: 0)
            encoder.setFragmentBytes(&white, length: 4, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        commands.addCompletedHandler { _ in withExtendedLifetime(planes) {} }
    }

    private func clear(_ target: any MTLTexture, _ commands: any MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        commands.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
    }

    private func pictureTexture(_ frame: VideoFrame) -> (any MTLTexture)? { texture(&picture, width: frame.width, height: frame.height) }

    /// `kept`, unless the size changed.
    private func texture(_ kept: inout (any MTLTexture)?, width: Int, height: Int) -> (any MTLTexture)? {
        if let kept, kept.width == width, kept.height == height { return kept }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        d.storageMode = .private
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        kept = gpu.device.makeTexture(descriptor: d)
        return kept
    }

    private func resize(_ input: any MTLTexture, width: Int, _ commands: any MTLCommandBuffer) -> (any MTLTexture)? {
        guard let output = texture(&widened, width: width, height: input.height), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(resizeRows)
        encoder.setTextures([input, output], range: 0 ..< 2)
        encoder.dispatchThreads(MTLSize(width: width, height: input.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        encoder.endEncoding()
        return output
    }

    private func upscale(_ input: any MTLTexture, width: Int, height: Int, _ commands: any MTLCommandBuffer) -> (any MTLTexture)? {
        let key = [input.width, input.height, width, height]
        if scalerKey != key {
            scalerKey = key
            scaler = nil
            scaled = nil
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = input.width
            d.inputHeight = input.height
            d.outputWidth = width
            d.outputHeight = height
            d.colorTextureFormat = .rgba16Float
            d.outputTextureFormat = .rgba16Float
            d.colorProcessingMode = .perceptual
            if MTLFXSpatialScalerDescriptor.supportsDevice(gpu.device), let made = d.makeSpatialScaler(device: gpu.device) {
                let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
                t.storageMode = .private
                t.usage = [made.outputTextureUsage, .shaderRead]
                scaled = gpu.device.makeTexture(descriptor: t)
                scaler = made
            }
        }
        guard let scaler, let scaled else { return nil }
        scaler.colorTexture = input
        scaler.outputTexture = scaled
        scaler.inputContentWidth = input.width
        scaler.inputContentHeight = input.height
        scaler.encode(commandBuffer: commands)
        return scaled
    }

    private func makeTexture(_ image: CGImage) -> (any MTLTexture)? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        d.usage = .shaderRead
        guard let texture = gpu.device.makeTexture(descriptor: d), let data = context.data else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
        return texture
    }

    /// A channel that keeps to the rules is shown as it is. Once one goes
    /// beyond white, its brightest parts make room, slowly enough that nobody
    /// sees it happen, and stay so.
    private func watchWhite(_ counter: any MTLBuffer, pixels: Int, _ commands: any MTLCommandBuffer) {
        counter.contents().storeBytes(of: 0, as: UInt32.self)
        let (isBeyond, source) = lock.withLock { (goesBeyondWhite, whiteSource) }
        if isBeyond { shoulder = min(1, shoulder + 1 / 90) }
        nonisolated(unsafe) let counter = counter
        commands.addCompletedHandler { [weak self] _ in
            // The shader looks at one pixel in 64.
            guard let self, Int(counter.contents().load(as: UInt32.self)) * 64 > pixels / 1000 else { return }
            lock.withLock { if source == self.whiteSource { self.goesBeyondWhite = true } }
        }
    }

    private struct LayerColor: Equatable {
        var transfer: ColorInfo.Transfer
        var wideGamut: Bool
        var mastering: Data?, light: Data?
    }

    /// What the system itself uses for such video, so that the window, picture
    /// in picture and other players agree. The space named after BT.709 is
    /// darker than all of them.
    private static func space(wideGamut: Bool) -> CGColorSpace? {
        CVImageBufferCreateColorSpaceFromAttachments([
            kCVImageBufferColorPrimariesKey: wideGamut ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: wideGamut ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ] as CFDictionary)?.takeRetainedValue()
    }

    /// HDR signals go to the layer as they are, tagged with their standard;
    /// the system maps them to what the display can do.
    private func updateLayer(for frame: VideoFrame) {
        func data(_ key: CFString) -> Data? {
            frame.color.transfer == .pq ? CVBufferCopyAttachment(frame.pixelBuffer, key, nil) as? Data : nil
        }
        let color = LayerColor(transfer: frame.color.transfer, wideGamut: frame.color.wideGamut,
                               mastering: data(kCVImageBufferMasteringDisplayColorVolumeKey), light: data(kCVImageBufferContentLightLevelInfoKey))
        guard layerColor != color else { return }
        layerColor = color
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.wantsExtendedDynamicRangeContent = color.transfer != .sdr
        switch color.transfer {
        case .sdr:
            layer.edrMetadata = nil
            layer.colorspace = Self.space(wideGamut: color.wideGamut)
        case .hlg:
            layer.edrMetadata = .hlg
            layer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_HLG)
        case .pq:
            // Without word from the stream, what most of them are made for.
            layer.edrMetadata = color.mastering == nil && color.light == nil
                ? .hdr10(minLuminance: 0.005, maxLuminance: 1000, opticalOutputScale: 10_000)
                : .hdr10(displayInfo: color.mastering, contentInfo: color.light, opticalOutputScale: 10_000)
            layer.colorspace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)
        }
        CATransaction.commit()
    }

    // MARK: Shader parameters

    struct ColorParams {
        var toRGB: simd_float4x4
        var chromaOffset: SIMD2<Float>
        var deband: Float = 0
        var shoulder: Float = 0
        var frameIndex: UInt32 = 0
        var padding: UInt32 = 0
    }

    private struct PresentParams {
        var height: Float
        var ditherAmount: Float
        var frameIndex: UInt32
    }

    static func colorParams(_ color: ColorInfo, tenBit: Bool, width: Int) -> ColorParams {
        let (kr, kb): (Float, Float) = switch color.matrix {
        case .bt601: (0.299, 0.114)
        case .bt709: (0.2126, 0.0722)
        case .bt2020: (0.2627, 0.0593)
        }
        let kg = 1 - kr - kb
        // 10-bit samples sit in the high bits of 16.
        let peak: Float = tenBit ? 1023 * 64 / 65535 : 1
        let unit: Float = tenBit ? 4 * 64 / 65535 : 1 / 255
        let yOffset = color.fullRange ? 0 : 16 * unit
        let yScale = color.fullRange ? 1 / peak : 1 / (219 * unit)
        let cOffset = 128 * unit
        let cScale = color.fullRange ? 1 / peak : 1 / (224 * unit)
        let r = 2 * (1 - kr) * cScale, b = 2 * (1 - kb) * cScale
        let gb = 2 * kb * (1 - kb) / kg * cScale, gr = 2 * kr * (1 - kr) / kg * cScale
        let y = SIMD4<Float>(yScale, yScale, yScale, 0)
        let cb = SIMD4<Float>(0, -gb, b, 0)
        let cr = SIMD4<Float>(r, -gr, 0, 0)
        let offset = -(y * yOffset + cb * cOffset + cr * cOffset)
        // Chroma sits on the left luma sample of each pair.
        return ColorParams(toRGB: simd_float4x4(y, cb, cr, offset), chromaOffset: SIMD2(0.5 / Float(max(1, width)), 0))
    }
}
