import AppKit
import TabiCatalog

/// The guide with its channel names on top and the hours at the side.
final class GuideViewController: NSViewController {
    private let session: Session
    private let grid: GuideGridView
    private let scroll = NSScrollView()
    private let header = GuideHeader()
    private let axis = GuideAxis()
    private let empty = NSTextField(labelWithString: String(localized: "No Guide"))
    private var popover: NSPopover?
    private var hasOpened = false
    /// Room for the picture in the corner, so that it never covers the end.
    var bottomInset: CGFloat = 0 { didSet { scroll.contentInsets.bottom = bottomInset } }
    /// The first visible day changed, for the toolbar.
    var onDay: ((Date) -> Void)?

    init(session: Session) {
        self.session = session
        grid = GuideGridView(session: session)
        super.init(nibName: nil, bundle: nil)
        session.observe(self) { [weak self] event in
            guard let self, isViewLoaded else { return }
            switch event {
            case .channels: showChannels()
            case .guide: grid.forget()
            case .minute: if !view.isHidden { grid.updateNow() }
            case .place: if session.place == .guide { grid.updateNow() }
            default: break
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        grid.hourHeight = Settings.guideHour
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        scroll.usesPredominantAxisScrolling = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets.bottom = bottomInset
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        empty.textColor = .secondaryLabelColor
        empty.alignment = .center
        let root = GuideRoot()
        root.wantsLayer = true
        for view in [scroll, header, axis, empty] as [NSView] { root.addSubview(view) }
        root.onLayout = { [unowned self] size in
            let left = GuideStyle.axisWidth, top = GuideStyle.headerHeight
            header.frame = CGRect(x: left, y: 0, width: max(0, size.width - left), height: top)
            axis.frame = CGRect(x: 0, y: top, width: left, height: max(0, size.height - top))
            scroll.frame = CGRect(x: left, y: top, width: max(0, size.width - left), height: max(0, size.height - top))
            empty.frame = CGRect(x: 0, y: size.height / 2 - 10, width: size.width, height: 20)
            if !hasOpened, size.height > 100 { hasOpened = true; goToNow() }
            scrolled()
        }
        view = root
        header.grid = grid
        axis.grid = grid
        grid.onPlay = { [weak self] in self?.play($0, $1) }
        grid.onOpen = { [weak self] in self?.showDetails($1, $2, $3) }
        showChannels()
    }

    var keyView: NSView { grid }

    private func showChannels() {
        grid.show(session.channels)
        header.reload()
        empty.isHidden = !grid.channels.isEmpty
        scrolled()
    }

    private var shownDay: Date?
    private var lastOrigin = CGPoint.zero

    @objc private func scrolled() {
        grid.update()
        header.update(scroll.contentView.bounds)
        axis.needsDisplay = true
        let day = GuideStyle.dayStart(grid.date(scroll.contentView.bounds.minY + 40))
        if day != shownDay { shownDay = day; onDay?(day) }
        // Only moving away from the programme closes its details.
        let origin = scroll.contentView.bounds.origin
        if origin != lastOrigin { lastOrigin = origin; if popover?.isShown == true { popover?.close() } }
    }

    /// Now stands a quarter down: a little of what was, much of what comes.
    func goToNow() { go(to: .now.addingTimeInterval(-Double(scroll.contentView.bounds.height / 4 / grid.hourHeight) * 3600)) }

    func go(to date: Date) {
        let limit = grid.frame.height + bottomInset - scroll.contentView.bounds.height
        scroll.contentView.scroll(to: CGPoint(x: scroll.contentView.bounds.minX, y: max(0, min(limit, grid.y(date)))))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// The same time of day on another day.
    func go(toDay day: Date) {
        let current = grid.date(scroll.contentView.bounds.minY)
        go(to: day.addingTimeInterval(current.timeIntervalSince(GuideStyle.dayStart(current))))
    }

    func step(days: Int) { go(to: grid.date(scroll.contentView.bounds.minY).addingTimeInterval(Double(days) * 86400)) }

    static let zooms: [Double] = [120, 180, 240]

    func zoom(_ step: Int) {
        let index = (Self.zooms.firstIndex(of: grid.hourHeight) ?? 1) + step
        guard Self.zooms.indices.contains(index) else { return }
        let time = grid.date(scroll.contentView.bounds.midY)
        grid.hourHeight = Self.zooms[index]
        Settings.guideHour = Self.zooms[index]
        go(to: time.addingTimeInterval(-Double(scroll.contentView.bounds.height / 2 / grid.hourHeight) * 3600))
        scrolled()
    }

    private func play(_ programme: Programme, _ channel: Channel) {
        popover?.close()
        if programme.start > .now { return NSSound.beep() }
        if programme.stop > .now { session.play(channel, at: .now) } else if channel.keeps(programme) { session.play(programme, on: channel) } else { return NSSound.beep() }
        session.show(.watch)
    }

    private func showDetails(_ programme: Programme, _ channel: Channel, _ frame: CGRect) {
        popover?.close()
        let next = NSPopover()
        next.behavior = .transient
        next.contentViewController = ProgrammeDetailViewController(programme, channel) { [weak self] in self?.play(programme, channel) }
        popover = next
        next.show(relativeTo: frame.intersection(grid.visibleRect), of: grid, preferredEdge: .maxX)
    }
}

private final class GuideRoot: NSView {
    var onLayout: ((CGSize) -> Void)?
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); onLayout?(bounds.size) }
}

/// Channel names over their columns.
final class GuideHeader: NSView {
    weak var grid: GuideGridView?
    private var cells: [Int: HeaderCell] = [:]
    private var spare: [HeaderCell] = []
    private var offset: CGFloat = 0

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func reload() {
        cells.values.forEach { $0.isHidden = true; spare.append($0) }
        cells = [:]
    }

