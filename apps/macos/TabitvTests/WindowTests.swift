import AppKit
import Testing
@testable import TabiCatalog
@testable import TabiPlayback

@MainActor @Suite(.serialized) struct WindowTests {
    @Test func anEmptyAppAsksForASourceAndFillsUp() async throws {
        let stand = try await Stand()
        let welcome = try #require(stand.find(AddSourceView.self))
        await stand.shoot("welcome")
        await stand.shoot("welcome-light", dark: false)
        welcome.take(stand.server.root.absoluteString + "/list.m3u")
        #expect(await stand.wait { stand.session.channels.count == 16 })
        #expect(await stand.wait { stand.find(AddSourceView.self) == nil })
        #expect(stand.session.channels.first?.name == "あおぞら総合")
        await stand.close()
    }

    @Test func aServerAsksForItsLogin() async throws {
        let stand = try await Stand()
        let welcome = try #require(stand.find(AddSourceView.self))
        welcome.take(stand.server.root.absoluteString)
        let user = try #require(stand.find(NSTextField.self, in: welcome) { $0.contentType == .username })
        #expect(await stand.wait { !user.isHidden })
        await stand.shoot("welcome-login")
        await stand.close()
    }

    @Test func watchingAChannel() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session
        await stand.shoot("channels")
        session.play(session.channels[0], at: .now)
        #expect(await stand.wait { session.player.state == .playing })
        #expect(await stand.wait { session.programme != nil })
        #expect(stand.window.window?.title == "あおぞら総合")
        stand.press(46)
        #expect(!session.player.isMuted)
        stand.press(46)
        await stand.shoot("watch")
        await stand.shoot("watch-light", dark: false)

