import AVFoundation
import CoreMedia
import Foundation

/// HLS through AVPlayer, with its pictures taken out and handed to our
/// renderer. AVPlayer picks bitrates and handles low-latency HLS better than
/// anything we could write.
final class SystemEngine: NSObject, PlaybackEngine, AVPlayerItemLegibleOutputPushDelegate, @unchecked Sendable {
    private let asset: AVURLAsset
    private let item: AVPlayerItem
    private let player: AVPlayer
    private let video: AVPlayerItemVideoOutput
    /// WebVTT comes as it is. Turned into attributed strings, AVFoundation
    /// keeps a picture of every caption for as long as the item lives, 20 MB
    /// a minute with some channels.
    private let legible = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [NSNumber(value: kCMSubtitleFormatType_WebVTT)])
    private let frames = FrameQueue()
    private let captions = CaptionStore()
    private let startAt: TimeInterval
    private let wantsLive: Bool
    private let expectsPicture: Bool
    private let queue = DispatchQueue(label: "tabitv.system-engine", qos: .userInteractive)
    private let lock = NSLock()
    private var timer: (any DispatchSourceTimer)?
    private var observers: [NSKeyValueObservation] = []
    private var tokens: [any NSObjectProtocol] = []

    // Guarded by `lock`.
    private var onEvent: (@Sendable (EngineEvent) -> Void)?
    private var state = PlaybackState.idle
    private var selection = TrackSelection()
    private var options: [Int: (AVMediaSelectionGroup, AVMediaSelectionOption)] = [:]
    private var settings = FrameProcessor.Settings()
    private var isPaused = false
    private var isVisible = true
    private var isStopped = false
    private var hasPicture = false
    private var pictureSize = CGSize.zero
    private var aspect = 0.0
    private var prefersSubtitles: Bool
    private var stalls = 0
    private var bitrate = 0.0
    private var waitingSince: TimeInterval?
    private var playingBlindSince: TimeInterval?
    private var pictureMissingSince: TimeInterval?
    private var hasEndedEarly = false
    private var width = 0, height = 0
    private var stages: [String] = []

    // Work thread only.
    private var lastItemTime = CMTime.invalid
    private var lastFrame: VideoFrame?

    /// How long to wait for AVPlayer to recover before giving up on it.
    private static let patience: TimeInterval = 60
    private static let startPatience: TimeInterval = 15
    /// A picture that has a size but does not arrive never will.
    private static let picturePatience: TimeInterval = 1.5

    init(request: StreamRequest, isLive: Bool, startAt: TimeInterval = 0, prefersSubtitles: Bool = false,
         expectsPicture: Bool = false) {
        self.prefersSubtitles = prefersSubtitles
        self.expectsPicture = expectsPicture
        var headers = request.headers
        if headers["User-Agent"] == nil { headers["User-Agent"] = StreamRequest.defaultUserAgent }
        asset = AVURLAsset(url: request.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item)
        // Ten bits keep HDR and cost nothing noticeable for SDR; the system
        // picks whichever of these fits the stream.
        let formats = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]
        var attributes = CVPixelBufferAttributes(pixelFormatTypes: formats.map(CVPixelFormatType.init(rawValue:)), compatibility: .metalTexture)
        attributes.backing = .ioSurface
        video = AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)
        self.startAt = startAt
        wantsLive = isLive
        super.init()
        item.add(video)
        legible.suppressesPlayerRendering = true
        item.add(legible)
        legible.setDelegate(self, queue: queue)
        player.automaticallyWaitsToMinimizeStalling = true
        player.appliesMediaSelectionCriteriaAutomatically = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.allowsExternalPlayback = true
    }

    // MARK: Control

    func start(_ onEvent: @escaping @Sendable (EngineEvent) -> Void) {
        lock.withLock { self.onEvent = onEvent }
        setState(.opening)
        observers = [
            item.observe(\.status) { [weak self] item, _ in self?.statusChanged(item) },
            player.observe(\.timeControlStatus) { [weak self] _, _ in
                guard let self else { return }
                queue.async { self.updateState() }
            },
            item.observe(\.presentationSize) { [weak self] item, _ in self?.sizeChanged(item.presentationSize) },
        ]
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: nil) { [weak self] _ in
                guard let self else { return }
                // Failed requests can look like the end to AVPlayer.
                guard let duration, duration - position > 10 else { return setState(.ended) }
                Task {
                    guard await self.hasFailedRequests else { return self.setState(.ended) }
                    guard !self.lock.withLock({ defer { self.hasEndedEarly = true }; return self.hasEndedEarly }) else { return }
                    self.send(.endedEarly)
                }
            },
            center.addObserver(forName: AVPlayerItem.newAccessLogEntryNotification, object: item, queue: nil) { [weak self] _ in
                guard let self else { return }
                Task {
                    guard let rate = await self.item.accessLog?.events.last?.indicatedBitrate else { return }
                    self.lock.withLock { self.bitrate = rate }
                }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: nil) { [weak self] note in
                let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error
                self?.fail(error)
            },
        ]
        if startAt > 0 { player.seek(to: CMTime(seconds: startAt, preferredTimescale: 600)) }
        player.play()
        let thread = Thread { [weak self] in self?.pictureLoop() }
        thread.name = "tabitv.system-video"
        thread.qualityOfService = .userInteractive
        thread.start()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.updateState() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        lock.withLock { isStopped = true; onEvent = nil }
        timer?.cancel()
        observers.forEach { $0.invalidate() }
        observers = []
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens = []
        frames.close()
        player.pause()
        player.replaceCurrentItem(with: nil)
        asset.cancelLoading()
    }

    func setPaused(_ paused: Bool) {
        lock.withLock { isPaused = paused; pictureMissingSince = nil }
        if paused { player.pause() } else { player.play() }
        queue.async { self.updateState() }
    }

    func seek(to time: TimeInterval) {
        lock.withLock { pictureMissingSince = nil; hasEndedEarly = false }
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero,
                    toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
        captions.clear()
        // At its end AVPlayer stands still until it is told to go on.
        let (hasEnded, paused) = lock.withLock { (state == .ended, isPaused) }
        if hasEnded {
            setState(.buffering(reconnecting: false))
            if !paused { player.play() }
        }
    }

    func selectAudio(_ id: Int?) {
        guard let id, let (group, option) = lock.withLock({ options[id] }) else { return }
        item.select(option, in: group)
        lock.withLock { selection.audio = id }
        announceTracks()
        // Captions the system writes from the sound belong to one language.
        Task { await loadTracks() }
    }

    func selectSubtitle(_ id: Int?) {
        lock.withLock { prefersSubtitles = id != nil }
        captions.clear()
        if let id, let (group, option) = lock.withLock({ options[id] }) {
            item.select(option, in: group)
        } else if let group = lock.withLock({ options.values.first { $0.1.mediaType != .audio }?.0 }) {
            item.select(nil, in: group)
        }
        lock.withLock { selection.subtitle = id }
        announceTracks()
    }

    func setDualMono(_: MediaTrack.DualMono) {}

    func setVolume(_ volume: Float, muted: Bool) {
        player.volume = volume
        player.isMuted = muted
    }

    func setSettings(_ settings: FrameProcessor.Settings) { lock.withLock { self.settings = settings } }
    func repeatPicture() { frames.repeatShown() }
    func setVisible(_ visible: Bool) { lock.withLock { isVisible = visible; pictureMissingSince = nil } }
    func networkCameBack() {
        guard lock.withLock({ !isPaused && !isStopped }) else { return }
        player.play()
    }

    // MARK: Reading state

    var position: TimeInterval {
        let time = player.currentTime().seconds
        return time.isFinite ? time : startAt
    }

    var duration: TimeInterval? {
        let time = item.duration
        return time.isNumeric ? time.seconds : nil
    }

    var canSeek: Bool { duration != nil }
    var isLive: Bool { item.duration.isIndefinite || (wantsLive && !item.duration.isNumeric) }

    var liveDelay: TimeInterval {
        guard isLive, let end = item.seekableTimeRanges.last?.timeRangeValue.end.seconds, end.isFinite else { return 0 }
        // AVPlayer deliberately stays some segments behind the newest one.
        let offset = item.recommendedTimeOffsetFromLive.seconds
        return max(0, end - position - (offset.isFinite ? offset : 0))
    }

    var hasShownPicture: Bool { lock.withLock { hasPicture } }

    private var buffered: TimeInterval {
        let now = position
        return item.loadedTimeRanges.map(\.timeRangeValue).filter { $0.start.seconds <= now + 0.5 && $0.end.seconds > now }
            .map { $0.end.seconds - now }.max() ?? 0
    }

    var stats: PlaybackStats {
        lock.withLock {
            var s = PlaybackStats()
            s.engine = "AVPlayer"
            s.width = width
            s.height = height
            s.isHardware = true
            s.stages = stages
            s.buffered = buffered
            s.stalls = stalls
            s.framesShown = frames.totalFrames
            s.framesLate = frames.lateFrames
            s.bitrate = bitrate
            s.rate = Double(player.rate)
            return s
        }
    }

    // MARK: Pictures

    private func itemTime(_ hostTime: CFTimeInterval) -> TimeInterval? {
        guard let timebase = item.timebase else { return nil }
        let host = CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000)
        let time = CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: timebase).seconds
        return time.isFinite ? time : nil
    }

    func nextFrame(hostTime: CFTimeInterval, halfRefresh: TimeInterval) -> VideoFrame? {
        guard let time = itemTime(hostTime) else { return nil }
        // Pictures are collected half a second early, never more.
        frames.dropUnreachable(after: time + 0.6)
        return frames.next(at: time, halfRefresh: halfRefresh) ?? frames.takeFirst()
    }

    func overlays(hostTime: CFTimeInterval, pictureSize: CGSize) -> (version: Int, items: [Overlay]) {
        lock.withLock { self.pictureSize = pictureSize }
        return itemTime(hostTime).map(captions.current(at:)) ?? (0, [])
    }

    /// Collects pictures before they are due, which gives the stages time to
    /// work. The queue is what limits how many.
    private func pictureLoop() {
        let processor = FrameProcessor()
        var lastTime = -TimeInterval.infinity
        while !lock.withLock({ isStopped }) { autoreleasepool {
            let (visible, settings) = lock.withLock { (isVisible, self.settings) }
            let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            guard visible, let time = itemTime(now) else {
                return Thread.sleep(forTimeInterval: 0.02)
            }
            frames.dropLate(before: time - 0.3)
            if time < lastTime - 0.5 {
                frames.flush()
                processor.reset()
                // What was still under way.
                frames.flush()
                lastItemTime = .invalid
            }
            lastTime = time
            processor.settings = settings
            processor.refresh = frames.refresh
            var took = false
            // AVPlayer has them half a second early. The steps are shorter than
            // any picture, so none is skipped.
            for lead in stride(from: 0.0, through: 0.5, by: 0.016) {
                let wanted = CMTime(seconds: time + lead, preferredTimescale: 90_000)
                guard video.hasNewPixelBuffer(forItemTime: wanted) else { continue }
                let (picture, shown) = video.pixelBufferAndDisplayTime(forItemTime: wanted)
                guard let picture, shown.isNumeric else { continue }
                if lastItemTime.isNumeric, shown <= lastItemTime, shown.seconds > lastItemTime.seconds - 0.5 { continue }
                picture.withUnsafeBuffer { take($0, at: shown, processor) }
                took = true
                break
            }
            if !took { Thread.sleep(forTimeInterval: 0.003) }
        } }
    }

    private func take(_ buffer: CVPixelBuffer, at time: CMTime, _ processor: FrameProcessor) {
        let step = lastItemTime.isNumeric ? time.seconds - lastItemTime.seconds : 1 / 30
        lastItemTime = time
        let fields = CVBufferCopyAttachment(buffer, kCVImageBufferFieldCountKey, nil) as? Int ?? 1
        let detail = CVBufferCopyAttachment(buffer, kCVImageBufferFieldDetailKey, nil) as? String
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let size = item.presentationSize
        let shape = size.width > 0 && size.height > 0 ? size.width / size.height : Double(width) / Double(height)
        let frame = VideoFrame(
            pixelBuffer: buffer, pts: time.seconds, duration: step > 0 && step < 0.2 ? step : 1 / 30,
            isInterlaced: fields == 2,
            isTopFieldFirst: detail != String(kCVImageBufferFieldDetailTemporalBottomFirst),
            displayAspect: shape, color: ColorInfo(pixelBuffer: buffer)
        )
        sizeChanged(size)
        lock.withLock { self.width = width; self.height = height; hasPicture = true; pictureMissingSince = nil }
        processor.process(frame) { [frames] in frames.append($0) }
        if frames.capacity != processor.wantedQueue { frames.capacity = processor.wantedQueue }
        lock.withLock { stages = processor.activeStages }
    }

    private func sizeChanged(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let new = size.width / size.height
        let changed = lock.withLock { () -> Bool in
            guard abs(aspect - new) > 0.001 else { return false }
            aspect = new
            return true
        }
        if changed { send(.aspect(new)) }
    }

    // MARK: State

    private func statusChanged(_ item: AVPlayerItem) {
        switch item.status {
        case .failed: fail(item.error)
        case .readyToPlay: Task { await loadTracks() }
        default: break
        }
    }

    private func updateState() {
        let (paused, picture, state) = lock.withLock { (isPaused, hasPicture, self.state) }
        let now = ProcessInfo.processInfo.systemUptime
        switch player.timeControlStatus {
        case .playing:
            let blindSince = lock.withLock { () -> TimeInterval? in
                waitingSince = nil
                // Opened again after a loss, the codec is known to work.
                guard !hasPicture, !expectsPicture, isVisible, aspect > 0 else { return nil }
                playingBlindSince = playingBlindSince ?? now
                return playingBlindSince
            }
            // Sound without its picture is not playing yet.
            if blindSince == nil || picture { setState(.playing) }
            if let blindSince, now - blindSince > Self.picturePatience { setState(.failed(.unsupported)) }
            // After failed requests AVPlayer may take a channel's version for
            // radio, and stays there a minute and a half after the network is
            // well again.
            let missing = lock.withLock { () -> TimeInterval in
                guard isVisible, hasPicture || expectsPicture else { return 0 }
                pictureMissingSince = pictureMissingSince ?? now
                return now - pictureMissingSince!
            }
            // On a line that is only slow the picture comes back by itself.
            if missing > 5 { Task { if await hasFailedRequests { send(.pictureLost(missing)) } } }
        case .paused:
            if paused, item.status == .readyToPlay { setState(.paused) }
            // A stall under some conditions leaves AVPlayer paused.
            else if !paused, item.status == .readyToPlay, state != .ended, !lock.withLock({ hasEndedEarly }) { player.play() }
        case .waitingToPlayAtSpecifiedRate:
            let since = lock.withLock { () -> TimeInterval in
                pictureMissingSince = nil
                if waitingSince == nil {
                    waitingSince = now
                    if self.state == .playing { stalls += 1 }
                }
                return waitingSince!
            }
            // Plenty of data and still no start: the codec is the problem.
            if !picture, !expectsPicture, now - since > 2.5, buffered > 4 { return setState(.failed(.unsupported)) }
            if picture || state != .opening { setState(.buffering(reconnecting: now - since > 5)) }
            if now - since > (picture ? Self.patience : Self.startPatience) { fail(URLError(.timedOut)) }
        @unknown default: break
        }
    }

    /// The last minute, as the buffer hides a failure for a while.
    private var hasFailedRequests: Bool {
        get async { (await item.errorLog?.events ?? []).contains { ($0.date?.timeIntervalSinceNow ?? 0) > -60 } }
    }

    private func fail(_ error: (any Error)?) {
        Task { setState(.failed(reason(error, codes: (await item.errorLog?.events ?? []).map(\.errorStatusCode)))) }
    }

    private func reason(_ error: (any Error)?, codes: [Int]) -> StreamError {
        if let status = codes.last(where: { [401, 403, 404, 410].contains($0) }) {
            return StreamError(status: status)
        } else if let known = error as? URLError {
            return StreamError(known)
        } else if let error = error as? NSError {
            let inner = error.userInfo[NSUnderlyingErrorKey] as? NSError
            if let url = inner, url.domain == NSURLErrorDomain {
                return StreamError(URLError(URLError.Code(rawValue: url.code)))
            } else if error.domain == NSURLErrorDomain {
                return StreamError(URLError(URLError.Code(rawValue: error.code)))
            }
        }
        return .unsupported
    }

    private func setState(_ new: PlaybackState) {
        let event = lock.withLock { () -> (@Sendable (EngineEvent) -> Void)? in
            guard state != new, !isStopped else { return nil }
            if case .failed = state { return nil }
            state = new
            return onEvent
        }
        event?(.state(new))
    }

    private func send(_ event: EngineEvent) { lock.withLock { onEvent }?(event) }

    // MARK: Tracks

    @MainActor private func loadTracks() async {
        var tracks: [MediaTrack] = [], options: [Int: (AVMediaSelectionGroup, AVMediaSelectionOption)] = [:]
        var audio: Int?, subtitle: Int?, written: Int?
        for (kind, characteristic) in [(MediaTrack.Kind.audio, AVMediaCharacteristic.audible), (.subtitle, .legible)] {
            guard let group = try? await asset.loadMediaSelectionGroup(for: characteristic) else { continue }
            let chosen = item.currentMediaSelection.selectedMediaOption(in: group)
            // The others would be listed and never show a word.
            let usable = kind == .audio ? group.options : item.selectableMediaSelectionOptions(in: group)
            for option in usable where !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
                let id = tracks.count + 1
                tracks.append(MediaTrack(id: id, kind: kind, language: option.extendedLanguageTag, title: option.displayName,
                                         codec: "", isDefault: option == group.defaultOption))
                options[id] = (group, option)
                if kind == .subtitle, written == nil, !option.hasMediaCharacteristic(.machineGenerated) { written = id }
                if option == chosen { if kind == .audio { audio = id } else { subtitle = id } }
            }
        }
        let wantsSubtitles = lock.withLock {
            self.options = options
            selection.tracks = tracks
            selection.audio = audio
            selection.subtitle = subtitle
            return prefersSubtitles
        }
        // Machine-made ones are there to be chosen, not to appear unasked.
        if wantsSubtitles, subtitle == nil, let written {
            selectSubtitle(written)
        } else {
            announceTracks()
        }
    }

    private func announceTracks() {
        let (event, selection) = lock.withLock { (onEvent, self.selection) }
        event?(.tracks(selection))
    }

    func legibleOutput(_: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers samples: [Any], forItemTime itemTime: CMTime) {
        let size = lock.withLock { pictureSize }
        var lines = strings.map(\.string), end = TimeInterval.infinity
        for sample in samples {
            guard CFGetTypeID(sample as CFTypeRef) == CMSampleBufferGetTypeID() else { continue }
            let buffer = sample as! CMSampleBuffer
            guard let data = try? CMSampleBufferGetDataBuffer(buffer)?.dataBytes() else { continue }
            lines += CaptionText.cues(inWebVTTSample: data)
            // The next caption replaces this one; without one it still ends.
            let duration = CMSampleBufferGetDuration(buffer).seconds
            if duration.isFinite, duration > 0 { end = itemTime.seconds + duration + 0.25 }
        }
        let overlay = CaptionText.overlay(lines.joined(separator: "\n"), size: size)
        captions.add(overlay.map { [$0] } ?? [], start: itemTime.seconds, end: end, replaces: true)
    }
}
