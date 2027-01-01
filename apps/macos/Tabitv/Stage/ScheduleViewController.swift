import AppKit
import TabiCatalog

/// What the current channel shows today, next to its picture.
final class ScheduleViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let session: Session
    private let table = KeyTableView()
    private var programmes: [Programme] = []
    private var channel: Channel?
    private var load: Task<Void, Never>?
    private var details: NSPopover?
    /// The start of what was on when the rows were last drawn.
    private var lastOn: Date?
    /// True while loading, so that the picture settles only once.
    private(set) var hasContent = false { didSet { if hasContent != oldValue { onChange?() } } }
    var onChange: (() -> Void)?

    init(session: Session) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
        session.observe(self) { [weak self] event in
            switch event {
            case .now, .guide: self?.reload()
            case .programme, .minute: self?.updateNow()
            default: break
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 40
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.refusesFirstResponder = true
        table.addTableColumn(NSTableColumn(identifier: .init("main")))
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(open)
        table.setAccessibilityLabel(String(localized: "Schedule"))
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        scroll.automaticallyAdjustsContentInsets = false
        view = scroll
    }

    private func reload() {
        guard isViewLoaded else { return }
        let next = session.now?.channel
        if next?.id != channel?.id || next?.hasGuide != true { hasContent = next?.hasGuide == true }
        if next?.id != channel?.id { programmes = []; lastOn = nil; details?.close(); table.reloadData() }
        channel = next
        load?.cancel()
        guard let next, next.hasGuide else { return }
        load = Task {
            // As far back as the provider keeps it, at most a day.
            let past: TimeInterval = next.catchupDays > 0 ? 86400 : 3600
            let list = (try? await session.catalog.programmes([next.id], from: .now.addingTimeInterval(-past), to: .now.addingTimeInterval(86400))[next.id]) ?? []
            guard !Task.isCancelled else { return }
            let isFirst = programmes.isEmpty
            programmes = list
            hasContent = !list.isEmpty
            table.reloadData()
            // Otherwise somebody may be reading elsewhere.
            if isFirst { scrollToNow() } else { follow() }
        }
    }

    private func scrollToNow() {
        guard let index = programmes.firstIndex(where: { $0.stop > .now }) else { return }
        lastOn = programmes[index].start
        table.layoutSubtreeIfNeeded()
        table.scroll(CGPoint(x: 0, y: table.rect(ofRow: index).minY))
    }

    /// The next programme moves up when the one before stood on top. The list
    /// may be hidden, so this goes by where it is scrolled.
    private func follow() {
        guard let on = programmes.first(where: { $0.stop > .now })?.start, on != lastOn else { return }
        let top = table.row(at: CGPoint(x: table.bounds.midX, y: (table.enclosingScrollView?.contentView.bounds.minY ?? 0) + 12))
        if programmes.indices.contains(top), programmes[top].start == lastOn { scrollToNow() }
        lastOn = on
    }

    private func updateNow() {
        guard isViewLoaded else { return }
        follow()
        let visible = table.rows(in: table.visibleRect)
        table.reloadData(forRowIndexes: IndexSet(integersIn: visible.lowerBound ..< min(visible.upperBound, programmes.count)), columnIndexes: [0])
    }

    @objc private func open() {
        guard let channel, programmes.indices.contains(table.clickedRow) else { return }
        let programme = programmes[table.clickedRow]
        if programme.stop <= .now, channel.keeps(programme) { return session.play(programme, on: channel) }
        if programme.start <= .now, programme.stop > .now, session.now?.isLive == false { return session.goLive() }
        details?.close()
        details = ProgrammeDetailViewController.show(programme, channel, beside: table.rect(ofRow: table.clickedRow), of: table)
    }

    func numberOfRows(in _: NSTableView) -> Int { programmes.count }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: ScheduleRow.identifier, owner: nil) as? ScheduleRow ?? ScheduleRow()
        let programme = programmes[row]
        let isPlaying = switch session.now { case .recording(_, let p): p.start == programme.start; default: programme.start <= .now && programme.stop > .now }
        cell.show(programme, isOn: isPlaying, canOpen: programme.stop > .now || channel?.keeps(programme) == true)
        return cell
    }
}

private final class ScheduleRow: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("programme")
    private let time = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let mark = NSImageView()

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        time.textColor = .secondaryLabelColor
        time.alignment = .right
        detail.textColor = .secondaryLabelColor
        for label in [title, detail] { label.lineBreakMode = .byTruncatingTail; label.cell?.usesSingleLineMode = true; label.allowsExpansionToolTips = true }
        mark.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        mark.contentTintColor = .controlAccentColor
        for view in [time, title, detail, mark] as [NSView] { addSubview(view) }
        textField = title
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        mark.frame = CGRect(x: 0, y: 13, width: 14, height: 14)
        time.frame = CGRect(x: 14, y: 4, width: 52, height: 16)
        title.frame = CGRect(x: 80, y: 3, width: max(0, bounds.width - 88), height: 17)
        detail.frame = CGRect(x: 80, y: 21, width: max(0, bounds.width - 88), height: 15)
    }

    func show(_ programme: Programme, isOn: Bool, canOpen: Bool) {
        time.stringValue = programme.start.formatted(date: .omitted, time: .shortened)
        title.show(programme.title, size: 13, weight: isOn ? .semibold : .regular)
        title.textColor = canOpen ? .labelColor : .tertiaryLabelColor
        detail.show(prose: (programme.subtitle ?? programme.summary ?? "").replacing(/\s+/, with: " "), size: 11, color: .secondaryLabelColor)
        mark.isHidden = !isOn
        setAccessibilityLabel("\(time.stringValue), \(programme.title)")
    }
}
