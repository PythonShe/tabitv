import AppKit
import TabiCatalog

/// The channels of the selected group, or what a search found.
final class ChannelListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private enum Row {
        case header(String)
        case channel(Channel)
        case broadcast(SearchResults.Broadcast)
        case movie(Movie)
        case series(Series)

        var isHeader: Bool { if case .header = self { true } else { false } }
        var channel: Channel? { if case .channel(let c) = self { c } else { nil } }
    }

    /// The list stays the session's own array: a copy of 50,000 rows for each
    /// refresh would hold up the main thread.
    private enum Rows: RandomAccessCollection {
        case channels([Channel])
        case results([Row])

        var startIndex: Int { 0 }
        var endIndex: Int { switch self { case .channels(let list): list.count; case .results(let list): list.count } }
        subscript(index: Int) -> Row { switch self { case .channels(let list): .channel(list[index]); case .results(let list): list[index] } }

        func index(of channel: Int64) -> Int? {
            switch self {
            case .channels(let list): list.firstIndex { $0.id == channel }
            case .results(let list): list.firstIndex { $0.channel?.id == channel }
            }
        }

        func isSame(as list: [Channel]) -> Bool { if case .channels(let shown) = self { shown == list } else { false } }
    }

    private let session: Session
    private let table = KeyTableView()
    private let scroll = NSScrollView()
    private let empty = NSTextField(labelWithString: "")
    private var rows = Rows.channels([])
    private var programmes: [Int64: Programme] = [:]
    private var fetch: Task<Void, Never>?
    private var search: Task<Void, Never>?
    private var query = ""
    /// What `rows` answers; empty for the list itself.
    private var shownQuery = ""
    private var shownSelection: Catalog.Selection?
    private var opensFirstResult = false
    /// Where the list stood when a search took its place.
    private var place: (selection: Catalog.Selection?, origin: CGPoint)?
    private var details: NSPopover?
    private var isSelectingInCode = false
    var onOpenSeries: ((Series) -> Void)?
    /// Something was chosen from the results with Return or a click.
    var onSearchDone: (() -> Void)?

    init(session: Session) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
        session.observe(self) { [weak self] in self?.handle($0) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = .custom
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.allowsTypeSelect = false
        table.allowsEmptySelection = true
        table.floatsGroupRows = false
        table.usesAutomaticRowHeights = false
        table.rowHeight = 52
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.setAccessibilityLabel(String(localized: "Channels"))
        table.onReturn = { [weak self] in self?.openSelectedResult() ?? false }
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        empty.isHidden = true
        empty.maximumNumberOfLines = 3
        empty.lineBreakMode = .byWordWrapping
        empty.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let root = NSView()
        for view in [scroll, empty] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            empty.centerXAnchor.constraint(equalTo: root.centerXAnchor), empty.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            empty.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16), empty.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
        ])
        view = root
    }

    var keyView: NSView { table }

    // MARK: Content

    private func handle(_ event: Session.Event) {
        guard isViewLoaded else { return }
        switch event {
        case .channels: if query.isEmpty { showChannels() }
        case .now:
            // What was just chosen matters more than where the list stood.
            place = nil
            selectCurrent(scroll: true)
        case .favorites: refreshFavorites()
        case .guide, .minute: fetchProgrammes(all: true)
        case .sources, .activity: updateEmpty()
        default: break
        }
    }

    private func showChannels() {
        // A refresh leaves the list where it is; another group starts at
        // its top.
        let isSame = shownQuery.isEmpty && shownSelection == session.selection
        let kept = isSame ? scroll.contentView.bounds.origin : place?.selection == session.selection ? place?.origin : nil
        place = nil
        shownQuery = ""
        shownSelection = session.selection
        if isSame, rows.isSame(as: session.channels) {
            updateEmpty()
            return fetchProgrammes(all: true)
        }
        rows = .channels(session.channels)
        table.reloadData()
        if let kept { table.scroll(kept) } else { scrollToTop() }
        updateEmpty()
        selectCurrent(scroll: kept == nil)
        fetchProgrammes(all: true)
    }

    private func scrollToTop() {
        scroll.contentView.scroll(to: CGPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func updateEmpty() {
        let text: String? = if !rows.isEmpty { nil } else if !query.isEmpty { String(localized: "No Results") } else if !session.hasLoadedChannels || session.sources.isEmpty { nil }
        else { switch session.selection { case .favorites: String(localized: "No Favorites"); case .recents: String(localized: "No Recents"); default:
            // The welcome view is gone by now, so trouble with the first
            // source shows up here.
            !session.activity.isEmpty ? nil : session.sources.lazy.compactMap(\.problem).first.map { SourceText.problem($0) } ?? String(localized: "No Channels") } }
        empty.stringValue = text ?? ""
        empty.isHidden = text == nil
    }

    private func selectCurrent(scroll: Bool) {
        let id = session.now?.channel?.id
        let index = id.flatMap(rows.index(of:))
        isSelectingInCode = true
        if let index {
            if table.selectedRow != index { table.selectRowIndexes([index], byExtendingSelection: false) }
            if scroll { table.scrollRowToVisible(index) }
        } else { table.deselectAll(nil) }
        isSelectingInCode = false
    }

    /// Stars change in place; the list itself stays.
    private func refreshFavorites() {
        Task {
            guard let favorites = try? await session.catalog.channels(in: .favorites) else { return }
            let ids = Set(favorites.map(\.id))
            var changed = IndexSet()
            switch rows {
            case .channels(var list):
                for index in list.indices where list[index].isFavorite != ids.contains(list[index].id) {
                    list[index].isFavorite.toggle()
                    changed.insert(index)
                }
                rows = .channels(list)
            case .results(var list):
                for (index, row) in list.enumerated() {
                    guard case .channel(var channel) = row, channel.isFavorite != ids.contains(channel.id) else { continue }
                    channel.isFavorite.toggle()
                    list[index] = .channel(channel)
                    changed.insert(index)
                }
                rows = .results(list)
            }
            table.reloadData(forRowIndexes: changed, columnIndexes: [0])
        }
    }

    @objc private func scrolled() { fetchProgrammes(all: false) }

    /// Looks up what is on for the rows on screen and nothing else.
    private func fetchProgrammes(all: Bool) {
        fetch?.cancel()
        fetch = Task {
            if !all { try? await Task.sleep(for: .milliseconds(60)) }
            guard !Task.isCancelled else { return }
            var range = Range(table.rows(in: table.visibleRect)) ?? 0 ..< 0
            // A few more, so that slow scrolling never shows an empty line.
            range = max(0, range.lowerBound - 10) ..< min(rows.count, range.upperBound + 10)
            let ids = rows[range].compactMap(\.channel).filter { $0.hasGuide && (all || programmes[$0.id].map { $0.stop <= .now } ?? true) }.map(\.id)
            guard !ids.isEmpty, let found = try? await session.catalog.nowAndNext(ids), !Task.isCancelled else { return }
            for id in ids { programmes[id] = found[id]?.now }
            let now = Date.now
            let visible = table.rows(in: table.visibleRect)
            for index in visible.lowerBound ..< min(visible.upperBound, rows.count) {
                guard let channel = rows[index].channel, let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) as? ChannelRowView else { continue }
                cell.show(programmes[channel.id], at: now)
            }
        }
    }

    // MARK: Search

    func search(_ text: String) {
        let next = text.trimmingCharacters(in: .whitespaces)
        // The field reports a change more than once.
        guard next != query else { return }
        query = next
        opensFirstResult = false
        search?.cancel()
        details?.close()
        guard !query.isEmpty else { return showChannels() }
        search = Task {
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let results = try? await session.catalog.search(query), !Task.isCancelled else { return }
            var rows: [Row] = []
            func add(_ title: String, _ items: [Row]) { if !items.isEmpty { rows += [.header(title)] + items } }
            add(String(localized: "Channels"), results.channels.map(Row.channel))
            add(String(localized: "Programs"), results.broadcasts.map(Row.broadcast))
            add(String(localized: "Movies"), results.movies.map(Row.movie))
            add(String(localized: "Series"), results.series.map(Row.series))
            if shownQuery.isEmpty { place = (shownSelection, scroll.contentView.bounds.origin) }
            self.rows = .results(rows)
            shownQuery = query
            isSelectingInCode = true
            table.reloadData()
            table.deselectAll(nil)
            isSelectingInCode = false
            scrollToTop()
            updateEmpty()
            fetchProgrammes(all: true)
            if opensFirstResult { openFirstResult() }
        }
    }

    /// Return in the search field takes the best match.
    func openFirstResult() {
        guard !query.isEmpty else { return }
        // Faster than the search: open once it has answered.
        guard shownQuery == query else { return opensFirstResult = true }
        opensFirstResult = false
        guard let index = rows.firstIndex(where: { !$0.isHeader }) else { return }
        choose(index)
    }

    /// Ends the search first: opening a series moves the focus there.
    private func choose(_ index: Int) {
        if showUpcoming(index) { return }
        let row = rows[index]
        onSearchDone?()
        open(row, at: .now)
    }

    func name(at row: Int) -> String? { if case .channel(let channel) = rows[row] { channel.name } else { nil } }

    private func openSelectedResult() -> Bool {
        guard !shownQuery.isEmpty, rows.indices.contains(table.selectedRow) else { return false }
        choose(table.selectedRow)
        return true
    }

    func focusResults() {
        view.window?.makeFirstResponder(table)
        if table.selectedRow < 0, let first = rows.firstIndex(where: { !$0.isHeader }) { table.selectRowIndexes([first], byExtendingSelection: false) }
    }

    // MARK: Choosing

    /// The channel shows something else until then, so there is only something
    /// to read.
    private func showUpcoming(_ index: Int) -> Bool {
        guard rows.indices.contains(index), case .broadcast(let hit) = rows[index], hit.programme.start > .now else { return false }
        details?.close()
        table.scrollRowToVisible(index)
        details = ProgrammeDetailViewController.show(hit.programme, hit.channel, beside: table.rect(ofRow: index), of: table)
        return true
    }

    private func open(_ row: Row, at delay: Session.TuneDelay) {
        switch row {
        case .header: break
        case .channel(let channel): session.play(channel, at: delay)
        case .broadcast(let hit): session.play(hit.channel, at: delay)
        case .movie(let movie): session.play(movie)
        case .series(let series): onOpenSeries?(series)
        }
    }

    @objc private func clicked() {
        guard rows.indices.contains(table.clickedRow) else { return }
        let row = rows[table.clickedRow]
        if showUpcoming(table.clickedRow) { return }
        // Choosing the channel that is on again goes back to its picture.
        if case .channel(let channel) = row, case .channel(let current) = session.now, current.id == channel.id {
            if case .failed = session.state { session.retry() }
            session.show(.watch)
        } else { open(row, at: .now) }
    }

    func tableViewSelectionDidChange(_: Notification) {
        guard !isSelectingInCode, rows.indices.contains(table.selectedRow), case .channel = rows[table.selectedRow], NSApp.currentEvent?.type == .keyDown else { return }
        open(rows[table.selectedRow], at: .soon)
    }

    // MARK: Table

    func numberOfRows(in _: NSTableView) -> Int { rows.count }
    func tableView(_: NSTableView, heightOfRow row: Int) -> CGFloat { rows[row].isHeader ? 28 : 52 }
    func tableView(_: NSTableView, isGroupRow row: Int) -> Bool { rows[row].isHeader }
    func tableView(_: NSTableView, shouldSelectRow row: Int) -> Bool { !rows[row].isHeader }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        func reuse<T: NSView>(_ identifier: NSUserInterfaceItemIdentifier, _ make: () -> T) -> T { tableView.makeView(withIdentifier: identifier, owner: nil) as? T ?? make() }
        func result(_ title: String, _ detail: String, _ artwork: String?, _ name: String) -> NSView {
            let view = reuse(ResultRowView.identifier) { ResultRowView() }
            view.show(title: title, detail: detail, artwork: artwork, name: name)
            let item = rows[row]
            view.onPress = { [weak self, weak view] in
                guard let self, let view, !showUpcoming(table.row(for: view)) else { return }
                open(item, at: .now)
            }
            return view
        }
        switch rows[row] {
        case .header(let text):
            let id = NSUserInterfaceItemIdentifier("header")
            let cell = reuse(id) { () -> NSTableCellView in
                let cell = NSTableCellView(), label = NSTextField(labelWithString: "")
                cell.identifier = id
                label.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(label)
                cell.textField = label
                NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 18), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
                return cell
            }
            cell.textField?.stringValue = text
            return cell
        case .channel(let channel):
            let view = reuse(ChannelRowView.identifier) { ChannelRowView() }
            view.show(channel, programme: programmes[channel.id], at: .now)
            view.onPress = { [weak self] in self?.open(.channel(channel), at: .now) }
            return view
        case .broadcast(let hit):
            let time = hit.programme.start <= .now ? String(localized: "On Now") : hit.programme.start.formatted(.dateTime.weekday().hour().minute())
            return result(hit.programme.title, "\(time)  \(hit.channel.name)", hit.channel.logo, hit.channel.name)
        case .movie(let movie): return result(movie.name, movie.category ?? "", movie.poster, movie.name)
        case .series(let series): return result(series.name, series.category ?? "", series.poster, series.name)
        }
    }

    // MARK: Context menu

    private func clearRecents() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear all recent channels?")
        alert.addButton(withTitle: String(localized: "Clear")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [session] answer in
            if answer == .alertFirstButtonReturn { Task { try? await session.catalog.clearRecents() } }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard rows.indices.contains(table.clickedRow), let channel = rows[table.clickedRow].channel else { return }
        menu.addItem(ActionItem(channel.isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")) { [session] in session.toggleFavorite(channel) })
        if session.selection == .recents {
            menu.addItem(.separator())
            menu.addItem(ActionItem(String(localized: "Clear Recents")) { [weak self] in self?.clearRecents() })
        }
    }
}

/// Keeps only the keys that move the selection; everything else belongs to
/// the player.
final class KeyTableView: NSTableView {
    /// Whether Return was used; otherwise it goes on to the player.
    var onReturn: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode), onReturn?() == true { return }
        // Up, down, home, end.
        if [125, 126, 115, 119].contains(event.keyCode), event.modifierFlags.isDisjoint(with: [.command, .option, .control]) { super.keyDown(with: event) } else { nextResponder?.keyDown(with: event) }
    }
}