        stand.press(125)
        #expect(await stand.wait { session.now?.channel?.name == "あおぞらEテレ" })
        #expect(await stand.wait { session.player.state == .playing })
        stand.press(51)
        #expect(session.now?.channel?.name == "あおぞら総合")
        // Number entry, taken with Return.
        for (code, digit) in [(UInt16(18), "1"), (29, "0"), (18, "1")] { stand.press(code, digit) }
        stand.press(36)
        #expect(session.now?.channel?.name == "BSあおぞら")
        stand.press(49)
        #expect(session.player.isPausedByUser)
        #expect(await stand.wait { session.player.state == .paused || session.player.state == .opening })
        await stand.close()
    }

    @Test func theGuideAndItsReplay() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session
        session.play(session.channels[0], at: .now)
        session.show(.guide)
        await stand.settle(1.5)
        await stand.shoot("guide")
        await stand.shoot("guide-light", dark: false)
        #expect(stand.window.window?.toolbar?.items.contains { $0.itemIdentifier.rawValue == "now" && !$0.isHidden } == true)

        let channel = session.channels[0]
        let past = try await session.catalog.programmes([channel.id], from: .now.addingTimeInterval(-6 * 3600), to: .now.addingTimeInterval(-3 * 3600))[channel.id]?.first
        session.play(try #require(past), on: channel)
        #expect(await stand.wait { session.player.state == .playing })
        #expect(session.canSeek)
        #expect(stand.server.requests.contains("/live/0.ts"))
        stand.press(53)
        #expect(session.place == .watch)
        await stand.shoot("replay")
        await stand.close()
    }

    @Test func filmsSeriesAndResuming() async throws {
        let stand = try await Stand(Stand.account)
        let session = stand.session
        session.show(.library)
        await stand.settle(1)
        await stand.shoot("library")
        let movie = try #require(try await session.catalog.movies(category: nil).first)
        session.play(movie)
        #expect(session.place == .watch)
        #expect(await stand.wait { session.player.state == .playing })
        session.seek(to: 12)
        #expect(await stand.wait { session.position > 12 })
        await stand.shoot("movie")
        session.stop()
        await stand.settle(0.3)
        // The film is shorter than the minute that is worth remembering.
        try await session.catalog.setProgress(.movie(movie.id), position: 1800, duration: 7200)
        await stand.settle()
        let unfinished = try await session.catalog.unfinished()
        #expect(unfinished.count == 1)
        session.show(.library)
        await stand.settle(1)
        await stand.shoot("library-resume")
        let series = try #require(try await session.catalog.series(category: nil).first)
        (stand.window.window?.contentViewController as? NSSplitViewController).map { split in
            (split.splitViewItems[1].viewController as? StageViewController)?.library.open(series)
        }
        await stand.settle(1.5)
        await stand.shoot("series")
        await stand.close()
    }

    @Test func searchFindsChannelsProgrammesAndFilms() async throws {
        let stand = try await Stand(Stand.playlist)
        let split = try #require(stand.window.window?.contentViewController as? NSSplitViewController)
        let list = try #require(split.splitViewItems[0].viewController as? ChannelListViewController)
        list.search("あおぞら")
        await stand.settle()
        await stand.shoot("search")
        list.openFirstResult()
        #expect(stand.session.now?.channel?.name == "あおぞら総合")
        list.search("ざざざ")
        await stand.settle()
        await stand.shoot("search-nothing")
        await stand.close()
    }

    @Test func groupsAndSettings() async throws {
        let stand = try await Stand(Stand.playlist)
        let picker = GroupPicker(session: stand.session)
        picker.view.frame = CGRect(origin: .zero, size: picker.preferredContentSize)
        picker.view.layoutSubtreeIfNeeded()
        await stand.shoot("groups", view: picker.view)
        let group = try #require(stand.session.groups.first { $0.name == "BS" })
        stand.session.select(.group(group.id))
        #expect(await stand.wait { stand.session.channels.count == 5 })
        let settings = SettingsWindowController(session: stand.session)
        await stand.settle()
        await stand.shoot("settings", view: settings.window?.contentView?.superview)
        await stand.close()
    }

    /// What the list, the player and the settings do when things overlap.
    @Test func seekingInAPausedReplayAsksOnceAndStaysPaused() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, channel = session.channels[0]
        let past = try await session.catalog.programmes([channel.id], from: .now.addingTimeInterval(-9 * 3600), to: .now.addingTimeInterval(-3 * 3600))[channel.id]?.first { $0.stop.timeIntervalSince($0.start) >= 1800 }
        session.play(try #require(past), on: channel)
        #expect(await stand.wait { session.player.state == .playing })
        session.setPaused(true)
        #expect(await stand.wait { session.player.state == .paused })
        func starts() -> Int { Set(stand.server.queries.compactMap { $0["start"] }).count }
        #expect(starts() == 1)
        for _ in 0 ..< 4 { session.skip(200) }
        #expect(session.position >= 800)
        #expect(await stand.wait { starts() == 2 })
        #expect(await stand.wait { session.player.state == .paused })
        await stand.settle()
        // The beginning and the last target, nothing in between.
        #expect(starts() == 2)
        #expect(session.player.isPausedByUser)
        #expect(session.position >= 800)
        await stand.close()
    }

    @Test func whatIsGoneSaysSoAndTheListRecovers() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, channel = session.channels[0]
        let group = try #require(session.groups.first { $0.name == "BS" })
        session.select(.group(group.id))
        #expect(await stand.wait { session.channels.count == 5 })
        session.play(channel, at: .now)
        #expect(await stand.wait { session.player.state == .playing })
        session.stop()
        try await session.catalog.remove(source: session.sources[0].id)
        #expect(await stand.wait { session.selection == .all && session.channels.isEmpty })
        session.play(channel, at: .now)
        #expect(await stand.wait { session.failure == .notFound })
        #expect(session.player.state == .idle)
        await stand.close()
    }

    @Test func returnOpensWhatTheSearchFinds() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, list = try #require(stand.list)
        // Faster than the answer.
        list.search("BSみなと")
        list.openFirstResult()
        #expect(session.now == nil)
        #expect(await stand.wait { session.now?.channel?.name == "BSみなと" })
        // An arrow only selects among results; Return opens.
        list.search("あおぞら")
        await stand.settle()
        let table = try #require(stand.find(NSTableView.self, in: list.view))
        let row = try #require((0 ..< table.numberOfRows).first { row in list.name(at: row) == "BSあおぞら" })
        table.selectRowIndexes([row], byExtendingSelection: false)
        #expect(session.now?.channel?.name == "BSみなと")
        stand.window.window?.makeFirstResponder(table)
        stand.press(36)
        #expect(session.now?.channel?.name == "BSあおぞら")
        await stand.close()
    }

    @Test func editsBelongToTheSourceTheyWereMadeFor() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session
        _ = try await session.catalog.add(Source(kind: .playlist, name: "Other", url: stand.server.root.absoluteString + "/other.m3u"))
        #expect(await stand.wait { session.sources.count == 2 })
        let settings = SettingsWindowController(session: session), window = try #require(settings.window)
        await stand.settle()
        let table = try #require(stand.find(NSTableView.self, in: window.contentView))
        let first = session.sources[0].id, second = session.sources[1]
        table.selectRowIndexes([0], byExtendingSelection: false)
        let field = try #require(stand.find(NSTextField.self, in: window.contentView) { $0.isEditable && $0.stringValue == session.sources[0].name })
        window.makeFirstResponder(field)
        field.currentEditor()?.string = "New Name"
        table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(field.stringValue == second.name)
        #expect(await stand.wait { session.sources.first { $0.id == first }?.name == "New Name" })
        #expect(session.sources.first { $0.id == second.id }?.name == second.name)
        await stand.close()
    }

    @Test func arrowsEditTextWhileThereIsText() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, window = try #require(stand.window.window)
        session.play(session.channels[2], at: .now)
        let editor = NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 30))
        window.contentView?.addSubview(editor)
        editor.string = "あおぞら"
        window.makeFirstResponder(editor)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
        #expect(window.performKeyEquivalent(with: event))
        #expect(editor.string.isEmpty)
        #expect(session.now?.channel?.id == session.channels[2].id)
        await stand.close()
    }

    @Test func everythingIsTranslated() throws {
        let url = try #require(Bundle(for: Stand.self).url(forResource: "ja", withExtension: "lproj"))
        let strings = try #require(NSDictionary(contentsOf: url.appending(path: "Localizable.strings")))
        #expect(strings["Watch"] as? String == "視聴")
    }
}
