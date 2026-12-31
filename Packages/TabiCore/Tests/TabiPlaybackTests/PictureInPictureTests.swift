import Foundation
import Testing
@testable import TabiPlayback

@MainActor @Suite(.serialized) struct PictureInPictureTests {
    private func wait(_ timeout: TimeInterval, until condition: () -> Bool) async -> Bool {
        let end = Date.now.addingTimeInterval(timeout)
        while Date.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func pictureInPictureGetsEveryPictureAndGivesThemBack() async throws {
        let body = try Fixtures.live()
        let server = try await FaultServer { _, _, _ in .init(body: body) }
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url())))
        #expect(await wait(5) { player.state == .playing })
        let feed = PictureFeed()
        player.feed = feed
        #expect(await wait(3) { feed.fedFrames > 10 })
        let before = feed.fedFrames
        try await Task.sleep(for: .seconds(2))
        // 30 pictures a second, none lost on the way.
        #expect(abs(feed.fedFrames - before - 60) <= 6)
        #expect(player.state == .playing)

        // A change of channel stays in the small window.
        player.play(.init(StreamRequest(url: server.url("/other"))))
        #expect(await wait(5) { player.state == .playing })
        let next = feed.fedFrames
        #expect(await wait(3) { feed.fedFrames > next + 10 })

        player.feed = nil
        let end = feed.fedFrames
        try await Task.sleep(for: .milliseconds(500))
        #expect(feed.fedFrames <= end + 1)
        await player.shutDown()
    }

    @Test func aPausedPictureMovesIntoTheSmallWindow() async throws {
        let body = try Fixtures.live()
        let server = try await FaultServer { _, _, _ in .init(body: body) }
        let player = Player()
        player.setVolume(0, muted: true)
        player.play(.init(StreamRequest(url: server.url())))
        #expect(await wait(5) { player.state == .playing })
        #expect(await wait(3) { player.frameSource?.nextFrame(hostTime: CFTimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9, halfRefresh: 0.004) != nil })
        player.setPaused(true)
        #expect(await wait(2) { player.state == .paused })
        try await Task.sleep(for: .milliseconds(200))
        let feed = PictureFeed()
        player.feed = feed
        #expect(await wait(2) { feed.fedFrames > 0 })
        #expect(player.state == .paused)
        await player.shutDown()
    }

    @Test func aStreamOpenedWhilePausedShowsItsFirstPicture() async throws {
        let body = try Fixtures.live()
        let server = try await FaultServer { _, _, _ in .init(body: body) }
        let player = Player(), feed = PictureFeed()
        player.setVolume(0, muted: true)
        player.feed = feed
        player.play(.init(StreamRequest(url: server.url())), paused: true)
        #expect(await wait(5) { player.state == .paused })
        #expect(await wait(2) { feed.fedFrames > 0 })
        try await Task.sleep(for: .milliseconds(500))
        #expect(feed.fedFrames <= 2)
        player.setPaused(false)
        #expect(await wait(3) { player.state == .playing && feed.fedFrames > 10 })
        await player.shutDown()
    }
}
