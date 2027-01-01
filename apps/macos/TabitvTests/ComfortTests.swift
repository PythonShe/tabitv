import AppKit
import Sparkle
import Testing
@testable import TabiCatalog
@testable import TabiPlayback

/// Small things somebody notices every day. In the same suite, because the
/// settings are shared.
extension WindowTests {
    @Test func theSearchTakesTheRowOfTheGroups() async throws {
        let stand = try await Stand(Stand.playlist), window = try #require(stand.window.window)
        window.setContentSize(NSSize(width: 1000, height: 500))
        await stand.settle()
        let list = try #require(stand.list), table = try #require(stand.find(NSTableView.self, in: list.view)), clip = try #require(table.enclosingScrollView?.contentView)
        table.scroll(CGPoint(x: 0, y: 200))
        #expect(!stand.window.isSearching)
        stand.window.find(nil)
        #expect(stand.window.isSearching && window.firstResponder is NSTextView)
        // Once more, as somebody in a hurry does.
        stand.window.find(nil)
        #expect(stand.window.isSearching && window.firstResponder is NSTextView)
        await stand.shoot("search-field")
        // Leaving it empty is leaving it.
        window.makeFirstResponder(table)
        #expect(!stand.window.isSearching && clip.bounds.minY == 200)

        stand.window.find(nil)
        list.search("あおぞら")
        await stand.settle()
        #expect(clip.bounds.minY < 200)
        // Among the results Esc ends the search, not the guide.
        stand.session.show(.guide)
        list.focusResults()
        stand.window.find(nil)
        (window.firstResponder as? NSTextView)?.insertText("あおぞら", replacementRange: NSRange(location: NSNotFound, length: 0))
        list.focusResults()
        #expect(stand.window.isSearching)
        stand.press(53)
        #expect(!stand.window.isSearching && stand.session.place == .guide)
        #expect(clip.bounds.minY == 200)
        await stand.close()
    }

    @Test func aLaterProgrammeIsShownNotTuned() async throws {
        let stand = try await Stand(Stand.playlist), session = stand.session
        let list = try #require(stand.list), table = try #require(stand.find(NSTableView.self, in: list.view))
        list.search("懐かしの名画")
        await stand.settle()
        let now = String(localized: "On Now")
        let rows = (0 ..< table.numberOfRows).compactMap { table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? ResultRowView }
        func isOn(_ row: ResultRowView) -> Bool { row.accessibilityLabel()?.contains(now) == true }
        let later = try #require(rows.first { !isOn($0) })
        table.scrollRowToVisible(table.row(for: later))
        _ = later.accessibilityPerformPress()
        await stand.settle(0.3)
        #expect(session.now == nil)
        if let current = rows.first(where: isOn) {
            _ = current.accessibilityPerformPress()
            #expect(session.now != nil)
        }
        await stand.close()
    }

    @Test func soundComesBackFromZero() async throws {
        let stand = try await Stand(Stand.playlist), session = stand.session
        session.setVolume(0.8)
        // The slider on its way down, then let go.
        session.setVolume(0.3, isSettled: false)
        session.setVolume(0.02, isSettled: false)
        session.setVolume(0)
        #expect(session.isSilent)
        session.toggleMute()
        #expect(session.player.volume == 0.8 && !session.player.isMuted)
        session.toggleMute()
        #expect(session.isSilent && session.player.volume == 0.8)
        session.play(session.channels[0], at: .now)
        #expect(await stand.wait { session.state == .playing })
        let video = try #require(stand.stage).video
        #expect(await stand.wait { !video.showsControls })
        stand.window.volumeUp(nil)
        #expect(video.showsControls)
        await stand.close()
    }

