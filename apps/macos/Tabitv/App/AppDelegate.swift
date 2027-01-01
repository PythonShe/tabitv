import AppKit
import TabiCatalog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var session: Session?
    private var main: MainWindowController?
    private var settings: SettingsWindowController?
    private var systemPlayer: SystemPlayer?
    private(set) lazy var updater = Updater { [weak self] in self?.session?.isRunning == true }
    let audioMenu = NSMenu(), subtitleMenu = NSMenu()
    private var pending: [URL] = []

    func applicationWillFinishLaunching(_: Notification) {
        Settings.register()
        for menu in [audioMenu, subtitleMenu] { menu.delegate = self; menu.autoenablesItems = false }
        NSApp.mainMenu = MainMenu.make(delegate: self)
    }

    func applicationDidFinishLaunching(_: Notification) {
        // Another folder, for trying things without touching the real one.
        let directory = ProcessInfo.processInfo.environment["TABITV_DATA"].map { URL(filePath: $0) } ?? URL.applicationSupportDirectory.appending(path: "tabitv")
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.session?.systemDidWake() } }
        Task {
            let catalog: Catalog
            do { catalog = try await Catalog.open(directory) } catch {
                let alert = NSAlert()
                alert.messageText = String(localized: "The channel list cannot be opened.")
                // A full disk or a missing permission is something to act on.
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: String(localized: "Quit"))
                alert.runModal()
                return NSApp.terminate(nil)
            }
            let session = Session(catalog: catalog), controller = MainWindowController(session: session)
            self.session = session
            main = controller
            controller.onClose = { NSApp.terminate(nil) }
            systemPlayer = SystemPlayer(session: session)
            controller.showWindow(nil)
            NSApp.activate()
            session.observe(self) { [updater] in if $0 == .state || $0 == .now { updater?.reminder.offer() } }
            updater?.start()
            await session.load()
            open(pending)
            pending = []
        }
    }

    func applicationDidBecomeActive(_: Notification) { updater?.reminder.offer() }
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool { true }
    func applicationSupportsSecureRestorableState(_: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        main?.prepareToQuit()
        // The provider should see the connection close, but quitting never
        // waits long for it.
        var hasReplied = false
        func reply() {
            guard !hasReplied else { return }
            hasReplied = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { await session.shutDown(); reply() }
        Task { try? await Task.sleep(for: .seconds(1.5)); reply() }
        return .terminateLater
    }

    func application(_: NSApplication, open urls: [URL]) {
        if session?.hasLoadedChannels != true { pending += urls } else { open(urls) }
    }

    private func open(_ urls: [URL]) {
        // Files opened together are added together.
        let files = urls.filter(\.isFileURL)
        if !files.isEmpty { main?.add(files: files) }
        urls.filter { !$0.isFileURL }.forEach(open)
    }

    private func open(_ url: URL) {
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
        guard let session else { return }
        if settings == nil { settings = SettingsWindowController(session: session, updates: updater?.settings) }
        settings?.showWindow(nil)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let session else { return }
        if menu === audioMenu { TrackMenu.addAudio(to: menu, session, header: false) } else { TrackMenu.addSubtitles(to: menu, session, header: false) }
    }
}
