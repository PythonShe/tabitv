import Foundation
@testable import TabiPlayback

/// Plays through an engine and writes down everything that happens.
final class Watcher: @unchecked Sendable {
    let engine: any PlaybackEngine
    private let lock = NSLock()
    private var _states: [(TimeInterval, PlaybackState)] = []
    private var _frames: [(shown: TimeInterval, frame: VideoFrame)] = []
    private var _positions: [TimeInterval] = []
    private var _tracks = TrackSelection()
    private let begin = ProcessInfo.processInfo.systemUptime
    private var running = true

    var states: [PlaybackState] { lock.withLock { _states.map(\.1) } }
    var frames: [(shown: TimeInterval, frame: VideoFrame)] { lock.withLock { _frames } }
    var positions: [TimeInterval] { lock.withLock { _positions } }
    var tracks: TrackSelection { lock.withLock { _tracks } }
    func time(of state: PlaybackState) -> TimeInterval? { lock.withLock { _states.first { $0.1 == state }?.0 } }

    init(_ engine: any PlaybackEngine) {
        self.engine = engine
        engine.setVolume(0, muted: true)
        engine.start { [weak self] event in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime - begin
            lock.withLock {
                switch event {
                case .state(let state): self._states.append((now, state))
                case .tracks(let tracks): self._tracks = tracks
                case .aspect, .pictureLost, .endedEarly: break
                }
            }
        }
        let thread = Thread { [weak self] in
            while let self, lock.withLock({ self.running }) {
                let host = CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9
                let frame = self.engine.nextFrame(hostTime: host, halfRefresh: 0.004)
                let position = self.engine.position
                lock.withLock {
                    if let frame { self._frames.append((host, frame)) }
                    self._positions.append(position)
                }
                Thread.sleep(forTimeInterval: 0.008)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Waits until `condition` holds; false after `timeout`.
    func wait(_ timeout: TimeInterval, until condition: (Watcher) -> Bool) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if condition(self) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition(self)
    }

    func stop() {
        lock.withLock { running = false }
        engine.stop()
    }

    /// The longest the clock ever moved backwards.
    var worstStepBack: TimeInterval {
        let p = positions
        return zip(p, p.dropFirst()).map { $0 - $1 }.max() ?? 0
    }
}
