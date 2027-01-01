import AppKit
import Sparkle
import TabiCatalog

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    init(session: Session, updates: SPUUpdater? = nil) {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        var panes: [(NSViewController, String, String)] = [(SourcesPane(session: session), String(localized: "Sources"), "antenna.radiowaves.left.and.right"), (PlaybackPane(session: session), String(localized: "Playback"), "play.rectangle")]
        if let updates { panes.append((UpdatesPane(updates), String(localized: "Updates"), "arrow.down.circle")) }
        for (controller, title, symbol) in panes {
            controller.title = title
            let item = NSTabViewItem(viewController: controller)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        tabs.selectedTabViewItemIndex = min(UserDefaults.standard.integer(forKey: Self.lastPane), tabs.tabViewItems.count - 1)
        window.center()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Closing is as good as Return for what was being typed.
    func windowShouldClose(_ window: NSWindow) -> Bool {
        if let tabs = window.contentViewController as? NSTabViewController { UserDefaults.standard.set(tabs.selectedTabViewItemIndex, forKey: Self.lastPane) }
        return window.makeFirstResponder(nil)
    }

    private static let lastPane = "settingsPane"
}

private final class SourceCell: NSTableCellView {
    override var imageView: NSImageView? { didSet { tint() } }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { tint() } }
    /// Red is hard to see on the colour of a selection.
    private func tint() { imageView?.contentTintColor = backgroundStyle == .emphasized ? .white : .systemRed }
}

