import AppKit
import Network
import NowPlaying
import Testing
@testable import TabiCatalog
@testable import TabiPlayback

private extension MediaPlaybackSnapshot {
    /// The state cannot be read back, only compared.
    func isLike(_ state: PlaybackState) -> Bool { String(describing: self).contains(String(describing: state)) }
}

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

    /// Two ways the introduction used to end in a dead end.
    @Test func aWrongFileOrAMistypedAddressCanBeCorrected() async throws {
        let stand = try await Stand()
        let welcome = try #require(stand.find(AddSourceView.self))
        let field = try #require(stand.find(NSTextField.self, in: welcome) { $0.contentType == .URL })
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).txt")
        try Data("Groceries: milk, eggs".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        welcome.take(files: [file])
        #expect(await stand.wait { stand.find(NSTextField.self, in: welcome) { $0.stringValue == String(localized: "This is not a playlist.") } != nil })
        #expect(stand.session.sources.isEmpty)
        await stand.shoot("welcome-problem")

        // It takes the connection and never says a word.
        let silent = try NWListener(using: .tcp)
        nonisolated(unsafe) var held: [NWConnection] = []
        silent.newConnectionHandler = { held.append($0); $0.start(queue: .global()) }
        silent.start(queue: .global())
        defer { silent.cancel(); held.forEach { $0.cancel() } }
        #expect(await stand.wait { (silent.port?.rawValue ?? 0) != 0 })
        welcome.take("http://127.0.0.1:\(silent.port!.rawValue)/list.m3u")
        await stand.settle(0.5)
        #expect(field.isEnabled)
        // Dropping the right one has to end the check of the wrong one.
        welcome.take(stand.server.root.absoluteString + "/list.m3u")
        #expect(await stand.wait { stand.session.channels.count == 16 })
        await stand.close()
    }

    @Test func aFileThatTakesLongCanBeGivenUp() async throws {
        let stand = try await Stand()
        let welcome = try #require(stand.find(AddSourceView.self))
        let field = try #require(stand.find(NSTextField.self, in: welcome) { $0.contentType == .URL })
        let add = try #require(stand.find(NSButton.self, in: welcome) { $0.title == String(localized: "Add") })
        // Opening a pipe waits for somebody to write, as a sleeping server does.
        let pipe = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).m3u")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        defer { try? FileManager.default.removeItem(at: pipe) }
        field.stringValue = "http://127.0.0.1/"
        welcome.take(files: [pipe])
        #expect(!add.isEnabled)
        await stand.settle(0.3)
        welcome.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(add.isEnabled)
        try await Task.detached { try Data("Groceries".utf8).write(to: pipe, options: []) }.value
        await stand.settle(0.5)
        #expect(stand.find(NSTextField.self, in: welcome) { $0.stringValue == String(localized: "This is not a playlist.") } == nil)
        await stand.close()
    }

    @Test func filesOpenedTogetherAreAllAdded() async throws {
        let stand = try await Stand(Stand.playlist)
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var files: [URL] = []
        for (name, text) in [("a", "#EXTM3U\n#EXTINF:-1,A\nhttp://127.0.0.1/a.ts\n"), ("bad", "Groceries"), ("b", "http://127.0.0.1/b.ts\n")] {
            files.append(folder.appending(path: "\(name).m3u"))
            try Data(text.utf8).write(to: files.last!)
        }
        stand.window.add(files: files)
        #expect(await stand.wait { Set(stand.session.sources.map(\.name)).isSuperset(of: ["a", "b"]) })
        #expect(stand.session.sources.count == 3)
        // The sheet stays for the one that was no playlist, and takes the next.
        let sheets = { stand.window.contentViewController?.presentedViewControllers?.compactMap { $0 as? AddSourceSheet } ?? [] }
        let sheet = try #require(sheets().first)
        #expect(stand.find(NSTextField.self, in: sheet.content) { $0.stringValue == String(localized: "This is not a playlist.") } != nil)
        try Data("http://127.0.0.1/c.ts\n".utf8).write(to: folder.appending(path: "c.m3u"))
        stand.window.add(files: [folder.appending(path: "c.m3u")])
        #expect(sheets().count == 1 && sheets().first === sheet)
        #expect(await stand.wait { stand.session.sources.count == 4 && sheets().isEmpty })
        await stand.close()
    }

    @Test func aBadFileIsNamedEvenWhenTheWelcomeIsGone() async throws {
        let stand = try await Stand()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = folder.appending(path: "good.m3u"), bad = folder.appending(path: "bad.m3u")
        try Data("http://127.0.0.1/a.ts\n".utf8).write(to: good)
        try Data("Groceries".utf8).write(to: bad)
        stand.window.add(files: [good, bad])
        let sheet = { NSApp.windows.lazy.filter(\.isVisible).compactMap { $0.contentViewController as? AddSourceSheet }.first }
        #expect(await stand.wait { sheet() != nil && stand.session.sources.count == 1 })
        let content = try #require(sheet()).content
        #expect(stand.find(NSTextField.self, in: content) { $0.stringValue == String(localized: "This is not a playlist.") } != nil)
        sheet().map { $0.presentingViewController?.dismiss($0) }
        await stand.close()
    }

    @Test func theLiveBadgeOnlyCatchesUp() {
        final class Target: NSObject { var count = 0; @objc func press() { count += 1 } }
        let target = Target(), badge = LiveBadge(frame: .zero)
        badge.target = target
        badge.action = #selector(Target.press)
        badge.isAtEdge = true
        #expect(!badge.accessibilityPerformPress() && target.count == 0)
        badge.isAtEdge = false
        #expect(badge.accessibilityPerformPress() && target.count == 1)
    }

    @Test func theSystemKnowsWhatIsOn() async throws {
        let stand = try await Stand(Stand.playlist), session = stand.session
        let system = SystemPlayer(session: session), channel = session.channels[0]
        #expect(system.item.content == nil)
        session.play(channel, at: .now)
        #expect(await stand.wait { session.state == .playing && system.item.playbackSnapshot?.isLike(.playing()) == true })
        let content = try #require(system.item.content as? GenericContent)
        #expect(content.title == (session.programme?.title ?? channel.name))
        #expect((content.artwork == nil) == (channel.logo == nil))
        let commands = system.item.commands.count
        session.setPaused(true)
        #expect(await stand.wait { system.item.playbackSnapshot?.isLike(.paused) == true })
        #expect(system.item.commands.count == commands)
        await stand.close()
    }

    @Test func nothingLeadsNowhereInAnEmptyApp() async throws {
        let stand = try await Stand()
        let place = try #require(stand.window.window?.toolbar?.items.compactMap { $0 as? NSToolbarItemGroup }.first)
        let guide = NSMenuItem(title: "", action: #selector(MainWindowController.showGuide(_:)), keyEquivalent: "")
        #expect(!place.isEnabled && !stand.window.validateMenuItem(guide))
        _ = try await stand.session.catalog.add(Stand.playlist(stand.server.root))
        #expect(await stand.wait { place.isEnabled && stand.window.validateMenuItem(guide) })
        stand.session.show(.library)
        try await stand.session.catalog.remove(source: #require(stand.session.sources.first).id)
        #expect(await stand.wait { stand.session.place == .watch && !place.isEnabled })
        #expect(stand.window.window?.title == String(localized: "Watch"))
        await stand.close()
    }

    /// Whatever the order of the languages in System Settings.
    @Test func japaneseIsDrawnInJapaneseLetterforms() throws {
        func fonts(_ text: String) -> Set<String> {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: Typeface.font(ofSize: 13, for: text)]))
            return Set((CTLineGetGlyphRuns(line) as! [CTRun]).map { run in
                CTFontCopyPostScriptName((CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont) as String
            })
        }
        #expect(fonts("流れ星の旅。直す") == ["HiraginoSans-W3"])
        #expect(!Typeface.isJapanese("BBC One"))
        // Recycled rows go from one to the other.
        #expect(Typeface.font(ofSize: 13, for: "流れ星") != Typeface.font(ofSize: 13, for: "BBC One"))
    }

    /// Starting before the first picture brought the whole app down.
    @Test func pictureInPicture() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, window = try #require(stand.window.window)
        window.makeKeyAndOrderFront(nil)
        session.play(session.channels[0], at: .now)
        // A nervous finger, before and around the moment it opens.
        for pause in [0, 0.05, 0.1, 0.2, 0.3, 0.4] {
            stand.window.togglePictureInPicture(nil)
            await stand.settle(pause)
            if stand.window.pip.isActive { break }
            stand.window.togglePictureInPicture(nil)
        }
        // At once, while there is nothing to show yet.
        if !stand.window.pip.isActive { stand.window.togglePictureInPicture(nil) }
        #expect(await stand.wait(10) { stand.window.pip.isActive })
        let fed = session.player.feed?.fedFrames ?? 0
        #expect(await stand.wait { (session.player.feed?.fedFrames ?? 0) > fed + 25 })
        // The next channel goes to the small picture too.
        session.play(session.channels[1], at: .now)
        #expect(await stand.wait { session.state == .playing })
        #expect(stand.window.pip.isActive)
        stand.window.togglePictureInPicture(nil)
        // Closing is animated, which needs a screen that is on.
        if Stand.isScreenOn {
            #expect(await stand.wait(15) { !stand.window.pip.isActive && session.player.feed == nil })
        }
        await stand.close()
    }

    /// The list steps aside for full screen, and comes back even if the
    /// system changes its mind, as it does behind a locked screen.
    @Test func fullScreen() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, window = try #require(stand.window.window)
        let split = try #require(window.contentViewController as? NSSplitViewController)
        let stage = try #require(split.splitViewItems.last?.viewController as? StageViewController)
        window.makeKeyAndOrderFront(nil)
        session.play(session.channels[0], at: .now)
        #expect(await stand.wait { session.state == .playing })
        #expect(!split.splitViewItems[0].isCollapsed)
        // What the system says when it changes its mind.
        stand.window.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: window))
        #expect(split.splitViewItems[0].isCollapsed)
        (window.delegate as? MainWindowController)?.windowDidFailToEnterFullScreen(window)
        #expect(!split.splitViewItems[0].isCollapsed)
        // A toggle in the middle of the change is ignored, and the change takes
        // seconds for an app in the background.
        final class Ear: NSObject { var heard: Set<NSNotification.Name> = []; @objc func hear(_ note: Notification) { heard.insert(note.name) } }
        let ear = Ear()
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(ear, selector: #selector(Ear.hear(_:)), name: name, object: window)
        }
        window.toggleFullScreen(nil)
        let entered = await stand.wait(Stand.isScreenOn ? 15 : 3) { ear.heard.contains(NSWindow.didEnterFullScreenNotification) }
        #expect(entered || !Stand.isScreenOn)
        if entered {
            #expect(split.splitViewItems[0].isCollapsed && stage.isImmersive)
            #expect(stage.video.frame.width == window.frame.width)
            window.toggleFullScreen(nil)
            #expect(await stand.wait(15) { ear.heard.contains(NSWindow.didExitFullScreenNotification) })
        }
        #expect(await stand.wait { !split.splitViewItems[0].isCollapsed && !stage.isImmersive })
        #expect(session.state == .playing)
        await stand.close()
    }

    @Test func thePictureGetsTheRoomItsShapeNeeds() {
        func check(_ width: Double, _ height: Double, _ aspect: Double, schedule: Bool = true, _ picture: CGRect, _ rest: CGRect?, line: Int = #line) {
            let made = StageViewController.arrange(CGSize(width: width, height: height), aspect: aspect, hasSchedule: schedule)
            #expect(made.picture == picture && made.schedule == rest, "line \(line)")
        }
        let wide = 16.0 / 9
        // No guide: everything, whatever the shape.
        check(980, 748, wide, schedule: false, CGRect(x: 0, y: 0, width: 980, height: 748), nil)
        // Below, beside, and beside an old programme.
        check(980, 748, wide, CGRect(x: 0, y: 197, width: 980, height: 551), CGRect(x: 0, y: 0, width: 980, height: 197))
        check(1500, 600, wide, CGRect(x: 0, y: 0, width: 1067, height: 600), CGRect(x: 1067, y: 0, width: 433, height: 600))
        check(1100, 600, 4.0 / 3, CGRect(x: 0, y: 0, width: 800, height: 600), CGRect(x: 800, y: 0, width: 300, height: 600))
        // Too little left on either side.
        check(980, 600, wide, CGRect(x: 0, y: 0, width: 980, height: 600), nil)
    }

    /// Going from a channel with a guide to one without, in the real window.
    @Test func thePictureTakesOverWithoutASchedule() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, stage = try #require(stand.stage)
        // The second is in the guide, with nothing in it.
        let with = session.channels[0], without = try #require(session.channels.first { $0.name == "東都テレビ" })
        let table = try #require(stand.find(NSTableView.self, in: stage.view) { $0.accessibilityLabel() == String(localized: "Schedule") })
        let schedule = try #require(table.enclosingScrollView), top = stage.view.bounds.height - stage.view.safeAreaInsets.top
        session.play(with, at: .now)
        #expect(await stand.wait { !schedule.isHidden && stage.video.frame.minY == schedule.frame.maxY && stage.video.frame.maxY == top })
        await stand.settle(1)
        await stand.shoot("fit-below")
        session.play(without, at: .now)
        #expect(await stand.wait { schedule.isHidden && stage.video.frame == CGRect(x: 0, y: 0, width: stage.view.bounds.width, height: top) })
        await stand.settle(1)
        await stand.shoot("fit-alone")
        let window = try #require(stand.window.window)
        window.setContentSize(NSSize(width: 1800, height: 700))
        session.play(with, at: .now)
        #expect(await stand.wait { !schedule.isHidden && stage.video.frame.height == stage.view.bounds.height - stage.view.safeAreaInsets.top && schedule.frame.minX == stage.video.frame.maxX })
        await stand.settle(1)
        await stand.shoot("fit-beside")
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
        #expect(session.isPaused)
        #expect(await stand.wait { session.state == .paused })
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
        let tabs = try #require(settings.window?.contentViewController as? NSTabViewController)
        tabs.selectedTabViewItemIndex = 1
        await stand.settle()
        await stand.shoot("settings-playback", view: settings.window?.contentView?.superview)
        let smooth = try #require(stand.find(NSButton.self, in: tabs.tabViewItems[1].viewController?.view) { $0.action != nil && $0.title.hasPrefix("Smooth") })
        #expect(smooth.state == .off)
        smooth.performClick(nil)
        #expect(stand.session.player.smoothsMotion && Settings.smoothsMotion)
        stand.session.toggleSmoothMotion()
        #expect(smooth.state == .off && !Settings.smoothsMotion)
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
        #expect(await stand.wait { session.state == .failed(.notFound) })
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

    @Test func theLastChannelIsTheOneThatPlayed() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, list = session.channels
        #expect(!session.hasLastChannel)
        for channel in [list[0], list[1]] {
            session.play(channel, at: .now)
            #expect(await stand.wait { session.player.state == .playing })
        }
        // Down and up again before anything opens.
        session.step(1)
        session.step(-1)
        #expect(session.state == .opening)
        #expect(await stand.wait { session.state == .playing })
        session.backToLastChannel()
        #expect(session.now?.channel?.id == list[0].id)
        // On the way through the list it is the one still on.
        #expect(await stand.wait { session.state == .playing })
        session.step(2)
        session.backToLastChannel()
        #expect(session.now?.channel?.id == list[0].id)
        await stand.close()
    }

    @Test func troubleBelongsToItsOwnChannel() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, list = session.channels, server = stand.server
        let answer = server.handler
        server.answer { path, query in path == "/live/0.ts" ? .init(status: 403) : answer(path, query) }
        session.play(list[0], at: .now)
        #expect(await stand.wait { session.state == .failed(.denied(status: 403)) })
        session.play(list[1])
        #expect(session.state == .opening)
        #expect(await stand.wait { session.state == .playing })

        // A corrected address counts for the next try.
        session.play(list[0], at: .now)
        #expect(await stand.wait { session.state == .failed(.denied(status: 403)) })
        try await session.catalog.pool.write { try $0.execute(sql: "UPDATE channel SET url = replace(url, '/live/0.ts', '/live/9.ts') WHERE id = ?", arguments: [list[0].id]) }
        session.retry()
        #expect(await stand.wait { session.state == .playing })
        await stand.close()
    }

    @Test func aGuideThatComesLaterReachesTheChannelThatIsOn() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, server = stand.server, answer = server.handler
        // Without its guide first.
        try await session.catalog.remove(source: session.sources[0].id)
        server.answer { path, query in path == "/guide.xml" ? .init(status: 404) : answer(path, query) }
        let source = try await session.catalog.add(Stand.playlist(server.root))
        try? await session.refresher.refresh(source.id)
        #expect(await stand.wait { session.channels.first?.sourceID == source.id && session.channels.count == 16 })
        session.play(session.channels[0], at: .now)
        // Not in the list on screen either.
        session.select(.favorites)
        await stand.settle()
        #expect(session.now?.channel?.hasGuide == false)
        server.answer(answer)
        try await session.refresher.refresh(source.id)
        #expect(await stand.wait { session.now?.channel?.hasGuide == true && session.programme != nil })
        let schedule = try #require(stand.stage.flatMap { stand.find(NSTableView.self, in: $0.view) { $0.accessibilityLabel() == String(localized: "Schedule") } })
        #expect(await stand.wait { schedule.numberOfRows > 0 })
        await stand.close()
    }

    @Test func recentsStandStillWhileInUse() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, list = Array(session.channels.prefix(3))
        for channel in list { try await session.catalog.markWatched(channel.id); try await Task.sleep(for: .seconds(1.1)) }
        session.select(.recents)
        #expect(await stand.wait { session.channels.count == 3 })
        let order = session.channels.map(\.id)
        #expect(order.first == list[2].id)
        try await session.catalog.markWatched(list[0].id)
        await stand.settle(1)
        #expect(session.channels.map(\.id) == order)
        await stand.close()
    }

    @Test func theBannerLeavesAfterTheGuide() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session, banner = try #require(stand.find(ChannelBanner.self))
        session.show(.guide)
        session.play(session.channels[0], at: .now)
        #expect(!banner.isShown)
        #expect(await stand.wait { session.state == .playing })
        session.show(.watch)
        #expect(banner.isShown)
        #expect(await stand.wait(5) { !banner.isShown })
        await stand.close()
    }

    @Test func theNextEpisodeStartsWhereverSomebodyIs() async throws {
        let stand = try await Stand(Stand.account)
        let session = stand.session
        let series = try #require(try await session.catalog.series(category: nil).first)
        let episodes = try await session.refresher.episodes(of: series)
        session.play(episodes[0], of: series)
        #expect(await stand.wait { session.state == .playing })
        session.show(.library)
        await stand.settle()
        session.seek(to: (session.duration ?? 0) - 1)
        #expect(await stand.wait(8) { if case .episode(let e, _) = session.now { e.id == episodes[1].id } else { false } })
        #expect(session.place == .library)

        // Opening a series with Return leaves the keys with its episodes.
        let list = try #require(stand.list)
        list.search(series.name)
        await stand.settle()
        list.openFirstResult()
        let focus = try #require(stand.window.window?.firstResponder as? NSView)
        #expect(focus.isDescendant(of: try #require(stand.stage?.library.view)))
        await stand.close()
    }

    @Test func theGuideKeepsItsSelectionOffScreen() async throws {
        let stand = try await Stand(Stand.playlist)
        let session = stand.session
        session.show(.guide)
        await stand.settle(1.5)
        let grid = try #require(stand.find(GuideGridView.self))
        stand.window.window?.makeFirstResponder(grid)
        stand.press(124)
        #expect(grid.accessibilitySelectedChildren()?.count == 1)
        // The sixth channel has no guide and no column.
        for _ in 0 ..< 6 { stand.press(124) }
        await stand.settle(0.3)
        #expect(grid.accessibilitySelectedChildren()?.count == 1)
        grid.scroll(CGPoint(x: 0, y: 0))
        await stand.settle(0.3)
        let spot = try #require(grid.selected)
        stand.press(36)
        // Six steps on, still at the same time, which is now.
        #expect(spot.column >= 6)
        #expect(session.now?.channel?.id == grid.channels[spot.column].id)
        #expect(session.programme.map { $0.start == spot.start } ?? true)
        await stand.close()
    }

    /// Every step used to scroll up to the start of what it found, and the
    /// next one began from there.
    @Test func stepsToTheSideKeepTheTime() async throws {
        let stand = try await Stand(Stand.playlist)
        stand.session.show(.guide)
        await stand.settle(1.5)
        let grid = try #require(stand.find(GuideGridView.self))
        stand.window.window?.makeFirstResponder(grid)
        stand.press(124)
        let time = Date.now.addingTimeInterval(5 * 3600)
        grid.scroll(CGPoint(x: 0, y: grid.y(time)))
        await stand.settle(0.3)
        for _ in 0 ..< 7 { stand.press(124); await stand.settle(0.1) }
        let spot = try #require(grid.selected), programme = try #require(grid.programme(spot))
        #expect(spot.column >= 7)
        #expect(programme.stop > time)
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
        #expect(MainWindow.edit(with: event, in: window))
        #expect(editor.string.isEmpty)
        #expect(session.now?.channel?.id == session.channels[2].id)
        await stand.close()
    }

    @Test func logosKnowWhereTheyVanish() throws {
        func logo(_ gray: CGFloat, fills: Bool) throws -> Picture {
            let context = try #require(CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(fills ? CGRect(x: 0, y: 0, width: 80, height: 40) : CGRect(x: 10, y: 10, width: 40, height: 10))
            let image = try #require(context.makeImage())
            return try #require(Artwork.displayReady(image))
        }
        let black = try logo(0.1, fills: false), white = try logo(1, fills: false), full = try logo(0.1, fills: true)
        #expect(black.vanishesOnDark && !black.vanishesOnLight)
        #expect(white.vanishesOnLight && !white.vanishesOnDark)
        #expect(!full.vanishesOnDark && !full.vanishesOnLight)
    }

    @Test func everythingIsTranslated() throws {
        let url = try #require(Bundle(for: Stand.self).url(forResource: "ja", withExtension: "lproj"))
        let strings = try #require(NSDictionary(contentsOf: url.appending(path: "Localizable.strings")))
        #expect(strings["Watch"] as? String == "視聴")
    }
}
