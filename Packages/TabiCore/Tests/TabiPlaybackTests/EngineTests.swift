import Foundation
import Testing
@testable import TabiPlayback

/// The whole engine against a server that misbehaves. Bitrate of the
/// generated stream decides the pacing, so "real time" is what it says.
@Suite(.serialized) struct EngineTests {
    private static let quick: HTTPByteReader.Limits = {
        var l = HTTPByteReader.Limits()
        l.stall = 1.5
        l.openGiveUp = 2
        l.retry.delays = [0, 0.2, 0.4]
        l.retry.giveUpAfter = 4
        return l
    }()

    private func engine(_ url: URL, live: Bool = true, startAt: TimeInterval = 0) -> StreamEngine {
        StreamEngine(request: StreamRequest(url: url), isLive: live, startAt: startAt, network: Self.quick)
    }

    private func pace(_ body: Data, seconds: Double) -> Double { Double(body.count) / seconds }

    @Test func aLiveStreamStartsFastAndPlaysSmoothly() async throws {
        let body = try Fixtures.live(), rate = pace(body, seconds: 40)
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate, burst: Int(rate)) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(3) { $0.states.contains(.playing) })
        let started = try #require(w.time(of: .playing))
        #expect(started < 1.5, "took \(started) s to start")
        try await Task.sleep(for: .seconds(5))
        #expect(w.engine.stats.stalls == 0)
        #expect(w.frames.count > 135, "only \(w.frames.count) pictures in 5 s")
        #expect(w.engine.stats.framesLate <= 3)
        #expect(w.worstStepBack < 0.05)
    }

    @Test func droppedConnectionsGoUnnoticed() async throws {
        let body = try Fixtures.live(), rate = pace(body, seconds: 40)
        let began = ProcessInfo.processInfo.systemUptime
        // A live channel: whoever connects gets what is on now, plus a burst
        // of the last two seconds. Every connection dies after three.
        let server = try await FaultServer { _, _, _ in
            let now = Int((ProcessInfo.processInfo.systemUptime - began) * rate) / 188 * 188
            return .init(body: body, start: now, rate: rate, burst: Int(rate * 2), dropAfter: Int(rate * 5))
        }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(3) { $0.states.contains(.playing) })
        try await Task.sleep(for: .seconds(9))
        #expect(server.connections >= 3)
        #expect(!w.states.contains { if case .failed = $0 { true } else { false } })
        #expect(w.engine.stats.stalls <= 1)
        #expect(w.worstStepBack < 0.05)
        // The replayed two seconds must not be shown twice.
        let shown = w.frames.map(\.frame.pts)
        #expect(zip(shown, shown.dropFirst()).allSatisfy { $1 > $0 })
        #expect(w.frames.count > 220, "only \(w.frames.count) pictures in 9 s")
        #expect(server.mostOpen <= 1, "\(server.mostOpen) connections at once")
    }

    @Test func aSilentServerIsReplaced() async throws {
        let body = try Fixtures.live(), rate = pace(body, seconds: 40)
        let server = try await FaultServer { n, _, _ in
            .init(body: body, start: n == 1 ? 0 : Int(rate * 4) / 188 * 188, rate: rate, burst: Int(rate), stallAfter: n == 1 ? Int(rate * 3) : nil)
        }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(3) { $0.states.contains(.playing) })
        #expect(await w.wait(10) { $0.engine.position > 6 })
        #expect(server.connections == 2)
        #expect(w.states.last == .playing)
    }

    @Test func timestampsFromAnotherDayPlayOn() async throws {
        let body = try Fixtures.small() + Fixtures.later(), rate = pace(try Fixtures.small(), seconds: 5)
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate, burst: Int(rate * 2)) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(12) { $0.engine.position > 7 })
        #expect(w.engine.position < 20)
        #expect(w.worstStepBack < 0.05)
        #expect(w.engine.stats.stalls == 0)
    }

    @Test func aNewPictureSizeMidStreamKeepsPlaying() async throws {
        let small = try Fixtures.small(), large = try Fixtures.large()
        let body = small + large, rate = pace(small, seconds: 5) * 1.5
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate, burst: Int(rate)) }
        let w = Watcher(engine(server.url()))
        w.engine.setSettings(.init(enhance: false, targetHeight: 720))
        defer { w.stop() }
        #expect(await w.wait(12) { $0.frames.contains { $0.frame.width == 1280 } })
        #expect(w.frames.first?.frame.width == 640)
        #expect(!w.states.contains { if case .failed = $0 { true } else { false } })
    }

    @Test func aSlowNetworkStallsLessAndLess() async throws {
        let body = try Fixtures.live(), rate = pace(body, seconds: 40)
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate * 0.8, burst: Int(rate * 0.8)) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        try await Task.sleep(for: .seconds(12))
        let stalls = w.engine.stats.stalls
        #expect(stalls >= 1 && stalls <= 4, "\(stalls) stalls")
        #expect(w.engine.position > 6)
        #expect(server.connections == 1)
    }

    @Test(arguments: [(403, StreamError.denied(status: 403)), (404, .notFound)])
    func refusalsAreReportedAtOnce(status: Int, expected: StreamError) async throws {
        let server = try await FaultServer { _, _, _ in .init(status: status) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(2) { $0.states.last == .failed(expected) })
        #expect(server.connections == 1)
    }

    @Test func aBriefRefusalAfterADropIsRetried() async throws {
        let body = try Fixtures.live(), rate = pace(body, seconds: 40)
        // Providers still counting the old connection answer 403 for a bit.
        let server = try await FaultServer { n, _, _ in
            if n == 2 || n == 3 { return .init(status: 403) }
            return .init(body: body, start: n == 1 ? 0 : Int(rate * 4) / 188 * 188, rate: rate, burst: Int(rate * 2), dropAfter: n == 1 ? Int(rate * 4) : nil)
        }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(10) { $0.engine.position > 7 })
        #expect(server.connections == 4)
    }

    @Test func aDeadChannelFailsAfterItsBufferPlayed() async throws {
        let body = try Fixtures.live(), rate = pace(body, seconds: 40)
        let server = try await FaultServer { n, _, _ in
            n == 1 ? .init(body: body, rate: rate, burst: Int(rate * 3), dropAfter: Int(rate * 3)) : .init(status: 503)
        }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(12) { if case .failed = $0.states.last { true } else { false } })
        #expect(w.engine.position > 2.5)
        #expect(w.states.contains(.buffering(reconnecting: true)))
    }

    @Test func pausingHoldsThePosition() async throws {
        let body = try Fixtures.live(), rate = pace(body, seconds: 40)
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate, burst: Int(rate * 2)) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(4) { $0.engine.position > 1 })
        w.engine.setPaused(true)
        #expect(await w.wait(1) { $0.states.last == .paused })
        let held = w.engine.position
        try await Task.sleep(for: .seconds(2))
        #expect(abs(w.engine.position - held) < 0.05)
        #expect(w.engine.liveDelay > 2)
        w.engine.setPaused(false)
        #expect(await w.wait(2) { $0.engine.position > held + 0.5 })
        #expect(w.engine.stats.stalls == 0)
    }

    @Test func aMovieSeeksResumesAndEnds() async throws {
        let body = try Data(contentsOf: Fixtures.movie())
        let server = try await FaultServer { _, _, _ in .init(contentType: "video/mp4", body: body, sendsLength: true, acceptsRanges: true) }
        let w = Watcher(engine(server.url("/movie.mp4"), live: false, startAt: 12))
        defer { w.stop() }
        #expect(await w.wait(4) { $0.states.contains(.playing) })
        #expect(abs((w.engine.duration ?? 0) - 30) < 0.2)
        let first = try #require(w.frames.first?.frame.pts)
        #expect(first >= 11.95 && first < 12.2, "resumed at \(first)")
        w.engine.seek(to: 5)
        #expect(await w.wait(3) { $0.engine.position > 5.2 && $0.engine.position < 7 })
        w.engine.seek(to: 28.5)
        #expect(await w.wait(6) { $0.states.last == .ended })
        #expect(w.engine.position > 29.5)
    }

    @Test func aMovieSurvivesDroppedConnections() async throws {
        let body = try Data(contentsOf: Fixtures.movie())
        let server = try await FaultServer { _, _, _ in
            .init(contentType: "video/mp4", body: body, rate: 400_000, burst: 200_000, dropAfter: 300_000, sendsLength: true, acceptsRanges: true)
        }
        let w = Watcher(engine(server.url("/movie.mp4"), live: false))
        defer { w.stop() }
        #expect(await w.wait(15) { $0.engine.position > 6 })
        #expect(server.connections > 1)
    }

    @Test func broadcastVideoPlaysAtFieldRateWithItsRealShape() async throws {
        let body = try Data(contentsOf: Fixtures.broadcast())
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: Double(body.count) / 8, burst: body.count / 4) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(4) { $0.states.contains(.playing) })
        try await Task.sleep(for: .seconds(4))
        let stats = w.engine.stats
        #expect(stats.isInterlaced && !stats.isHardware)
        #expect(stats.framesShown > 200, "\(stats.framesShown) pictures in 4 s")
        #expect(stats.framesLate <= 6)
        #expect(abs((w.frames.last?.frame.displayAspect ?? 0) - 16.0 / 9) < 0.01)
    }
}

