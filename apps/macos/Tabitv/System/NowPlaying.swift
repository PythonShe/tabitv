import AppKit
import MediaPlayer
import TabiPlayback

/// Media keys, headphones and the Now Playing item of the system.
@MainActor
final class NowPlaying {
    private let session: Session

    init(session: Session) {
        self.session = session
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ body: @escaping @MainActor (MPRemoteCommandEvent) -> Bool) {
            command.addTarget { event in
                nonisolated(unsafe) let event = event
                return MainActor.assumeIsolated { body(event) } ? .success : .commandFailed
            }
        }
        on(center.playCommand) { _ in if session.player.isPausedByUser { session.togglePause() }; return session.now != nil }
        on(center.pauseCommand) { _ in if !session.player.isPausedByUser { session.togglePause() }; return session.now != nil }
        on(center.togglePlayPauseCommand) { _ in session.togglePause(); return session.now != nil }
        on(center.nextTrackCommand) { _ in session.step(1); return true }
        on(center.previousTrackCommand) { _ in session.step(-1); return true }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        on(center.skipForwardCommand) { _ in session.skip(10); return session.canSeek }
        on(center.skipBackwardCommand) { _ in session.skip(-10); return session.canSeek }
        on(center.changePlaybackPositionCommand) { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return false }
            session.seek(to: event.positionTime)
            return session.canSeek
        }
        session.observe(self) { [weak self] event in
            switch event { case .now, .programme, .state: self?.update(); default: break }
        }
    }

    private func update() {
        let info = MPNowPlayingInfoCenter.default(), commands = MPRemoteCommandCenter.shared()
        guard let now = session.now else {
            info.nowPlayingInfo = nil
            info.playbackState = .stopped
            return
        }
        for command in [commands.skipForwardCommand, commands.skipBackwardCommand, commands.changePlaybackPositionCommand] as [MPRemoteCommand] { command.isEnabled = session.canSeek }
        for command in [commands.nextTrackCommand, commands.previousTrackCommand] { command.isEnabled = now.channel != nil }
        var fields: [String: Any] = [MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue, MPNowPlayingInfoPropertyIsLiveStream: now.isLive]
        switch now {
        case .channel(let c): fields[MPMediaItemPropertyTitle] = session.programme?.title ?? c.name; fields[MPMediaItemPropertyArtist] = c.name
        case .recording(let c, let p): fields[MPMediaItemPropertyTitle] = p.title; fields[MPMediaItemPropertyArtist] = c.name
        case .movie(let m): fields[MPMediaItemPropertyTitle] = m.name
        case .episode(let e, let s): fields[MPMediaItemPropertyTitle] = e.title; fields[MPMediaItemPropertyArtist] = s.name
        }
        if let duration = session.duration {
            fields[MPMediaItemPropertyPlaybackDuration] = duration
            fields[MPNowPlayingInfoPropertyElapsedPlaybackTime] = session.position
        }
        let isPlaying = session.player.state == .playing
        fields[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        info.nowPlayingInfo = fields
        info.playbackState = isPlaying ? .playing : .paused
    }
}
