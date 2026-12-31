import Foundation

public enum PlaybackState: Sendable, Equatable {
    case idle
    case opening
    /// Waiting for data. `reconnecting` means the connection itself is gone.
    case buffering(reconnecting: Bool)
    case playing
    case paused
    case ended
    case failed(StreamError)
}

public struct TrackSelection: Sendable, Equatable {
    public var tracks: [MediaTrack] = []
    public var audio: Int?
    public var subtitle: Int?
    public var dualMono = MediaTrack.DualMono.main
    public init() {}
}

/// Numbers about a running stream, for the statistics overlay and tests.
public struct PlaybackStats: Sendable, Equatable {
    public var engine = ""
    public var codec = ""
    public var width = 0
    public var height = 0
    public var isHardware = false
    public var isInterlaced = false
    public var isFilm = false
    public var stages: [String] = []
    public var buffered: TimeInterval = 0
    public var stalls = 0
    public var reconnects = 0
    public var framesShown = 0
    public var framesLate = 0
    public var bitrate: Double = 0
    public var rate: Double = 0
}

enum EngineEvent: Sendable {
    case state(PlaybackState)
    case tracks(TrackSelection)
    case aspect(Double)
    /// After failed requests the sound goes on without the picture. Sent
    /// again and again, with the seconds it has been missing.
    case pictureLost(TimeInterval)
    /// After failed requests a film ends in the middle.
    case endedEarly
}

/// One way of playing one source. `StreamEngine` is ours; `SystemEngine`
/// wraps AVPlayer. Both hand their pictures to the same renderer.
protocol PlaybackEngine: FrameSource {
    func start(_ onEvent: @escaping @Sendable (EngineEvent) -> Void)
    /// Returns once the connection is closed.
    func stop()
    func setPaused(_ paused: Bool)
    func seek(to time: TimeInterval)
    func selectAudio(_ id: Int?)
    func selectSubtitle(_ id: Int?)
    func setDualMono(_ mode: MediaTrack.DualMono)
    func setVolume(_ volume: Float, muted: Bool)
    func setSettings(_ settings: FrameProcessor.Settings)
    /// Somebody else shows the pictures from now on.
    func repeatPicture()
    /// False while nobody can see the picture; sound goes on.
    func setVisible(_ visible: Bool)
    func networkCameBack()

    var position: TimeInterval { get }
    var duration: TimeInterval? { get }
    var isLive: Bool { get }
    var canSeek: Bool { get }
    /// How far behind the newest data a live stream plays.
    var liveDelay: TimeInterval { get }
    var stats: PlaybackStats { get }
}
