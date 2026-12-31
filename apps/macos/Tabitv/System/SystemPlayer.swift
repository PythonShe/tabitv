import AppKit
import NowPlaying
import TabiPlayback

/// Media keys, headphones and the Now Playing item of the system.
@MainActor
final class SystemPlayer {
    private let session: Session
    let item: Item
    private let link: MediaSession<Item>

    init(session: Session) {
        self.session = session
        item = Item()
        link = MediaSession(item)
        session.observe(self) { [weak self] event in
            switch event { case .now, .programme, .state: self?.update(); default: break }
        }
    }

    /// What the system reads. It follows changes by itself.
    @Observable @MainActor
    final class Item: MediaSessionRepresentable {
        nonisolated let id = "player"
        fileprivate(set) var content: (any MediaContentRepresentable)?
        fileprivate(set) var playbackSnapshot: MediaPlaybackSnapshot?
        fileprivate(set) var commands: [MediaCommand] = []
    }

    private struct Buttons: Equatable { var canPlay = false, canSeek = false, canStep = false }
    private var buttons = Buttons()

    private func update() {
        let now = session.now
        let wanted = Buttons(canPlay: now != nil, canSeek: now != nil && session.canSeek, canStep: now?.channel != nil)
        if wanted != buttons || item.commands.isEmpty {
            buttons = wanted
            item.commands = commands(wanted)
        }
        guard let now else {
            item.content = nil
            item.playbackSnapshot = MediaPlaybackSnapshot(state: .stopped)
            return
        }
        item.content = content(of: now)
        item.playbackSnapshot = snapshot
        if !link.isApplicationPrimary { Task { try? await link.requestToBecomeApplicationPrimary() } }
    }

    private var snapshot: MediaPlaybackSnapshot {
        let state: MediaPlaybackSnapshot.PlaybackState = switch session.state {
        case .playing: .playing()
        case .opening, .buffering: session.isPaused ? .paused : .buffering
        case .idle, .ended, .failed: .stopped
        case .paused: .paused
        }
        return MediaPlaybackSnapshot(state: state, elapsedTime: session.duration == nil ? nil : session.position, timestamp: .now)
    }

    private func content(of now: Session.Now) -> any MediaContentRepresentable {
        let duration: MediaDuration? = now.isLive ? .live : session.duration.map { .finite($0) }
        switch now {
        case .channel(let c):
            let programme = session.programme
            return GenericContent(id: "channel \(c.id) \(programme?.start.timeIntervalSince1970 ?? 0)", title: programme?.title ?? c.name, subtitle: programme == nil ? nil : c.name,
                                  type: c.isRadio ? .audio : .video, duration: duration, artwork: artwork(c.logo))
        case .recording(let c, let p):
            return GenericContent(id: "recording \(c.id) \(p.start.timeIntervalSince1970)", title: p.title, subtitle: c.name, type: c.isRadio ? .audio : .video, duration: duration, artwork: artwork(c.logo))
        case .movie(let m):
            return MovieContent(id: "movie \(m.id)", title: m.name, duration: duration, artwork: artwork(m.poster))
        case .episode(let e, let s):
            return TVShowContent(id: "episode \(e.id)", episodeTitle: e.title, showName: s.name, duration: duration, artwork: artwork(s.poster))
        }
    }

    private func commands(_ can: Buttons) -> [MediaCommand] {
        struct Refused: Error {}
        // The system shows a refused command as not done.
        func run(_ allowed: Bool, _ body: @escaping @MainActor (Session) -> Void) async throws {
            guard allowed else { throw Refused() }
            body(session)
        }
        return [
            .play { try await run(can.canPlay) { $0.setPaused(false) } }.enabled(can.canPlay),
            .pause { try await run(can.canPlay) { $0.setPaused(true) } }.enabled(can.canPlay),
            .togglePlayPause { try await run(can.canPlay) { $0.togglePause() } }.enabled(can.canPlay),
            .next { try await run(can.canStep) { $0.step(1) } }.enabled(can.canStep),
            .previous { try await run(can.canStep) { $0.step(-1) } }.enabled(can.canStep),
            .skipForward { by in try await run(can.canSeek) { $0.skip(by) } }.enabled(can.canSeek),
            .skipBackward { by in try await run(can.canSeek) { $0.skip(-by) } }.enabled(can.canSeek),
            .seekToPosition { to in try await run(can.canSeek) { $0.seek(to: to) } }.enabled(can.canSeek),
        ]
    }

    private func artwork(_ address: String?) -> NowPlaying.Artwork? {
        guard let address, !address.isEmpty else { return nil }
        return NowPlaying.Artwork(id: address) { size in
            let pixels = Int(max(size.width, size.height).rounded(.up))
            guard let picture = await Artwork.shared.image(address, pixels: min(max(pixels, 64), 1024)),
                  let square = Self.square(picture) else { throw ArtworkRepresentation.ArtworkRepresentationError.noRepresentationAvailable }
            return try ArtworkRepresentation(cgImage: square)
        }
    }

    /// Logos are wide and clear; the system wants a square, and shows it on
    /// any colour.
    nonisolated static func square(_ picture: Picture) -> CGImage? {
        let image = picture.image, side = max(image.width, image.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setFillColor(gray: picture.vanishesOnLight ? 0.12 : 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.draw(image, in: CGRect(x: (side - image.width) / 2, y: (side - image.height) / 2, width: image.width, height: image.height))
        return context.makeImage()
    }
}
