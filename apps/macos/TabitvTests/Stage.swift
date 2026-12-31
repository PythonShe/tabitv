import AppKit
import Testing
@testable import TabiCatalog
@testable import TabiPlayback

/// The real window, never put on screen, with a provider behind it.
@MainActor
final class Stand {
    let server: Server
    let session: Session
    let window: MainWindowController
    let folder = FileManager.default.temporaryDirectory.appending(path: "tabitv-app-\(UUID().uuidString)")

    static let shots: URL? = ProcessInfo.processInfo.environment["TABITV_SHOTS"].map { URL(filePath: $0, directoryHint: .isDirectory) }

    init(_ source: ((URL) -> Source)? = nil) async throws {
        if NSApp == nil { _ = NSApplication.shared }
        // Its own choices, or tests running at the same time would share them.
        Settings.store = try #require(UserDefaults(suiteName: folder.appending(path: "settings").path))
        Settings.register()
        Settings.isMuted = true
        server = try await Task.detached { try await Provider.start() }.value
        session = Session(catalog: try await Catalog.open(folder))
        // The window would open with the sizes the last test left.
        UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "xctest")
        window = MainWindowController(session: session)
        window.window?.setContentSize(NSSize(width: 1280, height: 800))
        if let source {
            let added = try await session.catalog.add(source(server.root))
            try await session.refresher.refresh(added.id)
        }
        await session.load()
        await settle()
    }

    static func playlist(_ root: URL) -> Source { Source(kind: .playlist, name: "テスト", url: root.absoluteString + "/list.m3u") }
    static func account(_ root: URL) -> Source { Source(kind: .xtream, name: "Account", url: root.absoluteString, username: "user", password: "secret") }

    /// Behind a locked screen the system does not finish its animations.
    static var isScreenOn: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool != true }

    func close() async {
        await session.shutDown()
        window.close()
        try? FileManager.default.removeItem(at: folder)
    }

    func settle(_ time: Double = 0.6) async {
        window.window?.layoutIfNeeded()
        try? await Task.sleep(for: .seconds(time))
        window.window?.layoutIfNeeded()
    }

    func wait(_ timeout: Double = 5, until condition: () -> Bool) async -> Bool {
        let end = Date.now.addingTimeInterval(timeout)
        while Date.now < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    func press(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) {
        guard let w = window.window, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                                                                  characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        // Through the window, as a real key comes.
        w.sendEvent(event)
    }

    /// Writes what the window looks like when `TABITV_SHOTS` names a folder.
    func shoot(_ name: String, dark: Bool = true, view: NSView? = nil) async {
        guard let folder = Self.shots, let view = view ?? window.window?.contentView?.superview else { return }
        window.window?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        if view.window == nil { view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
        await settle(0.3)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        (dark ? NSColor(white: 0.12, alpha: 1) : .white).setFill()
        view.bounds.fill()
        NSGraphicsContext.restoreGraphicsState()
        view.cacheDisplay(in: view.bounds, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to: folder.appending(path: name + ".png"))
    }

    var split: NSSplitViewController? { window.window?.contentViewController as? NSSplitViewController }
    var stage: StageViewController? { split?.splitViewItems[1].viewController as? StageViewController }
    var list: ChannelListViewController? { split?.splitViewItems[0].viewController as? ChannelListViewController }

    func find<T: NSView>(_ type: T.Type, in root: NSView? = nil, where matches: (T) -> Bool = { _ in true }) -> T? {
        guard let root = root ?? window.window?.contentView else { return nil }
        if let view = root as? T, matches(view) { return view }
        for child in root.subviews { if let found = find(type, in: child, where: matches) { return found } }
        return nil
    }
}
