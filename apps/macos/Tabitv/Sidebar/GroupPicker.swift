import AppKit
import TabiCatalog

/// Chooses which channels the list shows. Has a filter, because providers
/// have hundreds of groups.
final class GroupPicker: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Row { case header(String), item(Catalog.Selection, String, String, Int?) }

    private let session: Session
    private let table = NSTableView()
    private let field = NSSearchField()
    private var rows: [Row] = []
    var onDone: (() -> Void)?

    init(session: Session) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 280, height: 420)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = 28
        table.backgroundColor = .clear
        table.addTableColumn(NSTableColumn(identifier: .init("main")))
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(choose)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        field.delegate = self
        field.placeholderString = String(localized: "Filter")
        let root = NSView()
        for view in [field, scroll] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), field.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12), field.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        build()
    }

    private func build() {
        let filter = Folding.queries(field.stringValue)
        func matches(_ name: String) -> Bool { filter.isEmpty || filter.contains { Folding.fold(name).contains($0) } }
        rows = []
        for (selection, name, symbol) in [(Catalog.Selection.favorites, String(localized: "Favorites"), "star"), (.recents, String(localized: "Recents"), "clock"), (.all, String(localized: "All Channels"), "square.grid.2x2")] where matches(name) {
            rows.append(.item(selection, name, symbol, nil))
        }
        for source in session.sources {
            let groups = session.groups.filter { $0.sourceID == source.id && matches($0.name) }
            guard !groups.isEmpty else { continue }
            rows.append(.header(source.name))
            rows += groups.map { .item(.group($0.id), $0.name, "tv", $0.count) }
        }
        table.reloadData()
        // While filtering, Return takes the first match.
        table.deselectAll(nil)
        if let index = rows.firstIndex(where: { if case .item(let s, _, _, _) = $0 { !filter.isEmpty || s == session.selection } else { false } }) {
            table.selectRowIndexes([index], byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
    }

    func controlTextDidChange(_: Notification) { build() }

    func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            var row = table.selectedRow + (selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1)
            if rows.indices.contains(row), case .header = rows[row] { row += selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1 }
            if rows.indices.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false); table.scrollRowToVisible(row) }
            return true
        case #selector(NSResponder.insertNewline(_:)):
            if table.selectedRow < 0, let first = rows.firstIndex(where: { if case .item = $0 { true } else { false } }) { table.selectRowIndexes([first], byExtendingSelection: false) }
            choose()
            return true
        default: return false
        }
    }

    @objc private func choose() {
        guard rows.indices.contains(table.selectedRow), case .item(let selection, _, _, _) = rows[table.selectedRow] else { return }
        session.select(selection)
        onDone?()
    }

    func numberOfRows(in _: NSTableView) -> Int { rows.count }
    func tableView(_: NSTableView, isGroupRow row: Int) -> Bool { if case .header = rows[row] { true } else { false } }
    func tableView(_: NSTableView, shouldSelectRow row: Int) -> Bool { if case .item = rows[row] { true } else { false } }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("group")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? GroupCell ?? GroupCell(id)
        switch rows[row] {
        case .header(let name): cell.show(name, symbol: nil, count: nil)
        case .item(_, let name, let symbol, let count): cell.show(name, symbol: symbol, count: count)
        }
        return cell
    }

    private final class GroupCell: NSTableCellView {
        private let icon = NSImageView(), label = NSTextField(labelWithString: ""), count = NSTextField(labelWithString: "")

        init(_ id: NSUserInterfaceItemIdentifier) {
            super.init(frame: .zero)
            identifier = id
            count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            count.textColor = .secondaryLabelColor
            count.alignment = .right
            label.lineBreakMode = .byTruncatingTail
            label.allowsExpansionToolTips = true
            for view in [icon, label, count] as [NSView] { addSubview(view) }
            textField = label
            imageView = icon
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        func show(_ name: String, symbol: String?, count number: Int?) {
            icon.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            icon.isHidden = symbol == nil
            label.show(name, size: 13)
            count.stringValue = number.map(String.init) ?? ""
            needsLayout = true
        }

        override func layout() {
            super.layout()
            let x: CGFloat = icon.isHidden ? 4 : 28
            icon.frame = CGRect(x: 4, y: 0, width: 18, height: bounds.height)
            label.frame = CGRect(x: x, y: (bounds.height - 17) / 2, width: max(0, bounds.width - x - 50), height: 17)
            count.frame = CGRect(x: bounds.width - 48, y: (bounds.height - 15) / 2, width: 44, height: 15)
        }
    }
}
