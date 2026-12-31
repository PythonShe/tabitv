import AVKit
import TabiPlayback

/// The small floating picture. The system owns the window; the pictures come
/// from the same player, so channels can change while it is open.
@MainActor
final class PictureInPicture: NSObject {
    private let session: Session
    private weak var video: VideoView?
    private var controller: AVPictureInPictureController?
    private var feed: PictureFeed?
    private var starting: Task<Void, Never>?
    private(set) var isActive = false
    /// Opening it takes a picture, even while the window is hidden.
    var needsPictures: Bool { controller != nil }

    var onChange: (() -> Void)?

    init(session: Session, video: VideoView) {
        self.session = session
        self.video = video
        super.init()
        session.observe(self) { [weak self] event in
            guard let self, controller != nil else { return }
            switch event {
            case .now where session.now == nil: stop()
            case .state, .now: controller?.invalidatePlaybackState()
            default: break
            }
        }
    }

    func toggle() { controller == nil ? start() : stop() }

    private func start() {
        guard session.now != nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let feed = PictureFeed()
        self.feed = feed
        video?.showFeed(feed.layer)
        session.player.feed = feed
        let made = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: feed.layer, playbackDelegate: self))
        made.delegate = self
        controller = made
        onChange?()
        // The system can agree before the layer has a picture, and then divides
        // by a picture size of zero.
        starting = Task { [weak self] in
            let end = ContinuousClock.now + .seconds(5)
            while !(made.isPictureInPicturePossible && feed.layer.isReadyForDisplay) {
                try? await Task.sleep(for: .milliseconds(20))
                if Task.isCancelled { return }
                if .now > end { self?.finish(); return }
            }
            made.startPictureInPicture()
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, !isActive else { return }
            finish()
        }
    }

    private func stop() { isActive ? controller?.stopPictureInPicture() : finish() }

    private func finish() {
        starting?.cancel()
        isActive = false
        // It may be opening at this moment, and must not report to the next.
        controller?.delegate = nil
        controller?.stopPictureInPicture()
        controller = nil
        feed = nil
        session.player.feed = nil
        video?.showFeed(nil)
        onChange?()
    }
}

extension PictureInPicture: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_: AVPictureInPictureController) {
        starting?.cancel()
        isActive = true
        onChange?()
    }

    func pictureInPictureController(_: AVPictureInPictureController, failedToStartPictureInPictureWithError _: any Error) { finish() }
    func pictureInPictureControllerDidStopPictureInPicture(_: AVPictureInPictureController) { finish() }

    func pictureInPictureController(_: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        session.show(.watch)
        NSApp.activate()
        video?.window?.makeKeyAndOrderFront(nil)
        done(true)
    }
}

extension PictureInPicture: @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_: AVPictureInPictureController, setPlaying playing: Bool) {
        session.setPaused(!playing)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_: AVPictureInPictureController) -> CMTimeRange {
        // An endless range is how the system knows a live channel.
        guard let duration = session.duration else { return CMTimeRange(start: .negativeInfinity, end: .positiveInfinity) }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        return CMTimeRange(start: now - CMTime(seconds: session.position, preferredTimescale: 600), duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    func pictureInPictureControllerIsPlaybackPaused(_: AVPictureInPictureController) -> Bool { session.isPaused }
    func pictureInPictureController(_: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) { feed?.setWidth(Int(size.width)) }

    func pictureInPictureController(_: AVPictureInPictureController, skipByInterval interval: CMTime) async { session.skip(interval.seconds) }
}