/// The sources with add, remove and refresh, and the details of one.
final class SourcesPane: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private let session: Session
    private let table = NSTableView()
    private let buttons = NSSegmentedControl(images: ["plus", "minus", "arrow.clockwise"].map { NSImage(systemSymbolName: $0, accessibilityDescription: nil)! }, trackingMode: .momentary, target: nil, action: nil)
    private let name = NSTextField(), address = NSTextField(), user = NSTextField(), password = NSSecureTextField(), guide = NSTextField()
    private let state = NSTextField(wrappingLabelWithString: "")
    private var form = NSGridView()
    private var sources: [Source] = []
    /// The source in the form. The selection may already be elsewhere when
    /// an edit ends.
    private var shown: Int64?

    init(session: Session) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 640, height: 340)
        session.observe(self) { [weak self] in if $0 == .sources || $0 == .activity { self?.reload() } }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 28
        table.addTableColumn(NSTableColumn(identifier: .init("main")))
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .lineBorder
        buttons.target = self
        buttons.action = #selector(act)
        buttons.segmentStyle = .smallSquare
        for (index, label) in [String(localized: "Add Source"), String(localized: "Remove Source"), String(localized: "Refresh")].enumerated() { buttons.setToolTip(label, forSegment: index) }
        for field in [name, address, user, password, guide] {
            field.delegate = self
            field.target = self
            field.action = #selector(save)
            field.cell?.sendsActionOnEndEditing = true
            field.cell?.isScrollable = true
            field.cell?.usesSingleLineMode = true
        }
        guide.placeholderString = String(localized: "Automatic")
        state.font = .systemFont(ofSize: 12)
        state.textColor = .secondaryLabelColor
        func label(_ text: String) -> NSTextField { let l = NSTextField(labelWithString: text); l.alignment = .right; return l }
        form = NSGridView(views: [
            [label(String(localized: "Name")), name], [label(String(localized: "Address")), address], [label(String(localized: "User Name")), user],
            [label(String(localized: "Password")), password], [label(String(localized: "Guide")), guide], [NSGridCell.emptyContentView, state],
        ])
        for row in 0 ..< 5 {
            guard let field = form.cell(atColumnIndex: 1, rowIndex: row).contentView, let title = form.cell(atColumnIndex: 0, rowIndex: row).contentView else { continue }
            field.setAccessibilityTitleUIElement(title)
        }
        form.column(at: 0).xPlacement = .trailing
        form.column(at: 0).width = 92
        form.rowAlignment = .firstBaseline
        form.rowSpacing = 10
        let root = NSView()
        for view in [scroll, buttons, form] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 20), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20), scroll.widthAnchor.constraint(equalToConstant: 200),
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8), buttons.leadingAnchor.constraint(equalTo: scroll.leadingAnchor), buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
            form.topAnchor.constraint(equalTo: scroll.topAnchor), form.leadingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: 20), form.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
        ])
        view = root
        reload()
    }

    private var selected: Source? { sources.indices.contains(table.selectedRow) ? sources[table.selectedRow] : nil }

    private func reload() {
        guard isViewLoaded else { return }
        let id = selected?.id
        sources = session.sources
        table.reloadData()
        if let index = sources.firstIndex(where: { $0.id == id }) ?? sources.indices.first { table.selectRowIndexes([index], byExtendingSelection: false) }
        showDetails()
    }

    private func showDetails() {
        let source = selected
        if shown != source?.id {
            if [name, address, user, password, guide].contains(where: { $0.currentEditor() != nil }) { view.window?.makeFirstResponder(nil) }
            shown = source?.id
        }
        form.isHidden = source == nil
        buttons.setEnabled(source != nil, forSegment: 1)
        buttons.setEnabled(source != nil && !session.activity.contains(source!.id), forSegment: 2)
        guard let source else { return }
        // Never overwrite what is being typed.
        for (field, value) in [(name, source.name), (address, source.url), (user, source.username ?? ""), (password, source.password ?? ""), (guide, source.customGuideURL ?? "")] where field.currentEditor() == nil { field.stringValue = value }
        form.row(at: 1).isHidden = source.kind == .file
        form.row(at: 2).isHidden = source.kind != .xtream
        form.row(at: 3).isHidden = source.kind != .xtream
        if session.activity.contains(source.id) { state.stringValue = String(localized: "Refreshing") } else if let problem = source.problem { state.stringValue = SourceText.problem(problem) } else {
            state.stringValue = source.refreshedAt.map { String(localized: "Refreshed \($0.formatted(date: .abbreviated, time: .shortened))") } ?? ""
        }
        state.textColor = source.problem == nil || session.activity.contains(source.id) ? .secondaryLabelColor : .systemRed
    }

    func tableViewSelectionDidChange(_: Notification) { showDetails() }
    func numberOfRows(in _: NSTableView) -> Int { sources.count }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("source")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = SourceCell(), label = NSTextField(labelWithString: ""), warning = NSImageView()
            cell.identifier = id
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            warning.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.addSubview(warning)
            cell.textField = label
            cell.imageView = warning
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), label.trailingAnchor.constraint(equalTo: warning.leadingAnchor, constant: -4), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                warning.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2), warning.widthAnchor.constraint(equalToConstant: 16), warning.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        let source = sources[row], problem = session.activity.contains(source.id) ? nil : source.problem.map { SourceText.problem($0) }
        cell.textField?.stringValue = source.name
        cell.imageView?.isHidden = problem == nil
        cell.imageView?.toolTip = problem
        cell.imageView?.setAccessibilityLabel(problem)
        return cell
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        view.window?.makeFirstResponder(nil)
    }

    @objc private func act() {
        view.window?.makeFirstResponder(nil)
        switch buttons.selectedSegment {
        case 0: presentAsSheet(AddSourceSheet(session: session))
        case 1: confirmRemoval()
        default: if let source = selected { Task { [session] in try? await session.refresher.refresh(source.id) } }
        }
    }

    private func confirmRemoval() {
        guard let source = selected, let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Remove \"\(source.name)\"?")
        alert.informativeText = String(localized: "Its channels, favorites and history go with it.")
        alert.addButton(withTitle: String(localized: "Remove")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [session] answer in
            guard answer == .alertFirstButtonReturn else { return }
            if session.now?.sourceID == source.id { session.stop() }
            Task {
                await session.refresher.cancel(source.id)
                try? await session.catalog.remove(source: source.id)
            }
        }
    }

    @objc private func save() {
        guard var source = session.sources.first(where: { $0.id == shown }) else { return }
        let old = source
        func text(_ field: NSTextField) -> String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !text(name).isEmpty { source.name = text(name) }
        if source.kind != .file, !text(address).isEmpty { source.url = text(address) }
        if source.kind == .xtream { source.username = text(user); source.password = password.stringValue }
        source.customGuideURL = text(guide).isEmpty ? nil : text(guide)
        guard source != old else { return }
        let changed = source
        Task { [session] in
            try? await session.catalog.update(changed)
            if changed.url != old.url || changed.username != old.username || changed.password != old.password || changed.customGuideURL != old.customGuideURL { try? await session.refresher.restart(changed.id) }
        }
    }
}

