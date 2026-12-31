import Foundation
import Metal
import QuartzCore
import Synchronization

/// Plays a source without a window, pulling pictures at 120 Hz the way a
/// display would. For the command line tool and tests.
///
/// With a height it also draws them, for a window that tall.
public enum HeadlessProbe {
    @MainActor
    public static func run(_ item: Player.Item, seconds: TimeInterval, height: Int? = nil, smooth: Bool = false, log: @escaping (String) -> Void) async {
        let begin = ProcessInfo.processInfo.systemUptime
        func stamp() -> String { String(format: "%7.2f", ProcessInfo.processInfo.systemUptime - begin) }
        let player = Player()
        player.prefersSubtitles = true
        player.setVolume(0, muted: true)
        player.onEvent = { event in
            switch event {
            case .state(let state): log("\(stamp()) \(state)")
            case .aspect(let aspect): log("\(stamp()) aspect \(String(format: "%.3f", aspect))")
            case .tracks(let s):
                let names = s.tracks.map { "\($0.id):\($0.codec)\($0.isDualMono ? "(dual)" : "")/\($0.language ?? "-")" }
                log("\(stamp()) tracks \(names.joined(separator: " ")) audio=\(s.audio ?? -1) sub=\(s.subtitle ?? -1)")
            case .canResume: log("\(stamp()) network is back")
            }
        }
        if let height { player.setPictureHeight(height) }
        player.smoothsMotion = smooth
        let screen = height.flatMap(OffscreenView.init)
        player.play(item)
        var captions = 0, version = 0, ticks = 0, next = CACurrentMediaTime()
        while ProcessInfo.processInfo.systemUptime - begin < seconds {
            // Refreshes as even as those of a display.
            next = max(next + 1.0 / 120, CACurrentMediaTime())
            try? await Task.sleep(until: .now + .seconds(next - CACurrentMediaTime()), tolerance: .zero)
            guard let source = player.frameSource else { continue }
            let host = next
            if let frame = source.nextFrame(hostTime: host, halfRefresh: 1.0 / 240) { screen?.draw(frame) }
            let current = source.overlays(hostTime: host, pictureSize: CGSize(width: 1920, height: 1080))
            if current.version != version, current.version != 0 { captions += 1 }
            version = current.version
            ticks += 1
            if ticks % 250 == 0 {
                let s = player.stats
                log("\(stamp()) \(s.engine) t=\(String(format: "%.2f", player.position)) buf=\(String(format: "%.2f", s.buffered)) delay=\(String(format: "%.1f", player.liveDelay)) \(s.width)x\(s.height) hw=\(s.isHardware) i=\(s.isInterlaced) film=\(s.isFilm) \(s.stages) shown=\(s.framesShown) late=\(s.framesLate) stalls=\(s.stalls) rate=\(s.rate) \(Int(s.bitrate / 1000))kbps captions=\(captions)")
            }
        }
        if let screen { log("drawn in \(screen.summary)") }
        await player.shutDown()
    }
}

/// Gives the GPU the same work as a window.
private final class OffscreenView: @unchecked Sendable {
    private let renderer: VideoRenderer
    private let target: any MTLTexture
    private let times = Mutex<[Double]>([])

    init?(height: Int) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: height * 16 / 9, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        guard let renderer = VideoRenderer(gpu: .shared), let target = GPU.shared?.device.makeTexture(descriptor: d) else { return nil }
        self.renderer = renderer
        self.target = target
    }

    func draw(_ frame: VideoFrame) {
        guard let commands = GPU.shared?.queue.makeCommandBuffer() else { return }
        let start = CACurrentMediaTime()
        renderer.draw(frame, to: target, enhance: true, commands: commands)
        commands.addCompletedHandler { [weak self] _ in self?.times.withLock { $0.append(CACurrentMediaTime() - start) } }
        commands.commit()
    }

    var summary: String {
        let sorted = times.withLock { $0.sorted() }
        guard !sorted.isEmpty else { return "nothing" }
        return String(format: "%.1f ms, 99 in 100 within %.1f, longest %.1f", sorted[sorted.count / 2] * 1000, sorted[sorted.count * 99 / 100] * 1000, sorted.last! * 1000)
    }
}
