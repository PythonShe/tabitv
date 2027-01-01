import AppKit

@MainActor
enum MainMenu {
    static func make(delegate: AppDelegate) -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            let holder = NSMenuItem()
            holder.submenu = menu
            main.addItem(holder)
            return menu
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ flags: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = key.isEmpty ? [] : flags
            i.target = target
            return i
        }
        func key(_ code: Int) -> String { String(UnicodeScalar(code)!) }
        typealias W = MainWindowController
        let up = key(NSUpArrowFunctionKey), down = key(NSDownArrowFunctionKey), left = key(NSLeftArrowFunctionKey), right = key(NSRightArrowFunctionKey)

        let services = NSMenuItem(title: String(localized: "Services"), action: nil, keyEquivalent: "")
        services.submenu = NSMenu()
        NSApp.servicesMenu = services.submenu
        let update = item(String(localized: "Check for Updates\u{2026}"), nil)
        delegate.updater?.connect(update)
        update.isHidden = delegate.updater == nil
        _ = add("tabitv", [
            item(String(localized: "About tabitv"), #selector(NSApplication.orderFrontStandardAboutPanel(_:))), update, .separator(),
            item(String(localized: "Settings\u{2026}"), #selector(AppDelegate.showSettings(_:)), ",", target: delegate), .separator(), services, .separator(),
            item(String(localized: "Hide tabitv"), #selector(NSApplication.hide(_:)), "h"), item(String(localized: "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            item(String(localized: "Quit tabitv"), #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = add(String(localized: "File"), [
            item(String(localized: "Add Source\u{2026}"), #selector(W.addSource(_:)), "n"), item(String(localized: "Open File\u{2026}"), #selector(W.openDocument(_:)), "o"), .separator(),
            item(String(localized: "Refresh Sources"), #selector(W.refreshSources(_:)), "r"), .separator(), item(String(localized: "Close"), #selector(NSWindow.performClose(_:)), "w"),
        ])
        _ = add(String(localized: "Edit"), [
            item(String(localized: "Undo"), Selector(("undo:")), "z"), item(String(localized: "Redo"), Selector(("redo:")), "z", [.command, .shift]), .separator(),
            item(String(localized: "Cut"), #selector(NSText.cut(_:)), "x"), item(String(localized: "Copy"), #selector(NSText.copy(_:)), "c"), item(String(localized: "Paste"), #selector(NSText.paste(_:)), "v"),
            item(String(localized: "Select All"), #selector(NSText.selectAll(_:)), "a"), .separator(), item(String(localized: "Find\u{2026}"), #selector(W.find(_:)), "f"),
        ])
        _ = add(String(localized: "View"), [
            item(String(localized: "Watch"), #selector(W.showWatch(_:)), "1"), item(String(localized: "Guide"), #selector(W.showGuide(_:)), "2"), item(String(localized: "Library"), #selector(W.showLibrary(_:)), "3"), .separator(),
            item(String(localized: "Now"), #selector(W.showNow(_:)), "t"), item(String(localized: "Previous Day"), #selector(W.previousDay(_:)), left, .option), item(String(localized: "Next Day"), #selector(W.nextDay(_:)), right, .option),
            item(String(localized: "Zoom In"), #selector(W.zoomInGuide(_:)), "+"), item(String(localized: "Zoom Out"), #selector(W.zoomOutGuide(_:)), "-"), .separator(),
            item(String(localized: "Groups"), #selector(W.pickGroup(_:)), "g", [.command, .control]),
            item(String(localized: "Show Sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]), item(String(localized: "Enter Full Screen"), #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        let audio = NSMenuItem(title: String(localized: "Audio"), action: nil, keyEquivalent: ""), subtitles = NSMenuItem(title: String(localized: "Subtitles"), action: nil, keyEquivalent: "")
        audio.submenu = delegate.audioMenu
        subtitles.submenu = delegate.subtitleMenu
        _ = add(String(localized: "Playback"), [
            // Space itself belongs to whatever has the focus.
            item(String(localized: "Play"), #selector(W.togglePlay(_:)), "p", [.command, .option]), item(String(localized: "Back 10 Seconds"), #selector(W.skipBack(_:)), left, .command),
            item(String(localized: "Forward 10 Seconds"), #selector(W.skipForward(_:)), right, .command), item(String(localized: "Go to Live"), #selector(W.goLive(_:)), "l"), .separator(), audio, subtitles, .separator(),
            item(String(localized: "Volume Up"), #selector(W.volumeUp(_:)), up), item(String(localized: "Volume Down"), #selector(W.volumeDown(_:)), down), item(String(localized: "Mute"), #selector(W.toggleMute(_:)), "m", [.command, .control]), .separator(),
            item(String(localized: "Picture in Picture"), #selector(W.togglePictureInPicture(_:)), "p", [.command, .control]), item(String(localized: "Enhance Picture"), #selector(W.toggleEnhance(_:)), "e", [.command, .control]),
            item(String(localized: "Smooth Motion"), #selector(W.toggleSmoothMotion(_:))),
        ])
        _ = add(String(localized: "Channel"), [
            item(String(localized: "Previous Channel"), #selector(W.channelUp(_:)), up, [.command, .option]), item(String(localized: "Next Channel"), #selector(W.channelDown(_:)), down, [.command, .option]),
            item(String(localized: "Last Channel"), #selector(W.lastChannel(_:)), "\u{8}"), .separator(), item(String(localized: "Add to Favorites"), #selector(W.toggleFavorite(_:)), "d"),
        ])
        NSApp.windowsMenu = add(String(localized: "Window"), [
            item(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"), item(String(localized: "Zoom"), #selector(NSWindow.performZoom(_:))), .separator(),
            item(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.helpMenu = add(String(localized: "Help"), [])
        return main
    }
}
