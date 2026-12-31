import CoreVideo
import Foundation
import Synchronization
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

    @Test func hdrPicturesSayWhatTheyWereMasteredFor() async throws {
        let body = try Data(contentsOf: Fixtures.make("hdr10.ts", [
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-t", "5", "-c:v", "libx265", "-preset", "ultrafast", "-pix_fmt", "yuv420p10le", "-x265-params",
            "log-level=none:keyint=15:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(40000000,50):max-cll=3000,400",
            "-f", "mpegts"]))
        let server = try await FaultServer { _, _, _ in .init(body: body) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(5) { !$0.frames.isEmpty })
        let picture = try #require(w.frames.first?.frame)
        #expect(picture.color.transfer == .pq)
        let mastering = CVBufferCopyAttachment(picture.pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey, nil) as? Data
        let light = CVBufferCopyAttachment(picture.pixelBuffer, kCVImageBufferContentLightLevelInfoKey, nil) as? Data
        func number(_ d: Data?, _ at: Int, _ size: Int) -> Int? { d.map { $0.dropFirst(at).prefix(size).reduce(0) { $0 << 8 | Int($1) } } }
        #expect(mastering?.count == 24 && number(mastering, 0, 2) == 13250 && number(mastering, 8, 2) == 34000)
        #expect(number(mastering, 16, 4) == 40_000_000 && number(mastering, 20, 4) == 50)
        #expect(light?.count == 4 && number(light, 0, 2) == 3000 && number(light, 2, 2) == 400)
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
        #expect(w.engine.liveDelay > 1)
        w.engine.setPaused(false)
        #expect(await w.wait(2) { $0.engine.position > held + 0.5 })
        #expect(w.engine.stats.stalls == 0)
    }

    @Test(arguments: [false, true]) func aMovieSeeksResumesAndEnds(serverIsQuiet: Bool) async throws {
        let body = try Data(contentsOf: Fixtures.movie())
        let server = try await FaultServer { _, _, _ in .init(contentType: "video/mp4", body: body, sendsLength: true, acceptsRanges: true, hidesRanges: serverIsQuiet) }
        let w = Watcher(engine(server.url("/movie.mp4"), live: false, startAt: 12))
        defer { w.stop() }
        #expect(await w.wait(4) { $0.states.contains(.playing) && !$0.frames.isEmpty })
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

/// What the first review of the engine found by reading.
@Suite(.serialized) struct EngineRegressionTests {
    private func engine(_ url: URL, live: Bool = true, startAt: TimeInterval = 0, limits: StreamEngine.Limits = .init()) -> StreamEngine {
        var network = HTTPByteReader.Limits()
        network.stall = 1.5
        network.retry.delays = [0, 0.2, 0.4]
        network.retry.giveUpAfter = 4
        return StreamEngine(request: StreamRequest(url: url), isLive: live, startAt: startAt, limits: limits, network: network)
    }

    /// The language nobody listens to used to fill the buffer after a seek.
    @Test func aSecondLanguageDoesNotStallAResumedMovie() async throws {
        var limits = StreamEngine.Limits()
        limits.bufferBytes = 1_500_000
        limits.bufferSeconds = 4
        let w = Watcher(engine(try Fixtures.bilingualMovie(), live: false, startAt: 3, limits: limits))
        defer { w.stop() }
        #expect(await w.wait(20) { $0.engine.position > 15 })
        #expect(w.engine.stats.stalls == 0)
        #expect(w.tracks.tracks.filter { $0.kind == .audio }.count == 2)
    }

    @Test func radioPlaysWithoutWaitingForAPicture() async throws {
        let body = try Fixtures.radio(), rate = Double(body.count) / 20
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate, burst: Int(rate * 2)) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(3) { $0.states.contains(.playing) })
        #expect(await w.wait(6) { $0.engine.position > 3 })
        #expect(w.engine.stats.stalls == 0)
    }

    @Test func aPictureThatComesLateIsShownAtOnce() async throws {
        let body = try Fixtures.latePicture()
        let sound = 8 * 17_500.0
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: Double(body.count) / 22 * 1.1, burst: Int(sound * 0.8)) }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(4) { $0.states.contains(.playing) })
        #expect(w.engine.position < 6)
        #expect(await w.wait(4) { !$0.frames.isEmpty && $0.engine.position > 8 })
        // From there on it plays like any other channel.
        #expect(await w.wait(5) { $0.engine.position > 11 })
        #expect(w.states.last == .playing)
    }

    @Test func aHiddenWindowStillPlaysAndThePictureReturnsInSync() async throws {
        let body = try Fixtures.live(), rate = Double(body.count) / 40
        let server = try await FaultServer { _, _, _ in .init(body: body, rate: rate, burst: Int(rate * 5)) }
        let e = engine(server.url())
        e.setVisible(false)
        let w = Watcher(e)
        defer { w.stop() }
        #expect(await w.wait(3) { $0.states.contains(.playing) })
        try await Task.sleep(for: .seconds(2))
        #expect(w.frames.isEmpty)
        e.setVisible(true)
        #expect(await w.wait(1) { !$0.frames.isEmpty })
        let first = try #require(w.frames.first?.frame.pts)
        #expect(abs(first - w.engine.position) < 0.7, "picture at \(first), sound at \(w.engine.position)")
    }

    /// With a length and without: neither may make a live playlist a movie.
    @Test(arguments: [true, false]) func liveHLSPlaysThroughOurOwnEngine(sendsLength: Bool) async throws {
        let segments = try Fixtures.segments()
        let began = ProcessInfo.processInfo.systemUptime
        let server = try await FaultServer { _, path, _ in
            if path.hasSuffix(".ts") { return .init(body: segments[Int(path.dropFirst().dropLast(3))! % segments.count], sendsLength: true) }
            let first = Int((ProcessInfo.processInfo.systemUptime - began) / 2)
            let list = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:3\n#EXT-X-MEDIA-SEQUENCE:\(first)\n"
                + (first ..< first + 4).map { "#EXTINF:2.0,\n/\($0).ts\n" }.joined()
            return .init(contentType: "application/vnd.apple.mpegurl", body: Data(list.utf8), sendsLength: sendsLength)
        }
        let w = Watcher(engine(server.url("/live.m3u8")))
        defer { w.stop() }
        #expect(await w.wait(5) { $0.states.contains(.playing) })
        #expect(w.engine.isLive)
        #expect(w.engine.duration == nil)
        #expect(await w.wait(14) { $0.engine.position > 9 })
        // Where a playlist begins is no delay of ours.
        #expect(w.engine.liveDelay < 3)
        #expect(!w.states.contains { if case .failed = $0 { true } else { false } })
    }

    /// Longer than FFmpeg waits for a playlist, and the engine has to find
    /// its way back to the newest segments.
    @Test func liveHLSSurvivesAnOutage() async throws {
        let segments = try Fixtures.segments()
        let began = ProcessInfo.processInfo.systemUptime
        let server = try await FaultServer { _, path, _ in
            let time = ProcessInfo.processInfo.systemUptime - began
            if (4 ..< 18).contains(time) { return .init(status: 503) }
            if path.hasSuffix(".ts") { return .init(body: segments[Int(path.dropFirst().dropLast(3))! % segments.count], sendsLength: true) }
            let first = Int(time / 2)
            let list = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:3\n#EXT-X-MEDIA-SEQUENCE:\(first)\n"
                + (first ..< first + 4).map { "#EXTINF:2.0,\n/\($0).ts\n" }.joined()
            return .init(contentType: "application/vnd.apple.mpegurl", body: Data(list.utf8), sendsLength: true)
        }
        let w = Watcher(engine(server.url("/live.m3u8")))
        defer { w.stop() }
        #expect(await w.wait(4) { $0.states.contains(.playing) })
        #expect(await w.wait(20) { $0.states.contains(.buffering(reconnecting: true)) })
        #expect(await w.wait(16) { $0.states.last == .playing })
        #expect(!w.states.contains { if case .failed = $0 { true } else { false } })
        let time = w.engine.position
        #expect(await w.wait(6) { $0.engine.position > time + 3 })
    }

    /// The source behind it died, and the server goes on with what it has.
    @Test func aFrozenPlaylistIsNotAskedForForEver() async throws {
        let segments = try Fixtures.segments()
        let list = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:3\n#EXT-X-MEDIA-SEQUENCE:0\n" + (0 ..< 3).map { "#EXTINF:2.0,\n/\($0).ts\n" }.joined()
        let server = try await FaultServer { _, path, _ in
            if path.hasSuffix(".ts") { return .init(body: segments[Int(path.dropFirst().dropLast(3))! % segments.count], sendsLength: true) }
            return .init(contentType: "application/vnd.apple.mpegurl", body: Data(list.utf8), sendsLength: true)
        }
        var limits = StreamEngine.Limits()
        limits.playlistPatience = 6
        let w = Watcher(engine(server.url("/live.m3u8"), limits: limits))
        defer { w.stop() }
        #expect(await w.wait(4) { $0.states.contains(.playing) })
        #expect(await w.wait(15) { $0.states.last == .failed(.ended) })
        // Asking again did not play the same thing again.
        #expect(w.engine.position < 7)
    }

    /// The list is still there and what it lists is not.
    @Test func aPlaylistWithoutItsSegmentsIsGivenUp() async throws {
        let list = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:0\n" + (0 ..< 3).map { "#EXTINF:4.0,\n/\($0).ts\n" }.joined()
        let server = try await FaultServer { _, path, _ in
            path.hasSuffix(".ts") ? .init(status: 404) : .init(contentType: "application/vnd.apple.mpegurl", body: Data(list.utf8), sendsLength: true)
        }
        var limits = StreamEngine.Limits()
        limits.playlistPatience = 6
        let w = Watcher(engine(server.url("/live.m3u8"), limits: limits))
        defer { w.stop() }
        #expect(await w.wait(15) { if case .failed = $0.states.last { true } else { false } })
    }

    /// Its next segment comes later than a dead playlist is given.
    @Test func longSegmentsAreNotTakenForADeadPlaylist() async throws {
        let whole = try Fixtures.live(), cut = whole.count / 188 / 5 * 188
        let began = ProcessInfo.processInfo.systemUptime, lists = NSLock()
        nonisolated(unsafe) var firsts = 0
        let server = try await FaultServer { _, path, _ in
            if path.hasSuffix(".ts") {
                let i = Int(path.dropFirst().dropLast(3))!
                if i == 0 { lists.withLock { firsts += 1 } }
                return .init(body: whole.dropFirst(i * cut).prefix(cut), sendsLength: true)
            }
            let count = min(5, 1 + Int((ProcessInfo.processInfo.systemUptime - began) / 7))
            let list = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:8\n#EXT-X-MEDIA-SEQUENCE:0\n" + (0 ..< count).map { "#EXTINF:8.0,\n/\($0).ts\n" }.joined()
            return .init(contentType: "application/vnd.apple.mpegurl", body: Data(list.utf8), sendsLength: true)
        }
        var limits = StreamEngine.Limits()
        limits.playlistPatience = 6
        let w = Watcher(engine(server.url("/live.m3u8"), limits: limits))
        defer { w.stop() }
        #expect(await w.wait(22) { $0.engine.position > 15 })
        #expect(lists.withLock { firsts } == 1)
    }

    /// Asleep, the Mac loses its connections without being told. Waiting for
    /// silence to be noticed would leave a frozen picture.
    @Test func wakingReplacesADeadConnection() async throws {
        let body = try Fixtures.live(), rate = Double(body.count) / 40
        let server = try await FaultServer { n, _, _ in
            .init(body: body, start: n == 1 ? 0 : Int(rate * 4) / 188 * 188, rate: rate, burst: Int(rate * 2), stallAfter: n == 1 ? Int(rate * 4) : nil)
        }
        var network = HTTPByteReader.Limits()
        network.stall = 30
        let w = Watcher(StreamEngine(request: StreamRequest(url: server.url()), isLive: true, network: network))
        defer { w.stop() }
        #expect(await w.wait(8) { $0.states.contains(.buffering(reconnecting: false)) || $0.engine.position > 3 })
        #expect(server.connections == 1)
        w.engine.networkCameBack()
        #expect(await w.wait(4) { _ in server.connections == 2 })
        let time = w.engine.position
        #expect(await w.wait(6) { $0.engine.position > time + 3 && $0.states.last == .playing })
    }

    /// FFmpeg used to close our reader as if it were its own.
    @Test func headersWithoutABodyDoNoHarm() async throws {
        let server = try await FaultServer { _, _, _ in .init(contentType: "application/vnd.apple.mpegurl", body: Data(count: 4000), dropAfter: 0, sendsLength: true) }
        for _ in 0 ..< 5 {
            let w = Watcher(engine(server.url("/live.m3u8")))
            defer { w.stop() }
            #expect(await w.wait(8) { if case .failed = $0.states.last { true } else { false } })
        }
    }

    /// Some servers put file headers on endless streams.
    @Test func aChannelThatLooksLikeAFileReconnectsAsAChannel() async throws {
        let body = try Fixtures.live(), rate = Double(body.count) / 40
        let server = try await FaultServer { n, _, headers in
            #expect(headers["range"] == nil)
            return .init(body: body, start: n == 1 ? 0 : Int(rate * 4) / 188 * 188, rate: rate, burst: Int(rate * 2),
                         dropAfter: n == 1 ? Int(rate * 4) : nil, sendsLength: true, acceptsRanges: true, ignoresRanges: true)
        }
        let w = Watcher(engine(server.url()))
        defer { w.stop() }
        #expect(await w.wait(10) { $0.engine.position > 7 })
        #expect(w.engine.isLive)
        #expect(server.connections == 2)
    }

    /// Two fields come out of one picture; a seek between them used to leave
    /// the second one at the head of the queue.
    @Test func seekingBackInInterlacedVideoShowsTheNewPosition() async throws {
        let w = Watcher(engine(try Fixtures.broadcast(), live: false))
        defer { w.stop() }
        #expect(await w.wait(5) { $0.engine.position > 4 })
        for target in [1.0, 3, 0.5, 2.5, 0] {
            w.engine.seek(to: target)
            let ok = await w.wait(3) { w in w.frames.last.map { $0.frame.pts >= target && $0.frame.pts < target + 1 && w.engine.position > target + 0.3 } ?? false }
            #expect(ok, "stuck at \(w.frames.last?.frame.pts ?? -1) after a seek to \(target)")
        }
    }

    /// The network is gone for good but a buffered movie can still be moved
    /// in, once the server is back.
    @Test func seekingAfterAFailedReadRecovers() async throws {
        let body = try Data(contentsOf: Fixtures.movie())
        let server = try await FaultServer { n, _, _ in
            n == 2 ? .init(status: 404)
                : .init(contentType: "video/mp4", body: body, rate: 600_000, burst: 700_000, dropAfter: n == 1 ? 900_000 : nil, sendsLength: true, acceptsRanges: true)
        }
        var network = HTTPByteReader.Limits()
        network.retry.delays = [0]
        network.retry.giveUpAfter = 0
        let w = Watcher(StreamEngine(request: StreamRequest(url: server.url("/movie.mp4")), isLive: false, network: network))
        defer { w.stop() }
        // The first connection drops, the retry fails, and what is buffered
        // still plays.
        #expect(await w.wait(5) { _ in server.connections == 2 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(w.states.last == .playing)
        w.engine.seek(to: 20)
        #expect(await w.wait(6) { $0.engine.position > 20.5 && $0.states.last == .playing })
    }
}