    func update(_ visible: CGRect) {
        guard let grid else { return }
        let width = GuideStyle.columnWidth
        let range = max(0, Int(visible.minX / width)) ..< min(grid.channels.count, Int(visible.maxX / width) + 1)
        for (index, cell) in cells where !range.contains(index) { cell.isHidden = true; spare.append(cell); cells[index] = nil }
        for index in range {
            let cell = cells[index] ?? {
                let c = spare.popLast() ?? { let c = HeaderCell(); addSubview(c); return c }()
                c.isHidden = false
                c.show(grid.channels[index])
                cells[index] = c
                return c
            }()
            cell.frame = CGRect(x: CGFloat(index) * width - visible.minX, y: 0, width: width, height: bounds.height)
        }
    }

    override func draw(_: NSRect) {
        NSColor.separatorColor.setFill()
        CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    private final class HeaderCell: NSView {
        private let logo = LogoView(), name = NSTextField(labelWithString: "")
        init() {
            super.init(frame: .zero)
            name.allowsExpansionToolTips = true
            name.maximumNumberOfLines = 2
            name.lineBreakMode = .byTruncatingTail
            name.cell?.wraps = true
            name.cell?.truncatesLastVisibleLine = true
            addSubview(logo)
            addSubview(name)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            logo.frame = CGRect(x: 8, y: 14, width: 38, height: 24)
            let height = min(32, name.sizeThatFits(CGSize(width: bounds.width - 60, height: 40)).height)
            name.frame = CGRect(x: 52, y: (bounds.height - height) / 2, width: bounds.width - 60, height: height)
        }

        func show(_ channel: Channel) {
            logo.show(channel.logo, name: channel.name)
            name.show(channel.name, size: 12, weight: .medium)
            needsLayout = true
        }
    }
}

/// The hours beside the grid, with the date where a day begins.
final class GuideAxis: NSView {
    weak var grid: GuideGridView?
    override var isFlipped: Bool { true }

    override func draw(_: NSRect) {
        guard let grid else { return }
        let top = grid.visibleRect.minY
        let calendar = Calendar.current
        let first = Int(top / grid.hourHeight), last = Int((top + bounds.height) / grid.hourHeight) + 1
        for hour in first ... last {
            let date = grid.origin.addingTimeInterval(Double(hour) * 3600)
            // The label of the current hour stays in view.
            let line = CGFloat(hour) * grid.hourHeight - top
            let y = max(4, line + 4)
            guard y + 18 < line + grid.hourHeight else { continue }
            let text = NSAttributedString(string: "\(calendar.component(.hour, from: date))", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor])
            text.draw(at: CGPoint(x: bounds.width - text.size().width - 10, y: y))
            NSColor.separatorColor.setFill()
            CGRect(x: 0, y: line, width: bounds.width, height: 1).fill()
        }
    }
}

/// Everything the guide knows about one programme.
final class ProgrammeDetailViewController: NSViewController {
    private let programme: Programme, channel: Channel, onPlay: () -> Void

    init(_ programme: Programme, _ channel: Channel, onPlay: @escaping () -> Void) {
        self.programme = programme
        self.channel = channel
        self.onPlay = onPlay
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        func label(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor, lines: Int = 0) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: text)
            l.maximumNumberOfLines = lines
            l.isSelectable = true
            // Or a click would show it in the field editor's own font.
            l.allowsEditingTextAttributes = true
            l.show(prose: text, size: size, weight: weight, color: color)
            l.preferredMaxLayoutWidth = 300
            return l
        }
        let style = Date.IntervalFormatStyle(date: .abbreviated, time: .shortened)
        let time = programme.isOpen ? programme.start.formatted(date: .abbreviated, time: .shortened) + " -" : style.format(programme.start ..< max(programme.stop, programme.start))
        let title = label(programme.title, 15, .semibold)
        let when = label([time, channel.name, programme.genre.flatMap(GuideStyle.name)].compactMap(\.self).joined(separator: "  "), 12, .regular, .secondaryLabelColor)
        let stack = NSStackView(views: [title, when])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        if let subtitle = programme.subtitle { stack.addArrangedSubview(label(subtitle, 13)) }
        if let summary = programme.summary { stack.addArrangedSubview(label(summary, 13, lines: 14)) }
        if programme.start <= .now, programme.stop > .now || channel.keeps(programme) {
            let button = NSButton(title: "", image: NSImage(systemSymbolName: "play.fill", accessibilityDescription: String(localized: "Play")) ?? NSImage(), target: self, action: #selector(play))
            button.imagePosition = .imageOnly
            button.bezelStyle = .glass
            button.controlSize = .large
            button.keyEquivalent = "\r"
            button.setAccessibilityLabel(String(localized: "Play"))
            button.toolTip = String(localized: "Play")
            stack.addArrangedSubview(button)
            stack.setCustomSpacing(12, after: stack.arrangedSubviews[stack.arrangedSubviews.count - 2])
        }
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.widthAnchor.constraint(equalToConstant: 332).isActive = true
        view = stack
    }

    @objc private func play() { onPlay() }
}
