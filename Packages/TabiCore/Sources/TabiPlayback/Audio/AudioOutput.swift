import AVFoundation
import CoreMedia

/// Plays decoded sound and owns the clock the picture follows.
///
/// The synchronizer's timebase already accounts for output latency, so
/// Bluetooth and AirPlay speakers stay in sync with the picture.
final class AudioOutput: @unchecked Sendable {
    private typealias Sample = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>

    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let lock = NSLock()
    /// Used under the lock only.
    private let receiver: AVSampleBufferAudioRenderer.Receiver
    /// Chunks not yet played, to hand over again when a device change makes
    /// the system drop what it had.
    private var recent: [(end: TimeInterval, sample: Sample)] = []
    private var askedAt: TimeInterval = 0
    private var formats: [String: CMAudioFormatDescription] = [:]

    init() {
        renderer.audioTimePitchAlgorithm = .timeDomain
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        receiver = synchronizer.sampleBufferReceiver(adding: renderer)
    }

    deinit {
        synchronizer.setRate(0, time: .invalid)
        receiver.flush()
    }

    // MARK: Clock

    var timebase: CMTimebase { synchronizer.timebase }
    var time: TimeInterval { CMTimebaseGetTime(synchronizer.timebase).seconds }
    var rate: Double { CMTimebaseGetRate(synchronizer.timebase) }

    func setRate(_ rate: Double, time: TimeInterval? = nil) {
        lock.withLock { askedAt = ProcessInfo.processInfo.systemUptime }
        if let time {
            synchronizer.setRate(Float(rate), time: CMTime(seconds: time, preferredTimescale: 90_000))
        } else {
            synchronizer.rate = Float(rate)
        }
    }

    /// Keeps a started clock at `rate`.
    ///
    /// Started again after a stall, the synchronizer now and then says it
    /// runs while its clock stands still. The same rate again changes
    /// nothing; a rate with a time does. Slow speakers get a second first.
    func keepRate(_ rate: Double) {
        if abs(Double(synchronizer.rate) - rate) > 0.001 {
            setRate(rate)
        } else if self.rate == 0, ProcessInfo.processInfo.systemUptime - lock.withLock({ askedAt }) > 1 {
            setRate(rate, time: time)
        }
    }

    /// Moves a running clock forward. Sound already handed over would pull it
    /// back, so what lies ahead is handed over again.
    func jump(to time: TimeInterval) {
        let rate = Float(rate)
        lock.withLock {
            synchronizer.rate = 0
            refill(from: time)
            askedAt = ProcessInfo.processInfo.systemUptime
            synchronizer.setRate(rate, time: CMTime(seconds: time, preferredTimescale: 90_000))
        }
    }

    /// The timeline time when the display shows its frame at `hostTime`.
    func time(atHostTime hostTime: CFTimeInterval) -> TimeInterval {
        let host = CMTime(seconds: hostTime, preferredTimescale: 1_000_000_000)
        return CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: synchronizer.timebase).seconds
    }

    // MARK: Sound

    var volume: Float {
        get { renderer.volume }
        set { renderer.volume = newValue }
    }

    var isMuted: Bool {
        get { renderer.isMuted }
        set { renderer.isMuted = newValue }
    }

    func enqueue(_ chunk: AudioChunk) {
        guard let sample = makeSample(chunk) else { return }
        let now = time
        lock.withLock {
            recent.removeAll { $0.end < now - 0.5 }
            recent.append((chunk.pts + chunk.duration, sample))
            // After a change of speakers the system may have dropped what it had.
            if case .enqueuedWithSuggestedFlush = receiver.enqueueImmediately(sample) { refill(from: now) }
        }
    }

    func flush() {
        lock.withLock {
            recent.removeAll()
            receiver.flush()
        }
    }

    /// Starts over with what lies ahead. Under the lock.
    private func refill(from time: TimeInterval) {
        receiver.flush()
        recent.removeAll { $0.end <= time }
        recent.forEach { _ = receiver.enqueueImmediately($0.sample) }
    }

    private func makeSample(_ chunk: AudioChunk) -> Sample? {
        guard let format = format(channels: chunk.channels, rate: chunk.sampleRate) else { return nil }
        let bytes = chunk.samples.withUnsafeBytes { Data($0) }
        // A timescale of the sample rate keeps consecutive chunks exact.
        let pts = CMTime(value: Int64((chunk.pts * Double(chunk.sampleRate)).rounded()), timescale: Int32(chunk.sampleRate))
        return Sample(CMReadySampleBuffer(audioDataBuffer: CMReadOnlyDataBlockBuffer(bytes), formatDescription: format,
                                          sampleCount: chunk.frames, presentationTimeStamp: pts))
    }

    private func format(channels: Int, rate: Int) -> CMAudioFormatDescription? {
        let key = "\(channels)/\(rate)"
        if let known = formats[key] { return known }
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: UInt32(4 * channels),
            mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32, mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = switch channels {
        case 1: kAudioChannelLayoutTag_Mono
        case 2: kAudioChannelLayoutTag_Stereo
        default: kAudioChannelLayoutTag_MPEG_5_1_A
        }
        var made: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: MemoryLayout<AudioChannelLayout>.size,
                                       layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &made)
        formats[key] = made
        return made
    }
}
