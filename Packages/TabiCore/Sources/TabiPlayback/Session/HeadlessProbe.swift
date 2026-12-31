import Foundation

/// Plays a source without a window, pulling pictures at 120 Hz the way a
/// display would. For the command line tool and tests.
public enum HeadlessProbe {
    @MainActor
    public static func run(_ item: Player.Item, seconds: TimeInterval, log: @escaping (String) -> Void) async {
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
        player.play(item)
        var captions = 0, version = 0, ticks = 0
        while ProcessInfo.processInfo.systemUptime - begin < seconds {
            try? await Task.sleep(for: .milliseconds(8))
            guard let source = player.frameSource else { continue }
            let host = CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9
            _ = source.nextFrame(hostTime: host, halfRefresh: 0.004)
            let current = source.overlays(hostTime: host, pictureSize: CGSize(width: 1920, height: 1080))
            if current.version != version, current.version != 0 { captions += 1 }
            version = current.version
            ticks += 1
            if ticks % 250 == 0 {
                let s = player.stats
                log("\(stamp()) \(s.engine) t=\(String(format: "%.2f", player.position)) buf=\(String(format: "%.2f", s.buffered)) delay=\(String(format: "%.1f", player.liveDelay)) \(s.width)x\(s.height) hw=\(s.isHardware) i=\(s.isInterlaced) film=\(s.isFilm) \(s.stages) shown=\(s.framesShown) late=\(s.framesLate) stalls=\(s.stalls) rate=\(s.rate) \(Int(s.bitrate / 1000))kbps captions=\(captions)")
            }
        }
        await player.shutDown()
    }
}
