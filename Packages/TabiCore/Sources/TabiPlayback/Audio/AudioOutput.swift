import AVFoundation
import CoreMedia

/// Plays decoded sound and owns the clock the picture follows.
///
/// The synchronizer's timebase already accounts for output latency, so
/// Bluetooth and AirPlay speakers stay in sync with the picture.
final class AudioOutput: @unchecked Sendable {
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let lock = NSLock()
    /// Chunks not yet played, to hand over again when a device change makes
    /// the system drop what it had.
    private var recent: [(end: TimeInterval, buffer: CMSampleBuffer)] = []
    private var formats: [String: CMAudioFormatDescription] = [:]
    private var observer: (any NSObjectProtocol)?

    init() {
        renderer.audioTimePitchAlgorithm = .timeDomain
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        synchronizer.addRenderer(renderer)
        observer = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer, queue: nil
        ) { [weak self] _ in self?.refill() }
    }

    deinit {
        observer.map(NotificationCenter.default.removeObserver)
        synchronizer.setRate(0, time: .invalid)
        renderer.stopRequestingMediaData()
        renderer.flush()
    }

    // MARK: Clock

    var timebase: CMTimebase { synchronizer.timebase }
    var time: TimeInterval { CMTimebaseGetTime(synchronizer.timebase).seconds }
    var rate: Double { CMTimebaseGetRate(synchronizer.timebase) }

    func setRate(_ rate: Double, time: TimeInterval? = nil) {
        if let time {
            synchronizer.setRate(Float(rate), time: CMTime(seconds: time, preferredTimescale: 90_000))
        } else {
            synchronizer.rate = Float(rate)
        }
    }

    /// Moves a running clock forward. Sound already handed over would pull it
    /// back, so what lies ahead is handed over again.
    func jump(to time: TimeInterval) {
        let rate = Float(rate)
        lock.withLock {
            synchronizer.rate = 0
            renderer.flush()
            recent.removeAll { $0.end <= time }
            recent.forEach { renderer.enqueue($0.buffer) }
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

    var isReady: Bool { renderer.isReadyForMoreMediaData }

    func enqueue(_ chunk: AudioChunk) {
        guard let buffer = makeBuffer(chunk) else { return }
        let now = time
        lock.withLock {
            recent.removeAll { $0.end < now - 0.5 }
            recent.append((chunk.pts + chunk.duration, buffer))
            renderer.enqueue(buffer)
        }
    }

    func flush() {
        lock.withLock {
            recent.removeAll()
            renderer.flush()
        }
    }

    private func refill() {
        let now = time
        lock.withLock {
            recent.removeAll { $0.end < now }
            recent.forEach { renderer.enqueue($0.buffer) }
        }
    }

    private func makeBuffer(_ chunk: AudioChunk) -> CMSampleBuffer? {
        guard let format = format(channels: chunk.channels, rate: chunk.sampleRate) else { return nil }
        let bytes = chunk.samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return nil }
        chunk.samples.withUnsafeBytes { source in
            _ = CMBlockBufferReplaceDataBytes(with: source.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        var buffer: CMSampleBuffer?
        // A timescale of the sample rate keeps consecutive chunks exact.
        let pts = CMTime(value: Int64((chunk.pts * Double(chunk.sampleRate)).rounded()), timescale: Int32(chunk.sampleRate))
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: chunk.frames,
            presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &buffer
        )
        return buffer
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
