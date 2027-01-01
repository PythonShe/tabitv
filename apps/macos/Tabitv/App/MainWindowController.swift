import AppKit
import TabiCatalog
import TabiPlayback

final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation, NSSearchFieldDelegate, NSToolbarItemValidation {
    private let session: Session
    private let split = NSSplitViewController()
    private let list: ChannelListViewController
    private let stage: StageViewController
    private let sidebarItem: NSSplitViewItem
    private let search = NSSearchField()
    private let groupButton = NSButton(), searchButton = NSButton()
    private let refreshSpinner = NSProgressIndicator()
    private let dayButton = NSPopUpButton()
    private var places: NSToolbarItemGroup?
    private var popover: NSPopover?
    private var observers: [NSKeyValueObservation] = []
    private var sidebarWasOpen = true
    private(set) lazy var pip = PictureInPicture(session: session, video: stage.video)

    private static let place = NSToolbarItem.Identifier("place")
    private static let day = NSToolbarItem.Identifier("day"), now = NSToolbarItem.Identifier("now")

    init(session: Session) {
        self.session = session
        list = ChannelListViewController(session: session)
        stage = StageViewController(session: session)
        sidebarItem = NSSplitViewItem(sidebarWithViewController: list)
        sidebarItem.minimumThickness = 260
        sidebarItem.maximumThickness = 380
        sidebarItem.canCollapse = true
        let stageItem = NSSplitViewItem(viewController: stage)
        stageItem.minimumThickness = 500
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(stageItem)
        split.splitView.autosaveName = "main"

        let window = MainWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1280, height: 800))
        window.minSize = NSSize(width: 800, height: 500)
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.onPaste = { [weak self] in self?.pasteSource() ?? false }
        let toolbar = NSToolbar(identifier: "main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [Self.place]
        window.toolbar = toolbar
        addSidebarHeader()
        window.center()
        window.setFrameAutosaveName("main")
        if UserDefaults.standard.object(forKey: "NSSplitView Subview Frames main") == nil {
            window.layoutIfNeeded()
            split.splitView.setPosition(300, ofDividerAt: 0)
        }

        observers.append(sidebarItem.observe(\.isCollapsed) { [weak self] _, _ in MainActor.assumeIsolated { self?.updateImmersive() } })
        pip.onChange = { [weak self] in
            guard let self else { return }
            stage.video.controls.isInPictureInPicture = pip.isActive
            updateVisibility()
        }
        stage.video.onControls = { [weak self] in self?.setTitleBar(visible: $0) }
        list.onOpenSeries = { [weak self] series in
            guard let self else { return }
            self.session.show(.library)
            self.stage.library.open(series)
        }
        list.onSearchDone = { [weak self] in self?.endSearch() }
        session.observe(self) { [weak self] in self?.handle($0) }
        updateTitle()
        window.initialFirstResponder = list.keyView
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { MainWindow.edit(with: $0, in: $0.window) ? nil : $0 }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: Events

    private func handle(_ event: Session.Event) {
        switch event {
        case .now:
            updateTitle()
            updateAwake()
            if session.now == nil { setTitleBar(visible: true) }
        case .programme: updateTitle()
        case .state: updateAwake()
        case .place:
            places?.setSelected(true, at: session.place.rawValue)
            if isFullScreen, session.place == .watch { sidebarItem.isCollapsed = true }
            updateTitle()
            updateImmersive()
            updateGuideItems()
            switch session.place {
            case .watch: window?.makeFirstResponder(list.keyView)
            case .guide:
                stage.guide.onDay = { [weak self] in self?.showDay($0) }
                window?.makeFirstResponder(stage.guide.keyView)
            case .library: window?.makeFirstResponder(stage.library.keyView)
            }
        case .channels:
            groupButton.title = session.selectionName
            groupButton.toolTip = session.selectionName
            groupButton.setAccessibilityValue(session.selectionName)
        case .activity: showActivity()
        case .aspect: updateImmersive()
        case .sources: updatePlaces()
        default: break
        }
    }

    private func updateTitle() {
        guard let window else { return }
        switch session.now {
        case .channel(let c): window.title = c.name; window.subtitle = session.programme?.title ?? ""
        case .recording(let c, let p): window.title = c.name; window.subtitle = p.title
        case .movie(let m): window.title = m.name; window.subtitle = ""
        case .episode(let e, let s): window.title = s.name; window.subtitle = e.title
        case nil: window.title = session.place.title; window.subtitle = ""
        }
    }

    // MARK: Layout modes

    private var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) == true }

    private func updateImmersive() {
        guard let window else { return }
        let isImmersive = session.place == .watch && (sidebarItem.isCollapsed || isFullScreen)
        stage.isImmersive = isImmersive
        window.titlebarAppearsTransparent = isImmersive
        if isImmersive, !isFullScreen, session.now != nil {
            window.contentAspectRatio = NSSize(width: session.player.aspect, height: 1)
        } else {
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
        }
        setTitleBar(visible: !isImmersive || stage.video.showsControls || session.now == nil)
    }

    /// Over the picture the title bar comes and goes with the controls.
    private func setTitleBar(visible: Bool) {
        guard let window, let bar = window.standardWindowButton(.closeButton)?.superview?.superview else { return }
        let shown = visible || !stage.isImmersive || isFullScreen
        guard bar.alphaValue != (shown ? 1 : 0) else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : shown ? 0.15 : 0.25
            bar.animator().alphaValue = shown ? 1 : 0
        }
    }

    func window(_: NSWindow, willUseFullScreenPresentationOptions options: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions { [.fullScreen, .autoHideToolbar, .autoHideMenuBar] }

    func windowWillEnterFullScreen(_: Notification) {
        sidebarWasOpen = !sidebarItem.isCollapsed
        window?.contentResizeIncrements = NSSize(width: 1, height: 1)
        if session.place == .watch { sidebarItem.isCollapsed = true }
    }

    /// The list only stepped aside for full screen; it comes back next time.
    func prepareToQuit() { if isFullScreen, sidebarWasOpen { sidebarItem.isCollapsed = false } }

    /// The window is the app: with it goes the sound, whatever else is open.
    func windowWillClose(_: Notification) { onClose?() }
    var onClose: (() -> Void)?

    func windowDidEnterFullScreen(_: Notification) { updateImmersive(); stage.video.controls.update() }

    func windowDidExitFullScreen(_: Notification) { leftFullScreen() }
    func windowDidFailToEnterFullScreen(_: NSWindow) { leftFullScreen() }

    private func leftFullScreen() {
        if sidebarWasOpen { sidebarItem.isCollapsed = false }
        updateImmersive()
        stage.video.controls.update()
    }

    // MARK: Visibility and sleep

    private var awake: (any NSObjectProtocol)?

    func windowDidChangeOcclusionState(_: Notification) { updateVisibility() }

    private func updateVisibility() {
        let isVisible = window?.occlusionState.contains(.visible) == true
        session.player.setVisible(isVisible || pip.needsPictures)
        updateAwake()
    }

    /// The display stays on while someone can be watching.
    private func updateAwake() {
        let isWatching = (window?.occlusionState.contains(.visible) == true || pip.isActive) && {
            switch session.state { case .playing, .buffering, .opening: true; default: false }
        }()
        if isWatching, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Playing video")
        } else if !isWatching, let old = awake {
            ProcessInfo.processInfo.endActivity(old)
            awake = nil
        }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.place, .flexibleSpace, Self.now, Self.day]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar _: Bool) -> NSToolbarItem? {
        switch id {
        case Self.place:
            let names = Session.Place.allCases.map(\.title)
            let images = ["play.tv", "calendar.day.timeline.left", "film.stack"].enumerated().map { NSImage(systemSymbolName: $1, accessibilityDescription: names[$0]) ?? NSImage() }
            let item = NSToolbarItemGroup(itemIdentifier: id, images: images, selectionMode: .selectOne, labels: names, target: self, action: #selector(placeChanged(_:)))
            for (sub, name) in zip(item.subitems, names) { sub.toolTip = name }
            item.role = .tabs
            item.setSelected(true, at: session.place.rawValue)
            item.label = String(localized: "View")
            places = item
            updatePlaces()
            return item
        case Self.now:
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: "clock", accessibilityDescription: String(localized: "Now"))
            item.label = String(localized: "Now")
            item.toolTip = String(localized: "Now")
            item.isBordered = true
            item.target = self
            item.action = #selector(showNow(_:))
            item.isHidden = session.place != .guide
            return item
        case Self.day:
            let item = NSToolbarItem(itemIdentifier: id)
            dayButton.target = self
            dayButton.action = #selector(dayChosen)
            dayButton.setAccessibilityLabel(String(localized: "Day"))
            dayButton.widthAnchor.constraint(equalToConstant: 130).isActive = true
            item.view = dayButton
            item.label = String(localized: "Day")
            item.isHidden = session.place != .guide
            return item
        default: return nil
        }
    }

    func validateToolbarItem(_: NSToolbarItem) -> Bool { true }

    /// Without a source there is nothing to switch between.
    private func updatePlaces() {
        guard let places else { return }
        places.autovalidates = false
        for item in [places] + places.subitems { item.autovalidates = false; item.isEnabled = !session.sources.isEmpty }
    }

    private func updateGuideItems() {
        for item in window?.toolbar?.items ?? [] where [Self.now, Self.day].contains(item.itemIdentifier) { item.isHidden = session.place != .guide }
    }

    @objc private func placeChanged(_ sender: NSToolbarItemGroup) { session.show(Session.Place(rawValue: sender.selectedIndex) ?? .watch) }

    private func showDay(_ day: Date) {
        let start = GuideStyle.dayStart(.now)
        let days = GuideGridView.days.map { start.addingTimeInterval(Double($0) * 86400) }
        if dayButton.numberOfItems != days.count || dayButton.itemArray.first?.representedObject as? Date != days.first {
            dayButton.removeAllItems()
            for d in days {
                dayButton.addItem(withTitle: d.formatted(.dateTime.month(.defaultDigits).day().weekday(.abbreviated)))
                dayButton.lastItem?.representedObject = d
            }
        }
        dayButton.selectItem(at: days.firstIndex { abs($0.timeIntervalSince(day)) < 43200 } ?? 0)
    }

    @objc private func dayChosen() { if let day = dayButton.selectedItem?.representedObject as? Date { stage.guide.go(toDay: day) } }

    // MARK: Groups

    @objc func pickGroup(_: Any?) {
        if popover?.isShown == true { return popover!.close() }
        // The results are not of any group.
        if isSearching { endSearch() }
        if sidebarItem.isCollapsed { sidebarItem.isCollapsed = false; window?.layoutIfNeeded() }
        let picker = GroupPicker(session: session), next = NSPopover()
        next.behavior = .transient
        next.contentViewController = picker
        picker.onDone = { [weak next] in next?.close() }
        popover = next
        next.show(relativeTo: groupButton.bounds, of: groupButton, preferredEdge: .maxY)
    }

    // MARK: Search

    /// The group stands over its list. A search goes through all of them, so
    /// its field takes the same row instead of one more.
    private func addSidebarHeader() {
        groupButton.title = session.selectionName
        groupButton.toolTip = session.selectionName
        groupButton.bezelStyle = .push
        groupButton.controlSize = .large
        groupButton.image = Self.arrows
        groupButton.imagePosition = .imageTrailing
        groupButton.imageHugsTitle = false
        groupButton.alignment = .left
        groupButton.lineBreakMode = .byTruncatingTail
        groupButton.target = self
        groupButton.action = #selector(pickGroup(_:))
        groupButton.setAccessibilityLabel(String(localized: "Group"))
        groupButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: String(localized: "Search"))
        searchButton.imagePosition = .imageOnly
        searchButton.bezelStyle = .push
        searchButton.borderShape = .circle
        searchButton.controlSize = .large
        searchButton.toolTip = String(localized: "Search")
        searchButton.target = self
        searchButton.action = #selector(find(_:))
        search.isHidden = true
        search.placeholderString = String(localized: "Search")
        search.delegate = self
        search.controlSize = .large
        search.sendsSearchStringImmediately = true
        search.sendsWholeSearchString = false
        search.target = self
        search.action = #selector(searchChanged)
        refreshSpinner.style = .spinning
        refreshSpinner.controlSize = .small
        refreshSpinner.isDisplayedWhenStopped = false
        let bar = NSView()
        for view in [groupButton, searchButton, search, refreshSpinner] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false }
        for view in [groupButton, searchButton, search] as [NSView] { bar.addSubview(view) }
        groupButton.addSubview(refreshSpinner)
        NSLayoutConstraint.activate([
            groupButton.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10), groupButton.trailingAnchor.constraint(equalTo: searchButton.leadingAnchor, constant: -8),
            groupButton.topAnchor.constraint(equalTo: bar.topAnchor, constant: 4), groupButton.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -8),
            searchButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10), searchButton.centerYAnchor.constraint(equalTo: groupButton.centerYAnchor),
            searchButton.heightAnchor.constraint(equalTo: groupButton.heightAnchor), searchButton.widthAnchor.constraint(equalTo: searchButton.heightAnchor),
            search.leadingAnchor.constraint(equalTo: groupButton.leadingAnchor), search.trailingAnchor.constraint(equalTo: searchButton.trailingAnchor),
            search.centerYAnchor.constraint(equalTo: groupButton.centerYAnchor),
            refreshSpinner.centerXAnchor.constraint(equalTo: groupButton.trailingAnchor, constant: -19), refreshSpinner.centerYAnchor.constraint(equalTo: groupButton.centerYAnchor),
        ])
        let accessory = NSSplitViewItemAccessoryViewController()
        accessory.view = bar
        sidebarItem.addTopAlignedAccessoryViewController(accessory)
    }

    private static let arrows = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold)) ?? NSImage()
    private static let noArrows = NSImage(size: arrows.size, flipped: false) { _ in true }

    /// The spinner stands where the arrows were, so it never covers the name.
    private func showActivity() {
        groupButton.image = session.activity.isEmpty ? Self.arrows : Self.noArrows
        if session.activity.isEmpty { refreshSpinner.stopAnimation(nil) } else { refreshSpinner.startAnimation(nil) }
    }

    private(set) var isSearching = false {
        didSet {
            search.isHidden = !isSearching
            groupButton.isHidden = isSearching
            searchButton.isHidden = isSearching
        }
    }

    @objc private func searchChanged() {
        list.search(search.stringValue)
        // The cancel button leaves the search, with the focus or without it.
        // Deleting the text does not: somebody is about to type again.
        if search.currentEditor() == nil { leaveEmptySearch() } else if search.stringValue.isEmpty, NSApp.currentEvent?.type == .leftMouseUp { endSearch() }
    }

    func controlTextDidChange(_: Notification) { list.search(search.stringValue) }
    func controlTextDidEndEditing(_: Notification) { leaveEmptySearch() }

    private func leaveEmptySearch() { if search.stringValue.isEmpty { isSearching = false } }

    private func endSearch() {
        search.stringValue = ""
        list.search("")
        window?.makeFirstResponder(list.keyView)
        isSearching = false
    }

    func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): list.openFirstResult()
        case #selector(NSResponder.moveDown(_:)): list.focusResults()
        case #selector(NSResponder.cancelOperation(_:)): endSearch()
        default: return false
        }
        return true
    }

    // MARK: Keys

    /// Everything that is no menu shortcut. By key code, because a Japanese
    /// input method turns the letters into kana.
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control])
        guard flags.isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 49: session.togglePause(); stage.video.pointerMoved()
        case 126, 116: session.step(-1)
        case 125, 121: session.step(1)
        case 123: session.skip(-10); stage.video.pointerMoved()
        case 124: session.skip(10); stage.video.pointerMoved()
        case 51: session.backToLastChannel()
        case 46: session.toggleMute(); stage.video.pointerMoved()
        case 3: window?.toggleFullScreen(nil)
        case 35: togglePictureInPicture(nil)
        case 36, 76: if !stage.video.commitNumber() { session.show(.watch) }
        case 53: escape()
        default:
            // The number row and the keypad.
            if let digit = event.charactersIgnoringModifiers.flatMap({ Int($0.precomposedStringWithCompatibilityMapping) }), (0 ... 9).contains(digit) { stage.video.enter(digit: digit) } else { super.keyDown(with: event) }
        }
    }

    private func escape() {
        if stage.video.cancelNumber() { return }
        if isSearching, window?.firstResponder === list.keyView { return endSearch() }
        if session.place != .watch { return session.show(.watch) }
        if isFullScreen { window?.toggleFullScreen(nil) }
    }

    // MARK: Actions

    // What these did shows in the controls.
    @objc func togglePlay(_: Any?) { session.togglePause(); stage.video.pointerMoved() }
    @objc func skipBack(_: Any?) { session.skip(-10); stage.video.pointerMoved() }
    @objc func skipForward(_: Any?) { session.skip(10); stage.video.pointerMoved() }
    @objc func goLive(_: Any?) { session.goLive(); stage.video.pointerMoved() }
    @objc func toggleMute(_: Any?) { session.toggleMute(); stage.video.pointerMoved() }
    @objc func volumeUp(_: Any?) { session.setVolume(min(1, session.player.volume + 0.0625)); stage.video.pointerMoved() }
    @objc func volumeDown(_: Any?) { session.setVolume(max(0, session.player.volume - 0.0625)); stage.video.pointerMoved() }
    @objc func toggleEnhance(_: Any?) { session.toggleEnhance() }
    @objc func toggleSmoothMotion(_: Any?) { session.toggleSmoothMotion() }
    @objc func togglePictureInPicture(_: Any?) { pip.toggle() }
    @objc func channelUp(_: Any?) { session.step(-1) }
    @objc func channelDown(_: Any?) { session.step(1) }
    @objc func lastChannel(_: Any?) { session.backToLastChannel() }
    @objc func toggleFavorite(_: Any?) {
        guard let id = session.now?.channel?.id else { return }
        Task { if let channel = try? await session.catalog.channel(id) { session.toggleFavorite(channel) } }
    }

    @objc func showWatch(_: Any?) { session.show(.watch) }
    @objc func showGuide(_: Any?) { session.show(.guide) }
    @objc func showLibrary(_: Any?) { session.show(.library) }
    @objc func showNow(_: Any?) { session.show(.guide); stage.guide.goToNow() }
    @objc func previousDay(_: Any?) { stage.guide.step(days: -1) }
    @objc func nextDay(_: Any?) { stage.guide.step(days: 1) }
    @objc func zoomInGuide(_: Any?) { stage.guide.zoom(1) }
    @objc func zoomOutGuide(_: Any?) { stage.guide.zoom(-1) }

    @objc func find(_: Any?) {
        popover?.close()
        if sidebarItem.isCollapsed { sidebarItem.animator().isCollapsed = false }
        // Taking the focus again would end the editing, and an empty search
        // with it.
        if isSearching, let editor = search.currentEditor() { return editor.selectAll(nil) }
        isSearching = true
        window?.makeFirstResponder(search)
    }

    @objc func refreshSources(_: Any?) { for source in session.sources { Task { try? await session.refresher.refresh(source.id) } } }

    @objc func addSource(_: Any?) {
        if let welcome = stage.welcomeView { return welcome.focus() }
        contentViewController?.presentAsSheet(AddSourceSheet(session: session))
    }

    func add(_ text: String) {
        sourceView().take(text)
    }

    func add(files: [URL]) { sourceView().take(files: files) }

    /// The one on screen, or a new one.
    private func sourceView() -> AddSourceView {
        if let welcome = stage.welcomeView { return welcome }
        // Settings has one too.
        if let open = NSApp.windows.lazy.filter(\.isVisible).compactMap({ $0.contentViewController as? AddSourceSheet }).first { return open.content }
        let sheet = AddSourceSheet(session: session)
        contentViewController?.presentAsSheet(sheet)
        return sheet.content
    }

    @objc func openDocument(_: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.m3uPlaylist, .text, .gzip]
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] in if $0 == .OK, let url = panel.url { self?.add(files: [url]) } }
    }

    /// Pasting an address anywhere adds it.
    private func pasteSource() -> Bool {
        guard let text = NSPasteboard.general.string(forType: .string), text.contains("://"), window?.attachedSheet == nil else { return false }
        add(text)
        return true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let player = session.player, isOn = session.now != nil
        // A sheet asks for its own keys.
        if window?.attachedSheet != nil { return false }
        switch item.action {
        case #selector(togglePlay(_:)):
            item.title = session.isRunning ? String(localized: "Pause") : String(localized: "Play")
            return isOn
        case #selector(skipBack(_:)), #selector(skipForward(_:)): return session.canSeek
        case #selector(goLive(_:)): return session.now?.channel != nil && !session.isAtLiveEdge
        case #selector(toggleMute(_:)): item.state = session.isSilent ? .on : .off
        case #selector(toggleEnhance(_:)): item.state = player.enhances ? .on : .off
        case #selector(toggleSmoothMotion(_:)): item.state = player.smoothsMotion ? .on : .off
        case #selector(togglePictureInPicture(_:)):
            item.title = pip.isActive ? String(localized: "Exit Picture in Picture") : String(localized: "Picture in Picture")
            return isOn
        case #selector(lastChannel(_:)): return session.hasLastChannel
        case #selector(channelUp(_:)), #selector(channelDown(_:)): return !session.channels.isEmpty
        case #selector(toggleFavorite(_:)):
            let id = session.now?.channel?.id
            let isFavorite = session.now?.channel?.isFavorite ?? false
            item.title = isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")
            return id != nil
        case #selector(showWatch(_:)), #selector(showGuide(_:)), #selector(showLibrary(_:)):
            let place: Session.Place = item.action == #selector(showWatch(_:)) ? .watch : item.action == #selector(showGuide(_:)) ? .guide : .library
            item.state = session.place == place ? .on : .off
            return !session.sources.isEmpty
        case #selector(showNow(_:)): return !session.sources.isEmpty
        case #selector(previousDay(_:)), #selector(nextDay(_:)), #selector(zoomInGuide(_:)), #selector(zoomOutGuide(_:)): return session.place == .guide
        case #selector(refreshSources(_:)): return !session.sources.isEmpty && session.activity.isEmpty
        default: break
        }
        return true
    }
}

final class MainWindow: NSWindow {
    var onPaste: (() -> Bool)?

    /// The menu has the arrows and Delete for the player. While typing they
    /// move the insertion point and delete, as everywhere else, and that
    /// goes for sheets and popovers too.
    static func edit(with event: NSEvent, in window: NSWindow?) -> Bool {
        let keys = [NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSLeftArrowFunctionKey, NSRightArrowFunctionKey, 8, 127]
        guard !event.modifierFlags.isDisjoint(with: [.command, .option]), let editor = window?.firstResponder as? NSTextView,
              let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value, keys.contains(Int(key)) else { return false }
        editor.keyDown(with: event)
        return true
    }

    @objc func paste(_: Any?) { if onPaste?() != true { NSSound.beep() } }

    /// Beeps mean a key did nothing; unhandled letters are not worth one.
    override func noResponder(for selector: Selector) { if selector != #selector(keyDown(with:)) { super.noResponder(for: selector) } }
}