@MainActor @Suite(.serialized) struct PlayerTests {
    @Test func changingChannelNeverOpensTwoConnections() async throws {
        let body = try Fixtures.live(), rate = Double(body.count) / 40
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate, burst: Int(rate * 2)) }
        let player = Player()
        player.setVolume(0, muted: true)
        for i in 0 ..< 6 {
            player.play(.init(StreamRequest(url: server.url("/\(i)"))))
            try await Task.sleep(for: .milliseconds([400, 30, 700, 5, 250, 900][i]))
        }
        #expect(server.mostOpen <= 1, "\(server.mostOpen) connections at once")
        let deadline = Date(timeIntervalSinceNow: 4)
        while player.state != .playing, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(player.state == .playing)
        await player.shutDown()
        try await Task.sleep(for: .milliseconds(200))
        #expect(server.openNow == 0)
        #expect(player.state == .idle)
    }

    @Test func aWebPageIsNotAStream() async throws {
        let server = try await FaultServer { _, _, _ in .init(contentType: "text/html", body: Data("<html><body>no</body></html>".utf8), sendsLength: true) }
        let player = Player()
        player.play(.init(StreamRequest(url: server.url())))
        let deadline = Date(timeIntervalSinceNow: 3)
        while player.state == .opening, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(player.state == .failed(.notAStream))
        await player.shutDown()
    }

    @Test func hlsPlaysThroughAVPlayerWithPictures() async throws {
        let playlist = try Fixtures.make("hls.m3u8", ["-i", Fixtures.make("hls-source.ts", ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine", "-t", "12", "-c:v", "libx264", "-preset", "ultrafast", "-g", "60", "-pix_fmt", "yuv420p", "-c:a", "aac", "-f", "mpegts"]).path,
            "-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_list_size", "0", "-hls_segment_filename", Fixtures.directory.appending(path: "seg%d.ts").path])
        let list = try Data(contentsOf: playlist), folder = Fixtures.directory
        let server = try await FaultServer { _, path, _ in
            if path.hasSuffix(".m3u8") { return .init(contentType: "application/vnd.apple.mpegurl", body: list, sendsLength: true) }
            return .init(body: (try? Data(contentsOf: folder.appending(path: String(path.dropFirst())))) ?? Data(), sendsLength: true)
        }
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url("/hls.m3u8")), kind: .recording))
        let deadline = Date(timeIntervalSinceNow: 8)
        while player.stats.framesShown < 20, Date() < deadline {
            _ = player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004)
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(player.stats.engine == "AVPlayer")
        #expect(player.stats.framesShown >= 20)
        #expect(player.state == .playing)
        await player.shutDown()
    }
}
