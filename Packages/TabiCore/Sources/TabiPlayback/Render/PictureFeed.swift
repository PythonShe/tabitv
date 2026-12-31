import AVFoundation
import Metal

/// Hands finished pictures, captions included, to a system layer. Picture in
/// Picture accepts nothing else, and this way it shows the same picture as
/// the window, whichever engine makes it.
public final class PictureFeed: @unchecked Sendable {
    @MainActor public let layer = AVSampleBufferDisplayLayer()

    private let renderer: VideoRenderer
    /// The layer follows it, and it follows the host clock.
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    /// Used by one picture at a time, off the main thread.
    private nonisolated(unsafe) let receiver: AVSampleBufferVideoRenderer.Receiver
    private let queue = DispatchQueue(label: "tabitv.feed", qos: .userInteractive)
    private let lock = NSLock()
    private var timer: (any DispatchSourceTimer)?
    private var _width = 1280
    private var _aspect = 16.0 / 9
    private var _fed = 0

    // Feed queue only.
    private let pool = PixelBufferPool()
    private var lastStamp: CFTimeInterval = 0
    private var lastTime: TimeInterval = 0

    /// Drawing and the system's own queue need a head start on the clock.
    private static let lead = 0.1

    @MainActor public init() {
        renderer = VideoRenderer()
        receiver = synchronizer.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
        layer.videoGravity = .resizeAspect
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        synchronizer.setRate(1, time: now, atHostTime: now)
    }

    deinit { timer?.cancel() }

    /// Pictures handed over so far.
    public var fedFrames: Int { lock.withLock { _fed } }

    /// The width of the window the pictures go to, in pixels.
    public func setWidth(_ width: Int) { lock.withLock { _width = max(480, min(1920, width)) } }
    func setAspect(_ aspect: Double) { lock.withLock { _aspect = aspect } }
    func setEnhance(_ on: Bool) { renderer.setEnhance(on) }

    func setSource(_ source: (any FrameSource)?) {
        renderer.setSource(source)
        lock.withLock {
            if source != nil, timer == nil {
                let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / 120), leeway: .milliseconds(1))
                timer.setEventHandler { [weak self] in autoreleasepool { self?.tick() } }
                timer.resume()
                self.timer = timer
            } else if source == nil {
                timer?.cancel()
                timer = nil
            }
        }
    }

    private func tick() {
        let hostTime = CACurrentMediaTime() + Self.lead
        let (width, aspect) = lock.withLock { (_width, _aspect) }
        // Even sizes, which every video path of the system takes.
        let size = CGSize(width: width & ~1, height: Int(Double(width) / aspect) & ~1)
        nonisolated(unsafe) var sample: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>?
        renderer.drawNext(hostTime: hostTime, size: size) { frame in
            guard let made = pool.make(width: Int(size.width), height: Int(size.height), format: kCVPixelFormatType_ARGB2101010LEPacked),
                  let surface = CVPixelBufferGetIOSurface(made)?.takeUnretainedValue() else { return nil }
            frame.color.attach(to: made)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: Int(size.width), height: Int(size.height), mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            let time = CMTime(seconds: stamp(frame.pts, hostTime), preferredTimescale: 1_000_000)
            nonisolated(unsafe) let picture = made
            sample = CMReadySampleBuffer(CMReadySampleBuffer(pixelBuffer: CVReadOnlyPixelBuffer(unsafeBuffer: picture), presentationTimeStamp: time))
            return GPU.shared?.device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
        } done: { [weak self] in
            guard let self, let sample else { return }
            switch receiver.enqueueImmediately(sample) {
            case .cancelledDueToFlushRequiredToResume, .cancelledDueToError:
                receiver.flush()
                _ = receiver.enqueueImmediately(sample)
            default: break
            }
            lock.withLock { self._fed += 1 }
        }
    }

    /// The timer only samples the clock; the distance between two pictures
    /// comes from the stream, so film and video keep their rhythm.
    private func stamp(_ time: TimeInterval, _ hostTime: CFTimeInterval) -> CFTimeInterval {
        let expected = lastStamp + time - lastTime
        lastTime = time
        lastStamp = abs(expected - hostTime) < 0.02 ? expected + (hostTime - expected) * 0.02 : hostTime
        return lastStamp
    }
}
