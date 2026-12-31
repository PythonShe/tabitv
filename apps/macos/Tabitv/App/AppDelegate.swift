import AppKit
import TabiCatalog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var session: Session!
    private var main: MainWindowController?
    private var settings: SettingsWindowController?
    private var nowPlaying: NowPlaying?
    let audioMenu = NSMenu(), subtitleMenu = NSMenu()
    private var pending: [URL] = []

    func applicationWillFinishLaunching(_: Notification) {
        Settings.register()
        for menu in [audioMenu, subtitleMenu] { menu.delegate = self; menu.autoenablesItems = false }
        NSApp.mainMenu = MainMenu.make(delegate: self)
    }

    func applicationDidFinishLaunching(_: Notification) {
        do {
            // Another folder, for trying things without touching the real one.
            let directory = ProcessInfo.processInfo.environment["TABITV_DATA"].map { URL(filePath: $0) } ?? URL.applicationSupportDirectory.appending(path: "tabitv")
            session = try Session(directory: directory)
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "The channel list cannot be opened.")
            alert.runModal()
            return NSApp.terminate(nil)
        }
        let controller = MainWindowController(session: session)
        main = controller
        nowPlaying = NowPlaying(session: session)
        controller.showWindow(nil)
        NSApp.activate()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.session.systemDidWake() } }
        Task {
            await session.load()
            pending.forEach(open)
            pending = []
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        Task {
            // The provider should see the connection close, but quitting
            // never waits long for it.
            await withTaskGroup { group in
                group.addTask { await session.shutDown() }
                group.addTask { try? await Task.sleep(for: .seconds(1.5)) }
                await group.next()
                group.cancelAll()
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func application(_: NSApplication, open urls: [URL]) {
        if main == nil { pending += urls } else { urls.forEach(open) }
    }

    private func open(_ url: URL) {
        if url.isFileURL { return main?.add(file: url) ?? () }
        // tabitv://add?url=... fills in the field; the server is then asked
        // what it is, as with a pasted address.
        guard url.scheme == "tabitv", url.host() == "add", let address = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Add this source?")
        alert.informativeText = URL(string: address)?.host() ?? ""
        alert.addButton(withTitle: String(localized: "Add"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard let window = main?.window else { return }
        alert.beginSheetModal(for: window) { [weak self] answer in if answer == .alertFirstButtonReturn { DispatchQueue.main.async { self?.main?.add(address) } } }
    }

    @objc func showSettings(_: Any?) {
        if settings == nil { settings = SettingsWindowController(session: session) }
        settings?.showWindow(nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let session else { return }
        if menu === audioMenu { TrackMenu.addAudio(to: menu, session, header: false) } else { TrackMenu.addSubtitles(to: menu, session, header: false) }
    }
}
