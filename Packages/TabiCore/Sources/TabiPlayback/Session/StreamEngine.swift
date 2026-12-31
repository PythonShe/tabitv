import CTabiFFmpeg
import Foundation

/// Our own playback engine: FFmpeg reads and decodes, the synchronizer keeps
/// time, Metal draws.
///
/// Three threads do the work and meet only in queues: one reads, one makes
/// pictures, one makes sound. A timer looks after them: it starts and stops
/// the clock, reacts to an empty buffer and prepares captions.
final class StreamEngine: PlaybackEngine, @unchecked Sendable {
    struct Limits: Sendable {
        var bufferSeconds: TimeInterval = 60
        var bufferBytes = 192 << 20
        /// Decoded sound waiting in the system. Short, so that a language
        /// switch is heard at once.
        var audioAhead: TimeInterval = 1.2
        /// How long to look for a live playlist that went away.
        var playlistPatience: TimeInterval = 60
    }

    private let request: StreamRequest
    private let wantsLive: Bool
    private let startAt: TimeInterval
    private let prefersSubtitles: Bool
    private let limits: Limits
    private let demuxer: Demuxer
    private let output = AudioOutput()
    private let frames = FrameQueue()
    private let captions = CaptionStore()
    private let timerQueue = DispatchQueue(label: "tabitv.engine", qos: .userInteractive)
    private var timer: (any DispatchSourceTimer)?
    private let lock = NSLock()

    /// There is a version of this source for slower lines. Set before the
    /// engine starts.
    var hasOtherVersion = false

    // Guarded by `lock`.
    private var opened: (reader: HTTPByteReader, response: HTTPByteReader.Response)?
    private var onEvent: (@Sendable (EngineEvent) -> Void)?
    private var queues: [Int: PacketQueue] = [:]
    private var selection = TrackSelection()
    private var hasPickedSubtitle = false
    private var videoTrack: Int?
    private var info: Demuxer.Info?
    private var state = PlaybackState.idle
    private var isStopped = false
    private var isPaused = false
    private var isRunning = false
    private var isVisible = true
    private var settings = FrameProcessor.Settings()
    private var seekTarget: TimeInterval?
    private var hasReachedEnd = false
    private var failure: StreamError?
    private var policy: BufferPolicy
    private var aspect = 0.0
    private var pictureSize = CGSize.zero
    private var _stats = PlaybackStats()
    private var audioDecodedEnd: TimeInterval?
    private var audioStart: TimeInterval?
    /// Where decoded media begins, to measure the buffer before the clock
    /// runs: the picture decides, or the sound when there is none.
    private var firstSound: TimeInterval?
    private var firstHidden: TimeInterval?
    private var hasGivenUpOnPicture = false
    /// The sound started alone; a live picture that turns up later is worth
    /// a jump.
    private var isMissingPicture = false
    private var epoch = 0
    private var startTime: TimeInterval?
    private var videoFinished = false
    private var audioFinished = false
    private var starvedSince: TimeInterval?
    /// Every channel begins some seconds behind; a playlist by three of its
    /// segments. Only what comes on top is a delay.
    private var joinedBehind: TimeInterval = 0
    private var joinedAt: TimeInterval?
    private var bitrateMark: (time: TimeInterval, bytes: Int64) = (0, 0)

    // Timer queue only.
    private var arib: ARIBCaptions?
    private var subtitles = SubtitleDecoder()

    /// - Parameter opened: the connection made while finding out what the
    ///   source is.
    init(request: StreamRequest, isLive: Bool, startAt: TimeInterval = 0, prefersSubtitles: Bool = false,
         opened: (reader: HTTPByteReader, response: HTTPByteReader.Response)? = nil,
         limits: Limits = .init(), network: HTTPByteReader.Limits = .init(), buffer: BufferPolicy.Limits = .init()) {
        self.request = request
        wantsLive = isLive
        self.startAt = startAt
        self.prefersSubtitles = prefersSubtitles
        self.opened = opened
        self.limits = limits
        demuxer = Demuxer(request: request, isLive: isLive, limits: network, patience: limits.playlistPatience)
        policy = BufferPolicy(isLive: isLive, limits: buffer)
    }

    deinit { stop() }

    // MARK: Control