@MainActor @Suite(.serialized) struct PlayerTests {
    /// The connection being opened is closed too, also when our own engine
    /// opens it.
    @Test func leavingASlowChannelClosesItsConnection() async throws {
        let body = try Fixtures.live(), rate = Double(body.count) / 40
        let server = try await FaultServer { _, path, _ in .init(body: body, rate: rate, burst: Int(rate * 2), delay: path == "/slow" ? 2 : 0) }
        let slow = StreamEngine(request: StreamRequest(url: server.url("/slow")), isLive: true)
        slow.start { _ in }
        try await Task.sleep(for: .milliseconds(300))
        slow.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.openNow == 0)
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url("/slow"))))
        try await Task.sleep(for: .milliseconds(300))
        player.play(.init(StreamRequest(url: server.url("/fast"))))
        let deadline = Date(timeIntervalSinceNow: 3)
        while player.state != .playing, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(player.state == .playing)
        #expect(server.mostOpen == 1)
        #expect(server.openNow == 1)
        await player.shutDown()
    }

    @Test func aProviderStillCountingTheLastConnectionIsAskedAgain() async throws {
        let body = try Fixtures.live(), rate = Double(body.count) / 40
        let server = try await FaultServer { n, _, _ in n == 2 ? .init(status: 403) : .init(body: body, rate: rate, burst: Int(rate * 2)) }
        let player = Player()
        player.setVolume(0, muted: true)
        for path in ["/a", "/b"] {
            player.play(.init(StreamRequest(url: server.url(path))))
            let deadline = Date(timeIntervalSinceNow: 4)
            while player.state != .playing, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(player.state == .playing)
        }
        #expect(server.connections == 3)
        await player.shutDown()
    }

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

    /// A master playlist with the broadcast next to a converted version.
    private func twoVersions(broadcastWorks: Bool) async throws -> FaultServer {
        let folder = Fixtures.directory
        let hls = ["-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_list_size", "0", "-hls_segment_filename"]
        let original = try Data(contentsOf: Fixtures.make("bs.m3u8", ["-i", Fixtures.broadcast().path] + hls + [folder.appending(path: "bs%d.ts").path]))
        let converted = try Data(contentsOf: Fixtures.make("cv.m3u8", ["-i", Fixtures.make("live.ts", Fixtures.ts(seconds: 40)).path] + hls + [folder.appending(path: "cv%d.ts").path]))
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,CODECS=\"avc1.42c01e,mp4a.40.2\",RESOLUTION=640x360\ncv.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=20000000,CODECS=\"mp2v.61,mp4a.40.2\",RESOLUTION=1440x1080\nbs.m3u8\n".utf8)
        return try await FaultServer { _, path, _ in
            let type = "application/vnd.apple.mpegurl"
            if path.contains("/bs"), !broadcastWorks { return .init(status: 404) }
            return switch path {
            case "/master.m3u8": .init(contentType: type, body: master, sendsLength: true)
            case "/bs.m3u8": .init(contentType: type, body: original, sendsLength: true)
            case "/cv.m3u8": .init(contentType: type, body: converted, sendsLength: true)
            default: .init(body: (try? Data(contentsOf: folder.appending(path: String(path.dropFirst())))) ?? Data(), sendsLength: true)
            }
        }
    }

    @Test(arguments: [true, false]) func aBroadcastBesideAConvertedVersionComesFirst(works: Bool) async throws {
        let server = try await twoVersions(broadcastWorks: works)
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url("/master.m3u8")), kind: .recording))
        let deadline = Date(timeIntervalSinceNow: 12)
        while player.stats.framesShown < 20 || player.state != .playing, Date() < deadline {
            _ = player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004)
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(player.state == .playing)
        #expect(player.stats.engine == (works ? "FFmpeg" : "AVPlayer"))
        #expect(player.stats.height == (works ? 1080 : 360))
        await player.shutDown()
    }

    /// Channels offer their sound alone for bad moments. AVPlayer takes it
    /// when requests fail, and keeps it long after they work again.
    /// To a film the same looks like its end. The server may be gone for some
    /// seconds more, or for good.
    /// Or only the picture keeps failing, and the sound does not.
    @Test(arguments: [(true, 0.0, false), (true, 8, true), (false, 0, false), (false, 5, false), (false, .infinity, false)])
    func thePictureComesBackAfterTheNetworkDoes(isLive: Bool, outage: TimeInterval, onlyPicture: Bool) async throws {
        let folder = Fixtures.directory, type = "application/vnd.apple.mpegurl"
        let hls = ["-f", "hls", "-hls_time", "2", "-hls_list_size", "0", "-hls_segment_filename"]
        let source = try Fixtures.make("live.ts", Fixtures.ts(seconds: 40)).path
        let video = try Data(contentsOf: Fixtures.make("pv.m3u8", ["-i", source, "-c", "copy"] + hls + [folder.appending(path: "pv%d.ts").path]))
        let sound = try Data(contentsOf: Fixtures.make("ps.m3u8", ["-i", source, "-vn", "-c", "copy"] + hls + [folder.appending(path: "ps%d.ts").path]))
        let master = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,CODECS=\"avc1.42c01e,mp4a.40.2\",RESOLUTION=640x360\npv.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=200000,CODECS=\"mp4a.40.2\"\nps.m3u8\n".utf8)
        let tookSound = Mutex(Date?.none), begin = Date()
        // Two seconds a segment, three behind the newest to start with.
        @Sendable func list(_ all: Data) -> Data {
            guard isLive else { return all }
            let segments = String(decoding: all, as: UTF8.self).components(separatedBy: "#EXTINF:").dropFirst().map { "#EXTINF:" + $0.replacing("#EXT-X-ENDLIST", with: "") }
            let first = min(segments.count - 5, Int(-begin.timeIntervalSinceNow / 2))
            return Data(("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:3\n#EXT-X-MEDIA-SEQUENCE:\(first)\n" + segments[first ..< first + 5].joined()).utf8)
        }
        let lostAt = Mutex(Date?.none)
        let server = try await FaultServer { _, path, _ in
            if let lost = lostAt.withLock({ $0 }), -lost.timeIntervalSinceNow < outage, !onlyPicture || path.hasPrefix("/pv") && path.hasSuffix(".ts") { return .init(status: 503) }
            switch path {
            case "/master.m3u8": return .init(contentType: type, body: master, sendsLength: true)
            case "/pv.m3u8": return .init(contentType: type, body: list(video), sendsLength: true)
            case "/ps.m3u8": return .init(contentType: type, body: list(sound), sendsLength: true)
            default:
                let index = Int(path.dropFirst(3).dropLast(3)) ?? 0
                if path.hasPrefix("/ps"), index > 5 { tookSound.withLock { $0 = $0 ?? .now } }
                if path.hasPrefix("/pv"), index > 4, tookSound.withLock({ $0 }) == nil { return .init(status: 503) }
                return .init(body: (try? Data(contentsOf: folder.appending(path: String(path.dropFirst())))) ?? Data(), sendsLength: true)
            }
        }
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url("/master.m3u8")), kind: isLive ? .live : .recording))
        let deadline = Date(timeIntervalSinceNow: 38)
        // The picture is lost at 10 seconds.
        var isLost = false, failures = 0, seen: [TimeInterval] = []
        player.onEvent = {
            if case .state(.buffering(reconnecting: true)) = $0 { isLost = true; lostAt.withLock { $0 = $0 ?? .now } }
            if case .state(.failed) = $0 { failures += 1 }
        }
        while seen.count < 30, Date() < deadline {
            if failures > 0 { break }
            let frame = player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004)
            if isLost, let frame { seen.append(frame.pts) }
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(tookSound.withLock { $0 } != nil)
        #expect(player.stats.engine == "AVPlayer")
        if outage == .infinity {
            guard case .failed = player.state else { Issue.record("still \(player.state)"); return }
            // Trying again goes on from here.
            #expect(player.item.map { $0.startAt > 9 } == true)
        } else {
            #expect(player.state == .playing && seen.count >= 30 && failures == 0)
            #expect(isLive || seen.allSatisfy { $0 > 9 })
        }
        await player.shutDown()
    }

    @Test func onlyCaptionsThatCanShowSomethingAreOffered() async throws {
        let folder = Fixtures.directory, type = "application/vnd.apple.mpegurl"
        let source = try Fixtures.make("live.ts", Fixtures.ts(seconds: 40)).path
        let video = try Data(contentsOf: Fixtures.make("sv.m3u8", ["-i", source, "-c", "copy", "-f", "hls", "-hls_time", "2", "-hls_list_size", "0",
                                                                  "-hls_segment_filename", folder.appending(path: "sv%d.ts").path]))
        let master = Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="Written",LANGUAGE="ja",AUTOSELECT=YES,DEFAULT=NO,URI="written.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,CODECS="avc1.42c01e,mp4a.40.2",RESOLUTION=640x360,SUBTITLES="s"
        sv.m3u8

        """.utf8)
        let written = Data("#EXTM3U\n#EXT-X-TARGETDURATION:40\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:40.0,\nw.vtt\n#EXT-X-ENDLIST\n".utf8)
        let server = try await FaultServer { _, path, _ in
            switch path {
            case "/master.m3u8": .init(contentType: type, body: master, sendsLength: true)
            case "/written.m3u8": .init(contentType: type, body: written, sendsLength: true)
            case "/w.vtt": .init(contentType: "text/vtt", body: Data("WEBVTT\n\n00:00:00.000 --> 00:00:40.000\nHello\n".utf8), sendsLength: true)
            case "/sv.m3u8": .init(contentType: type, body: video, sendsLength: true)
            default: .init(body: (try? Data(contentsOf: folder.appending(path: String(path.dropFirst())))) ?? Data(), sendsLength: true)
            }
        }
        let player = Player()
        player.setVolume(0, muted: true)
        player.prefersSubtitles = true
        player.play(.init(StreamRequest(url: server.url("/master.m3u8")), kind: .recording))
        func subtitles() -> [MediaTrack] { player.tracks.tracks.filter { $0.kind == .subtitle } }
        func wait(_ condition: () -> Bool) async throws -> Bool {
            let deadline = Date(timeIntervalSinceNow: 8)
            while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            return condition()
        }
        #expect(try await wait { player.tracks.subtitle != nil })
        #expect(subtitles().first { $0.id == player.tracks.subtitle }?.language == "ja")
        // Turned off, they stay off when the sound changes.
        player.selectSubtitle(nil)
        let audio = try #require(player.tracks.audio)
        player.selectAudio(audio)
        try await Task.sleep(for: .milliseconds(400))
        #expect(player.tracks.subtitle == nil && player.tracks.audio == audio && !subtitles().isEmpty)
        await player.shutDown()
    }

    /// Also when the first attempt to open it again fails.
    @Test(arguments: [0.0, 4]) func theChosenLanguageSurvivesALoss(outage: TimeInterval) async throws {
        let folder = Fixtures.directory, type = "application/vnd.apple.mpegurl"
        let hls = ["-f", "hls", "-hls_time", "2", "-hls_list_size", "0", "-hls_segment_filename"]
        let source = try Fixtures.make("live.ts", Fixtures.ts(seconds: 40)).path
        let video = try Data(contentsOf: Fixtures.make("lv.m3u8", ["-i", source, "-an", "-c", "copy"] + hls + [folder.appending(path: "lv%d.ts").path]))
        let sound = try Data(contentsOf: Fixtures.make("ls.m3u8", ["-i", source, "-vn", "-c", "copy"] + hls + [folder.appending(path: "ls%d.ts").path]))
        let master = Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Main",LANGUAGE="ja",DEFAULT=YES,AUTOSELECT=YES,URI="ls.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Original",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,URI="ls.m3u8?en"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,CODECS="avc1.42c01e,mp4a.40.2",RESOLUTION=640x360,AUDIO="a"
        lv.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=200000,CODECS="mp4a.40.2",AUDIO="a"
        ls.m3u8

        """.utf8)
        let isLost = Mutex(false), lostAt = Mutex(Date.distantPast)
        let server = try await FaultServer { _, path, _ in
            if -lostAt.withLock({ $0 }).timeIntervalSinceNow < outage { return .init(status: 503) }
            if path == "/master.m3u8" { return .init(contentType: type, body: master, sendsLength: true) }
            if path.contains(".m3u8") { return .init(contentType: type, body: path.hasPrefix("/lv") ? video : sound, sendsLength: true) }
            if path.hasPrefix("/lv"), (Int(path.dropFirst(3).dropLast(3)) ?? 0) > 4, !isLost.withLock({ $0 }) { return .init(status: 503) }
            return .init(body: (try? Data(contentsOf: folder.appending(path: String(path.dropFirst())))) ?? Data(), sendsLength: true)
        }
        let player = Player()
        player.setVolume(0, muted: true)
        func chosen() -> String? { player.tracks.tracks.first { $0.id == player.tracks.audio }?.language }
        player.play(.init(StreamRequest(url: server.url("/master.m3u8")), kind: .recording))
        player.onEvent = { if case .state(.buffering(reconnecting: true)) = $0 { if !isLost.withLock({ $0 }) { lostAt.withLock { $0 = .now } }; isLost.withLock { $0 = true } } }
        let deadline = Date(timeIntervalSinceNow: 38)
        while player.tracks.tracks.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        // Not the one the languages of this Mac lead to.
        let first = try #require(player.tracks.audio)
        let other = try #require(player.tracks.tracks.first { $0.kind == .audio && $0.id != first })
        player.selectAudio(other.id)
        player.selectAudio(first)
        while !isLost.withLock({ $0 }), Date() < deadline {
            _ = player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004)
            try await Task.sleep(for: .milliseconds(8))
        }
        // What is asked for before the source is open again counts too.
        if outage > 0 { try await Task.sleep(for: .seconds(3)) }
        player.selectAudio(other.id)
        player.selectSubtitle(nil)
        #expect(player.tracks.audio == other.id)
        player.setPaused(true)
        player.seek(to: 20)
        #expect(player.position == 20)
        try await Task.sleep(for: .seconds(outage > 0 ? 6 : 4))
        #expect(player.state == .paused && (17 ... 21).contains(player.position))
        player.setPaused(false)
        var seen = 0
        while seen < 30, Date() < deadline {
            let frame = player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004)
            if isLost.withLock({ $0 }), player.state == .playing, frame != nil { seen += 1 }
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(seen >= 30)
        #expect(other.language != nil && chosen() == other.language)
        #expect(player.position > 17)
        await player.shutDown()
        #expect(player.position == 0)
    }

    @Test func radioOpenedPausedIsPaused() async throws {
        let body = try Fixtures.radio()
        let server = try await FaultServer { _, _, _ in .init(body: body) }
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url())), paused: true)
        let deadline = Date(timeIntervalSinceNow: 5)
        while player.state != .paused, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(player.state == .paused)
        player.setPaused(false)
        while player.state != .playing, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(player.state == .playing)
        await player.shutDown()
    }

    /// Pictures are collected ahead of time until the queue is full. After a
    /// jump back none of them is ever due, and nothing made room.
    @Test func seekingBackInHLSShowsTheNewPlaceSoon() async throws {
        let server = try await twoVersions(broadcastWorks: true)
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url("/cv.m3u8")), kind: .movie, startAt: 25))
        func pictures(_ count: Int, after place: ClosedRange<TimeInterval>, within limit: TimeInterval) async throws -> Int {
            let deadline = Date(timeIntervalSinceNow: limit)
            var seen = 0
            while seen < count, Date() < deadline {
                let frame = player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004)
                if let frame, place.contains(frame.pts), player.state == .playing { seen += 1 }
                try await Task.sleep(for: .milliseconds(8))
            }
            return seen
        }
        let before = try await pictures(40, after: 0 ... 100, within: 10)
        #expect(player.stats.engine == "AVPlayer" && before == 40)
        // Media times of the file begin somewhat above zero.
        player.seek(to: 5)
        let after = try await pictures(20, after: 0 ... 12, within: 5)
        #expect(after == 20)
        await player.shutDown()
    }

    /// AVPlayer stands still at the end until it is told to go on.
    @Test func aFinishedHLSFilmPlaysOnAfterASeek() async throws {
        let server = try await twoVersions(broadcastWorks: true)
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url("/cv.m3u8")), kind: .movie, startAt: 38))
        func wait(_ state: PlaybackState) async throws -> Bool {
            let deadline = Date(timeIntervalSinceNow: 10)
            while player.state != state, Date() < deadline {
                _ = player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004)
                try await Task.sleep(for: .milliseconds(8))
            }
            return player.state == state
        }
        #expect(try await wait(.ended))
        #expect(player.stats.engine == "AVPlayer")
        player.seek(to: 10)
        #expect(try await wait(.playing))
        #expect(player.position < 20)
        await player.shutDown()
    }
}