final class PlaybackPane: NSViewController {
    private let session: Session
    private let resume = NSButton(checkboxWithTitle: String(localized: "Open the last channel at launch"), target: nil, action: nil)
    private let enhance = NSButton(checkboxWithTitle: String(localized: "Enhance the picture"), target: nil, action: nil)
    private let smooth = NSButton(checkboxWithTitle: String(localized: "Smooth the motion of film and drama"), target: nil, action: nil)
    private let refresh = NSPopUpButton()
    private static let hours = [3, 6, 12, 24, 72]

    init(session: Session) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 640, height: 176)
        session.observe(self) { [weak self] in if $0 == .state { self?.showPicture() } }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        for button in [resume, enhance, smooth] as [NSControl] { button.target = self; button.action = #selector(save(_:)) }
        for hours in Self.hours { refresh.addItem(withTitle: Duration.seconds(hours * 3600).formatted(.units(allowed: [.days, .hours], width: .wide))) }
        refresh.target = self
        refresh.action = #selector(save(_:))
        let every = NSTextField(labelWithString: String(localized: "Refresh sources every"))
        refresh.setAccessibilityTitleUIElement(every)
        let grid = NSGridView(views: [
            [NSGridCell.emptyContentView, resume], [NSGridCell.emptyContentView, enhance], [NSGridCell.emptyContentView, smooth],
            [every, refresh],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 10
        let root = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(grid)
        NSLayoutConstraint.activate([grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 20), grid.centerXAnchor.constraint(equalTo: root.centerXAnchor)])
        view = root
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        resume.state = Settings.resumesLastChannel ? .on : .off
        showPicture()
        refresh.selectItem(at: Self.hours.firstIndex(of: Settings.refreshHours) ?? 2)
    }

    private func showPicture() {
        enhance.state = session.player.enhances ? .on : .off
        smooth.state = session.player.smoothsMotion ? .on : .off
    }

    /// Saves the one that was changed: a change to the player shows its state
    /// again, which would undo a second one here.
    @objc private func save(_ sender: NSControl) {
        switch sender {
        case enhance: session.toggleEnhance()
        case smooth: session.toggleSmoothMotion()
        case resume: Settings.resumesLastChannel = resume.state == .on
        default: Settings.refreshHours = Self.hours[max(0, refresh.indexOfSelectedItem)]
        }
    }
}

final class UpdatesPane: NSViewController {
    private let updates: SPUUpdater

    init(_ updates: SPUUpdater) {
        self.updates = updates
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 640, height: 88)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let check = NSButton(checkboxWithTitle: String(localized: "Check for updates automatically"), target: nil, action: nil)
        let install = NSButton(checkboxWithTitle: String(localized: "Install updates automatically"), target: nil, action: nil)
        // Sparkle's own window can change the second one too.
        check.bind(.value, to: updates, withKeyPath: #keyPath(SPUUpdater.automaticallyChecksForUpdates))
        install.bind(.value, to: updates, withKeyPath: #keyPath(SPUUpdater.automaticallyDownloadsUpdates))
        install.bind(.enabled, to: updates, withKeyPath: #keyPath(SPUUpdater.allowsAutomaticUpdates))
        let stack = NSStackView(views: [check, install])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20), stack.centerXAnchor.constraint(equalTo: root.centerXAnchor)])
        view = root
    }
}