    func start(_ onEvent: @escaping @Sendable (EngineEvent) -> Void) {
        lock.withLock { self.onEvent = onEvent }
        setState(.opening)
        spawn("tabitv.read") { $0.readLoop() }
        spawn("tabitv.video") { $0.videoLoop() }
        spawn("tabitv.audio") { $0.audioLoop() }
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now(), repeating: 0.03, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    func stop() {
        let (timer, all, spare) = lock.withLock {
            isStopped = true
            onEvent = nil
            defer { self.timer = nil; opened = nil }
            return (self.timer, Array(queues.values), opened)
        }
        timer?.cancel()
        spare?.reader.close()
        demuxer.cancel()
        all.forEach { $0.close() }
        frames.close()
        output.setRate(0)
        output.flush()
    }

    func setPaused(_ paused: Bool) {
        lock.withLock { isPaused = paused }
        timerQueue.async { [weak self] in self?.tick() }
    }

    func seek(to time: TimeInterval) {
        lock.withLock {
            guard info?.isSeekable == true else { return }
            seekTarget = max(0, min(time, (info?.duration ?? time) - 0.5))
        }
    }

    func selectAudio(_ id: Int?) {
        lock.withLock { selection.audio = id }
        announceTracks()
    }

    func selectSubtitle(_ id: Int?) {
        lock.withLock {
            selection.subtitle = id
            hasPickedSubtitle = true
        }
        captions.clear()
        announceTracks()
    }

    func setDualMono(_ mode: MediaTrack.DualMono) {
        lock.withLock { selection.dualMono = mode }
        announceTracks()
    }

    func setVolume(_ volume: Float, muted: Bool) {
        output.volume = volume
        output.isMuted = muted
    }

    func setSettings(_ settings: FrameProcessor.Settings) { lock.withLock { self.settings = settings } }
    func repeatPicture() { frames.repeatShown() }
    func setVisible(_ visible: Bool) { lock.withLock { isVisible = visible } }
    func networkCameBack() { demuxer.retryNow() }

    // MARK: Reading state

    var position: TimeInterval {
        let (target, started) = lock.withLock { (seekTarget, startTime != nil) }
        // Wireless speakers sound late, and the clock waits for them below zero.
        return target ?? (started ? max(0, output.time) : startAt)
    }

    var duration: TimeInterval? { lock.withLock { info?.duration } }
    var canSeek: Bool { lock.withLock { info?.isSeekable ?? false } }
    var isLive: Bool { lock.withLock { info?.isLive ?? wantsLive } }
    var liveDelay: TimeInterval { lock.withLock { info?.isLive == true ? max(0, bufferedLocked() - joinedBehind) : 0 } }

    var stats: PlaybackStats {
        lock.withLock {
            var s = _stats
            s.engine = "FFmpeg"
            s.buffered = bufferedLocked()
            s.stalls = policy.stalls
            s.framesShown = frames.totalFrames
            s.framesLate = frames.lateFrames
            s.rate = output.rate
            return s
        }
    }

    // MARK: Pictures

    func nextFrame(hostTime: CFTimeInterval, halfRefresh: TimeInterval) -> VideoFrame? {
        let running = lock.withLock { isRunning }
        return running ? frames.next(at: output.time(atHostTime: hostTime), halfRefresh: halfRefresh) ?? (frames.isRepeating ? frames.takeFirst() : nil) : frames.takeFirst()
    }

    func overlays(hostTime: CFTimeInterval, pictureSize: CGSize) -> (version: Int, items: [Overlay]) {
        lock.withLock { self.pictureSize = pictureSize }
        return captions.current(at: output.time(atHostTime: hostTime))
    }

    // MARK: Threads

    private func spawn(_ name: String, _ body: @escaping @Sendable (StreamEngine) -> Void) {
        let thread = Thread { [weak self] in
            guard let self else { return }
            body(self)
        }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private var stopped: Bool { lock.withLock { isStopped } }

    private func readLoop() {
        defer { demuxer.close() }
        do throws(StreamError) {
            let handed = lock.withLock { defer { opened = nil }; return opened }
            try demuxer.open(using: handed)
            let info = demuxer.info
            lock.withLock {
                self.info = info
                policy.isLive = info.isLive
            }
            take(demuxer.tracks)
            if startAt > 0, info.isSeekable { performSeek(startAt) }
        } catch {
            if error != .cancelled { setState(.failed(error)) }
            return
        }
        while !stopped {
            autoreleasepool {
                if let target = lock.withLock({ seekTarget }) { return performSeek(target) }
                if lock.withLock({ hasReachedEnd }) || isFull() { return Thread.sleep(forTimeInterval: 0.02) }
                do throws(StreamError) {
                    switch try demuxer.next() {
                    case .packet(let packet): queue(for: packet.track)?.append(packet)
                    case .tracks(let tracks): take(tracks)
                    case .end: if !recover() { finishReading() }
                    }
                } catch {
                    if error != .cancelled, recover() { return }
                    // What is buffered still plays, and the timer reports the
                    // failure when it runs out. Until then a seek may help.
                    if error == .cancelled { return lock.withLock { hasReachedEnd = true } }
                    // Looking for the playlist again may have said why.
                    lock.withLock { failure = failure ?? error }
                    finishReading()
                }
            }
        }
    }

    /// Gets a live playlist going again after FFmpeg gave it up.
    private func recover() -> Bool {
        guard demuxer.info.isLive, demuxer.info.format == "hls", !stopped else { return false }
        do throws(StreamError) {
            return try demuxer.reopen()
        } catch {
            if error != .cancelled { lock.withLock { failure = error } }
            return false
        }
    }

    private func finishReading() {
        let all = lock.withLock { hasReachedEnd = true; return Array(queues.values) }
        all.forEach { $0.appendEnd() }
    }

    private func isFull() -> Bool {
        lock.withLock {
            let bytes = queues.values.reduce(0) { $0 + $1.bytes }
            return bytes > limits.bufferBytes || bufferedLocked() > limits.bufferSeconds
        }
    }

    private func queue(for track: Int) -> PacketQueue? { lock.withLock { queues[track] } }

    private func performSeek(_ target: TimeInterval) {
        output.setRate(0)
        guard demuxer.seek(to: target) else {
            lock.withLock { seekTarget = nil }
            return
        }
        let epoch = lock.withLock { self.epoch += 1; return self.epoch }
        // First, or a picture of the new position could be thrown away.
        frames.flush(epoch: epoch)
        lock.withLock {
            isRunning = false
            failure = nil
            hasReachedEnd = false
            videoFinished = false
            audioFinished = false
            audioDecodedEnd = nil
            audioStart = target
            firstSound = nil
            firstHidden = nil
            startTime = target
            queues.values.forEach { $0.flush(from: target, epoch: epoch) }
        }
        output.flush()
        output.setRate(0, time: target)
        captions.clear()
        lock.withLock { if seekTarget == target { seekTarget = nil } }
    }

    /// Adopts the tracks of a new or changed programme, keeping the viewer's
    /// choice where the new programme has something like it.
    private func take(_ tracks: [MediaTrack]) {
        lock.withLock {
            let old = selection
            var tracks = tracks
            for i in tracks.indices {
                if old.tracks.first(where: { $0.id == tracks[i].id })?.isDualMono == true { tracks[i].isDualMono = true }
                if queues[tracks[i].id] == nil { queues[tracks[i].id] = PacketQueue() }
            }
            selection.tracks = tracks
            func pick(_ kind: MediaTrack.Kind, _ current: Int?) -> Int? {
                let options = tracks.filter { $0.kind == kind }
                if let current, options.contains(where: { $0.id == current }) { return current }
                let before = old.tracks.first { $0.id == current }
                return (options.first { before != nil && $0.language == before?.language } ?? options.first(where: \.isDefault) ?? options.first)?.id
            }
            videoTrack = pick(.video, videoTrack)
            selection.audio = pick(.audio, selection.audio)
            if selection.subtitle != nil || (!hasPickedSubtitle && prefersSubtitles) { selection.subtitle = pick(.subtitle, selection.subtitle) }
        }
        announceTracks()
    }

    private func announceTracks() {
        let (event, selection) = lock.withLock { (onEvent, self.selection) }
        event?(.tracks(selection))
    }

    private func videoLoop() {
        let decoder = VideoDecoder()
        let processor = FrameProcessor()
        var current: Int?
        var skipBefore = -TimeInterval.infinity
        var epoch = 0
        while !stopped { autoreleasepool {
            let (id, queue, settings, visible) = lock.withLock { (videoTrack, videoTrack.flatMap { queues[$0] }, self.settings, isVisible) }
            guard let id, let queue else {
                return Thread.sleep(forTimeInterval: 0.02)
            }
            if id != current {
                current = id
                decoder.flush()
            }
            guard let item = queue.next(timeout: 0.05) else { return }
            processor.settings = settings
            decoder.assumesHDColor = lock.withLock { info?.isISDB ?? false }

            func handle(_ frame: VideoFrame) {
                if frame.pts < skipBefore { return }
                if frame.displayAspect != lock.withLock({ aspect }) {
                    lock.withLock { aspect = frame.displayAspect }
                    send(.aspect(frame.displayAspect))
                }
                lock.withLock {
                    _stats.width = frame.width
                    _stats.height = frame.height
                    _stats.isInterlaced = frame.isInterlaced
                    _stats.isHardware = decoder.decodesInHardware
                }
                // Pictures nobody will see are not worth filtering.
                if !visible { return waitHidden(frame, epoch) }
                let running = lock.withLock { isRunning }
                if running, frame.pts < output.time - 0.3 { return }
                processor.process(frame) { picture in
                    let start = ProcessInfo.processInfo.systemUptime
                    frames.append(picture, epoch: epoch)
                    processor.noteWaiting(ProcessInfo.processInfo.systemUptime - start)
                }
                lock.withLock {
                    _stats.isFilm = processor.isFilm
                    _stats.stages = processor.activeStages
                }
            }

            switch item {
            case .packet(let packet):
                do throws(StreamError) { try decoder.decode(packet, output: handle) } catch { fail(error) }
            case .flush(let from, let new):
                epoch = new
                decoder.flush()
                processor.reset()
                skipBefore = from - 0.001
            case .end:
                try? decoder.decode(nil, output: handle)
                processor.finish { frames.append($0, epoch: epoch) }
                lock.withLock { videoFinished = true }
            }
        } }
    }

    /// Keeps the decoder in step with the sound while nobody watches, so
    /// that the picture is there at once when the window comes back.
    private func waitHidden(_ frame: VideoFrame, _ epoch: Int) {
        lock.withLock { if firstHidden == nil { firstHidden = frame.pts } }
        while !stopped, lock.withLock({ !isVisible && self.epoch == epoch && seekTarget == nil }) {
            if lock.withLock({ startTime }) != nil, frame.pts <= output.time + 0.2 { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func audioLoop() {
        var decoder = AudioDecoder()
        var current: Int?
        while !stopped { autoreleasepool {
            let (id, queue, mode) = lock.withLock { (selection.audio, selection.audio.flatMap { queues[$0] }, selection.dualMono) }
            guard let id, let queue else {
                if current != nil { output.flush(); current = nil }
                return Thread.sleep(forTimeInterval: 0.02)
            }
            let switched = current != nil && (current != id || decoder.dualMono != mode)
            if switched {
                output.flush()
                if current != id { decoder = AudioDecoder(); queue.trim(before: output.time) }
                lock.withLock { audioDecodedEnd = nil }
            }
            current = id
            decoder.dualMono = mode
            guard let item = queue.next(timeout: 0.05) else { return }
            switch item {
            case .packet(let packet):
                // A broken packet is a click, not a reason to stop.
                try? decoder.decode(packet) { play($0, track: id) }
            case .flush(let from, _):
                decoder.flush()
                lock.withLock { audioStart = from }
            case .end:
                try? decoder.decode(nil) { play($0, track: id) }
                lock.withLock { audioFinished = true }
            }
        } }
    }

    private func play(_ chunk: AudioChunk, track: Int) {
        let end = chunk.pts + chunk.duration
        if chunk.isDualMono { noteDualMono(track) }
        while !stopped {
            let (running, start, selected) = lock.withLock { () -> (Bool, TimeInterval, Int?) in
                if firstSound == nil { firstSound = chunk.pts }
                return (isRunning, startTime == nil ? firstSound! : output.time, selection.audio)
            }
            guard selected == track, !hasPendingSeek else { return }
            if let floor = lock.withLock({ audioStart }), end <= floor { return }
            if running {
                if end < output.time { return }
                if chunk.pts < output.time + limits.audioAhead { break }
            } else if chunk.pts < start + limits.audioAhead {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard !stopped else { return }
        output.enqueue(chunk)
        lock.withLock { audioDecodedEnd = max(audioDecodedEnd ?? end, end) }
    }

    private var hasPendingSeek: Bool { lock.withLock { seekTarget != nil } }

    private func noteDualMono(_ id: Int) {
        let isNew = lock.withLock {
            guard let i = selection.tracks.firstIndex(where: { $0.id == id }), !selection.tracks[i].isDualMono else { return false }
            selection.tracks[i].isDualMono = true
            return true
        }
        if isNew { announceTracks() }
    }

    // MARK: Clock

    private func bufferedLocked() -> TimeInterval {
        let now = isRunning || startTime != nil ? output.time : nil
        let begin = expectsPicture ? frames.firstTime : firstSound ?? firstHidden
        let ends = [videoTrack, selection.audio].compactMap { $0.flatMap { queues[$0]?.lastEnd } }
        guard let first = ends.min(), let last = ends.max() else { return 0 }
        // A track that stopped sending does not hold the other one back.
        let end = last - first > 3 ? last : first
        let from = now ?? begin ?? end
        return max(0, end - from)
    }

    /// Whether starting waits for a picture (`lock` held).
    private var expectsPicture: Bool { videoTrack != nil && isVisible && !hasGivenUpOnPicture }

    private func tick() {
        guard !stopped else { return }
        let now = ProcessInfo.processInfo.systemUptime
        trimUnheard()
        updateBitrate(now)

        let (running, paused, ended, buffered, threshold, needsPicture) = lock.withLock { () -> (Bool, Bool, Bool, TimeInterval, TimeInterval, Bool) in
            // Scrambled or broken video: better sound alone than nothing.
            if !isRunning, frames.firstTime == nil, let firstSound, let end = selection.audio.flatMap({ queues[$0]?.lastEnd }), end - firstSound > 6 {
                hasGivenUpOnPicture = true
            } else if frames.firstTime != nil { hasGivenUpOnPicture = false }
            return (isRunning, isPaused, hasReachedEnd, bufferedLocked(), policy.resumeThreshold, expectsPicture)
        }
        if hasPendingSeek { return }

        lock.withLock {
            guard running, joinedAt == nil || now - joinedAt! < 6 else { return }
            joinedAt = joinedAt ?? now
            joinedBehind = max(joinedBehind, min(buffered, 40))
        }
        if running {
            frames.dropLate(before: output.time - 0.3)
            if paused {
                stopClock()
                setState(.paused)
            } else if ended, isPlayedOut() {
                stopClock()
                finish()
            } else if !ended, buffered < 0.05 {
                stopClock()
                lock.withLock { policy.stalled(now: now) }
                setState(.buffering(reconnecting: demuxer.isReconnecting))
            } else {
                // The clock needs a moment to report the jump.
                if jumpToPicture() { return }
                let rate = lock.withLock { policy.rate(buffered: buffered, now: now) }
                if abs(output.rate - rate) > 0.001 { output.setRate(rate) }
                setState(.playing)
            }
        } else if paused {
            // Opened while paused: the first picture is all there is to do.
            // Radio has none.
            if lock.withLock({ startTime != nil || (firstSound != nil && !expectsPicture) }) || frames.firstTime != nil { setState(.paused) }
        } else if lock.withLock({ info }) != nil {
            let picture = frames.firstTime
            let ready = !needsPicture || picture != nil || lock.withLock { videoFinished }
            if ready, buffered >= threshold || ended {
                if ended, isPlayedOut(), picture == nil { finish() } else { startClock(firstPicture: picture) }
            } else if lock.withLock({ startTime }) != nil {
                setState(.buffering(reconnecting: demuxer.isReconnecting))
            } else if demuxer.isReconnecting {
                setState(.buffering(reconnecting: true))
            }
        }
        updateCaptions()
    }

    private func startClock(firstPicture: TimeInterval?) {
        let begin = lock.withLock { () -> TimeInterval? in
            let audio = selection.audio.flatMap { _ in audioDecodedEnd }
            if let startTime {
                // After lost data the next pictures may start later than the
                // clock stood. Jump instead of showing a frozen picture.
                let now = output.time
                let hasSound = audio.map { $0 > now + 0.1 } ?? false
                self.startTime = max(startTime, firstPicture.map { !hasSound && $0 > now + 0.5 ? $0 : now } ?? now)
                return self.startTime
            }
            // Sound before the first picture is dropped: channels appear with
            // picture and sound together.
            startTime = firstPicture ?? firstSound ?? firstHidden
            isMissingPicture = firstPicture == nil && videoTrack != nil && isVisible && info?.isLive == true
            return startTime
        }
        guard let begin else { return }
        let rate = lock.withLock { () -> Double in
            isRunning = true
            return policy.rate(buffered: bufferedLocked(), now: ProcessInfo.processInfo.systemUptime)
        }
        output.setRate(rate, time: begin)
        setState(.playing)
    }

    /// Joined in the middle of a long group of pictures, a channel would play
    /// the sound from before the first picture and show black meanwhile.
    private func jumpToPicture() -> Bool {
        guard lock.withLock({ isMissingPicture }), let picture = frames.firstTime else { return false }
        let ahead = picture - output.time
        let isReady = lock.withLock { () -> Bool in
            guard ahead > 0.5 else { isMissingPicture = false; return false }
            // Enough has to be there after the picture, or it would stall.
            guard let end = selection.audio.flatMap({ queues[$0]?.lastEnd }), end - picture >= policy.resumeThreshold else { return false }
            isMissingPicture = false
            return true
        }
        if isReady { output.jump(to: picture) }
        return isReady
    }

    private func stopClock() {
        output.setRate(0)
        lock.withLock { isRunning = false }
    }

    private func isPlayedOut() -> Bool {
        let time = output.time
        return lock.withLock {
            let videoDone = videoTrack == nil || !isVisible || (videoFinished && frames.count == 0)
            let audioDone = selection.audio == nil || (audioFinished && (audioDecodedEnd ?? 0) <= time + 0.05)
            return videoDone && audioDone
        }
    }

    private func finish() {
        let failure = lock.withLock { self.failure }
        setState(failure.map(PlaybackState.failed) ?? (isLive ? .failed(.ended) : .ended))
    }

    private func fail(_ error: StreamError) {
        lock.withLock { failure = error }
        setState(.failed(error))
        demuxer.cancel()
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

    /// Unselected audio and caption tracks keep only what is still ahead.
    private func trimUnheard() {
        let (others, running) = lock.withLock {
            (queues.filter { $0.key != videoTrack && $0.key != selection.audio && $0.key != selection.subtitle }.map(\.value), isRunning)
        }
        guard running else { return }
        let time = output.time
        others.forEach { $0.trim(before: time) }
    }

    private func updateBitrate(_ now: TimeInterval) {
        let bytes = demuxer.bytesReceived
        lock.withLock {
            guard now - bitrateMark.time >= 1 else { return }
            if bitrateMark.time > 0 { _stats.bitrate = Double(bytes - bitrateMark.bytes) * 8 / (now - bitrateMark.time) }
            bitrateMark = (now, bytes)
        }
    }

    // MARK: Captions

    private func updateCaptions() {
        let (track, queue, size) = lock.withLock {
            (selection.tracks.first { $0.id == selection.subtitle }, selection.subtitle.flatMap { queues[$0] }, pictureSize)
        }
        guard let track, let queue, size != .zero else { return }
        if track.isARIBCaption {
            if arib == nil { arib = ARIBCaptions() }
            if arib?.setSize(size) == true, let again = arib?.render() { store(again) }
        }
        while let item = queue.next(dueBy: output.time + 1) {
            guard case .packet(let packet) = item else {
                arib?.flush()
                subtitles.flush()
                continue
            }
            if track.isARIBCaption {
                if let made = arib?.decode(packet) { store(made) }
            } else if let made = subtitles.decode(packet, size: size) {
                captions.add(made.overlays, start: made.start, end: made.duration.map { made.start + $0 } ?? .infinity, replaces: made.isBitmap)
            }
        }
    }

    private func store(_ made: ARIBCaptions.Output) {
        captions.add(made.overlays, start: made.start, end: made.duration.map { made.start + $0 } ?? .infinity, replaces: true)
    }
}