    @Test func theControlsStayWhenAFilmIsOver() async throws {
        let stand = try await Stand(Stand.account), session = stand.session
        session.play(try #require(try await session.catalog.movies(category: nil).first))
        #expect(await stand.wait { session.state == .playing })
        session.seek(to: (session.duration ?? 0) - 1)
        #expect(await stand.wait(8) { session.state == .ended })
        await stand.settle(3)
        let video = try #require(stand.stage).video
        #expect(video.showsControls)
        // Also for somebody who was in the library at the time.
        session.show(.library)
        await stand.settle()
        #expect(!video.showsControls)
        session.show(.watch)
        #expect(video.showsControls)
        await stand.close()
    }

    @Test func thePictureHasAMenu() async throws {
        let stand = try await Stand(Stand.playlist), session = stand.session, video = try #require(stand.stage).video
        let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(video.menu(for: click) == nil)
        session.play(session.channels[0], at: .now)
        #expect(await stand.wait { session.state == .playing })
        let menu = try #require(video.menu(for: click))
        let actions = menu.items.compactMap(\.action)
        #expect(actions.contains(#selector(MainWindowController.togglePictureInPicture(_:))) && actions.contains(#selector(MainWindowController.goLive(_:))))
        // Every command is one the window answers to.
        for action in actions where action != #selector(NSWindow.toggleFullScreen(_:)) && action != #selector(NSMenu.submenuAction(_:)) { #expect(stand.window.responds(to: action)) }
        #expect(menu.items.filter { $0.submenu != nil }.allSatisfy { !$0.submenu!.items.isEmpty })
        session.show(.guide)
        await stand.settle()
        #expect(video.menu(for: click) == nil)
        await stand.close()
    }

    @Test func theGuideOpensAtTheChannelThatIsOn() async throws {
        let stand = try await Stand(Stand.playlist), session = stand.session
        session.play(try #require(session.channels.last), at: .now)
        session.show(.guide)
        await stand.settle(1)
        let grid = try #require(stand.find(GuideGridView.self)), clip = try #require(grid.enclosingScrollView?.contentView)
        func sees(_ name: String) -> Bool {
            grid.channels.firstIndex { $0.name == name }.map { clip.bounds.minX <= CGFloat($0) * GuideStyle.columnWidth && CGFloat($0 + 1) * GuideStyle.columnWidth <= clip.bounds.maxX } ?? false
        }
        #expect(sees("スポーツライブ"))
        let top = clip.bounds.minY
        // Another channel meanwhile; the guide follows.
        session.show(.watch)
        session.play(session.channels[0], at: .now)
        session.show(.guide)
        await stand.settle()
        #expect(sees(session.channels[0].name))
        // Looking at tomorrow stays so.
        try #require(stand.stage).guide.step(days: 1)
        let tomorrow = clip.bounds.minY
        session.show(.watch)
        session.show(.guide)
        #expect(clip.bounds.minY == tomorrow)
        stand.window.showNow(nil)
        #expect(clip.bounds.minY == top)
        session.play(try #require(session.channels.last), at: .now)
        // A group without it starts at its first channel, at the same time.
        let group = try #require(session.groups.first { $0.name == "地上波" })
        session.select(.group(group.id))
        #expect(await stand.wait { !grid.channels.contains { $0.name == "スポーツライブ" } })
        #expect(clip.bounds.origin == CGPoint(x: 0, y: top))
        await stand.close()
    }

    @Test func aSeriesOpensWhereItIsAt() async throws {
        let stand = try await Stand(Stand.account), session = stand.session
        let series = try #require(try await session.catalog.series(category: nil).first)
        let episodes = try await session.refresher.episodes(of: series).sorted { ($0.season, $0.number) < ($1.season, $1.number) }
        func selected() async throws -> Int {
            session.show(.library)
            let library = try #require(stand.stage).library
            library.open(series)
            await stand.settle(1)
            let table = try #require(stand.find(NSTableView.self, in: library.view))
            #expect(table.visibleRect.contains(table.rect(ofRow: table.selectedRow)))
            return table.selectedRow
        }
        // Row 0 and row 11 name the seasons.
        #expect(try await selected() == 1)
        try await session.catalog.setProgress(.episode(episodes[9].id), position: 2700, duration: 2700)
        #expect(try await selected() == 12)
        try await session.catalog.setProgress(.episode(episodes[15].id), position: 900, duration: 2700)
        #expect(try await selected() == 17)
        await stand.shoot("series-next")
        await stand.close()
    }

    @Test func aFailingSourceShowsInTheList() async throws {
        let stand = try await Stand(Stand.playlist), session = stand.session
        let bad = try await session.catalog.add(Source(kind: .playlist, name: "Gone", url: stand.server.root.absoluteString + "/gone.m3u"))
        try? await session.refresher.refresh(bad.id)
        #expect(await stand.wait { session.sources.contains { $0.problem != nil } && session.activity.isEmpty })
        let settings = SettingsWindowController(session: session)
        await stand.settle()
        let table = try #require(stand.find(NSTableView.self, in: settings.window?.contentView))
        for (row, source) in session.sources.enumerated() {
            let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
            #expect(cell.imageView?.isHidden == (source.problem == nil))
        }
        await stand.shoot("settings-problem", view: settings.window?.contentView?.superview)
        await stand.close()
    }
}

/// When an update that was found in the background may be shown.
@MainActor
struct UpdateReminderTests {
    private final class Scene { var isWatching = true, isActive = true, shown = 0 }

    private func reminder(_ scene: Scene) -> UpdateReminder {
        let reminder = UpdateReminder(isWatching: { scene.isWatching }, isActive: { scene.isActive })
        reminder.present = { scene.shown += 1 }
        return reminder
    }

    @Test func anUpdateWaitsForThePicture() {
        let scene = Scene(), reminder = reminder(scene), update = SUAppcastItem.empty()
        #expect(!reminder.standardUserDriverShouldHandleShowingScheduledUpdate(update, andInImmediateFocus: true))
        reminder.hold()
        reminder.offer()
        #expect(scene.shown == 0)
        scene.isWatching = false
        scene.isActive = false
        reminder.offer()
        #expect(scene.shown == 0)
        scene.isActive = true
        reminder.offer()
        reminder.offer()
        #expect(scene.shown == 1)
        #expect(reminder.standardUserDriverShouldHandleShowingScheduledUpdate(update, andInImmediateFocus: false))
    }

    @Test func anUpdateSeenThroughTheMenuIsNotOfferedAgain() {
        let scene = Scene(), reminder = reminder(scene)
        reminder.hold()
        reminder.standardUserDriverDidReceiveUserAttention(forUpdate: .empty())
        scene.isWatching = false
        reminder.offer()
        #expect(scene.shown == 0)
    }

    @Test func launchingIsAGoodMoment() {
        let scene = Scene(), reminder = reminder(scene), update = SUAppcastItem.empty()
        reminder.launched = .now
        #expect(reminder.standardUserDriverShouldHandleShowingScheduledUpdate(update, andInImmediateFocus: true))
        #expect(!reminder.standardUserDriverShouldHandleShowingScheduledUpdate(update, andInImmediateFocus: false))
        reminder.launched = .now - .seconds(60)
        #expect(!reminder.standardUserDriverShouldHandleShowingScheduledUpdate(update, andInImmediateFocus: true))
    }
}
