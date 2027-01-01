import AppKit
import TabiCatalog

/// Two weeks of programmes for thousands of channels in one scrolling plane.
///
/// Only what is near the screen exists: layers are recycled, their text comes
/// rendered from `GuideTextCache`, and programmes load in blocks of a day.
final class GuideGridView: NSView {
    struct Spot: Hashable { var column: Int; var start: Date }

    private struct Block: Hashable { var channel: Int64; var day: Int }

    private final class Cell {
        let layer = CALayer(), strip = CALayer(), text = CALayer()
        var programme: Programme?
        var frame = CGRect.zero
        var key: GuideTextCache.Key?
        var work: Operation?
        var textHeight: CGFloat = 0
        var element: GuideElement?

        init() {
            for l in [layer, strip, text] { l.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "backgroundColor": NSNull(), "opacity": NSNull(), "hidden": NSNull(), "borderWidth": NSNull(), "borderColor": NSNull()] }
            layer.masksToBounds = true
            layer.cornerRadius = 4
            layer.addSublayer(strip)
            layer.addSublayer(text)
            text.contentsGravity = .topLeft
        }
    }

    static let days = -7 ... 8

    private let session: Session
    private let cache = GuideTextCache()
    private(set) var channels: [Channel] = []
    private(set) var origin = GuideStyle.dayStart(.now).addingTimeInterval(Double(days.lowerBound) * 86400)
    var hourHeight: CGFloat = 180 { didSet { if hourHeight != oldValue { rebuild() } } }
    private var blocks: [Block: [Programme]] = [:]
    private var loading: Set<Block> = []
    private var load: Task<Void, Never>?
    private var cells: [Spot: Cell] = [:]
    private var spare: [Cell] = []
    private let nowLine = CALayer()
    private(set) var selected: Spot?
    /// Presses to the side that came before the next column was read.
    private var waiting = 0
    /// The time that steps to the side keep to. Taken from each programme on
    /// the way, it would slip a little further back every time.
    private var line = Date.now
    var onOpen: ((Spot, Programme, Channel, CGRect) -> Void)?
    var onPlay: ((Programme, Channel) -> Void)?

    init(session: Session) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        nowLine.backgroundColor = NSColor.systemRed.cgColor
        nowLine.zPosition = 10
        nowLine.actions = ["position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(nowLine)
        setAccessibilityElement(true)
        setAccessibilityRole(.grid)
        setAccessibilityLabel(String(localized: "Guide"))
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { .zero }
    override var isOpaque: Bool { false }

    // MARK: Geometry

    func y(_ date: Date) -> CGFloat { (date.timeIntervalSince(origin) / 3600 * hourHeight).rounded() }
    func date(_ y: CGFloat) -> Date { origin.addingTimeInterval(Double(y / hourHeight) * 3600) }

    private func frame(_ programme: Programme, _ column: Int) -> CGRect {
        let top = y(programme.start), bottom = y(programme.stop)
        return CGRect(x: CGFloat(column) * GuideStyle.columnWidth + 1, y: top + 1, width: GuideStyle.columnWidth - 2, height: max(3, bottom - top - 2))
    }

    private func resize() {
        setFrameSize(CGSize(width: max(CGFloat(channels.count) * GuideStyle.columnWidth, 1), height: CGFloat(Self.days.count) * 24 * hourHeight))
    }

    // MARK: Content

    /// As given, to see quickly whether anything changed.
    private var shown: [Channel] = []

    func show(_ channels: [Channel]) {
        guard channels != shown else { return }
        shown = channels
        // Without a guide there is nothing to draw.
        let next = channels.filter(\.hasGuide)
        guard next != self.channels else { return }
        let kept = selected.map { (self.channels[$0.column].id, $0.start) }
        self.channels = next
        selected = kept.flatMap { id, start in next.firstIndex { $0.id == id }.map { Spot(column: $0, start: start) } }
        rebuild()
    }

    /// The guide itself is new.
    func forget() {
        blocks = [:]
        loading = []
        waiting = 0
        load?.cancel()
        rebuild()
    }

    /// Past midnight the two weeks move on.
    func updateNow() {
        let start = GuideStyle.dayStart(.now).addingTimeInterval(Double(Self.days.lowerBound) * 86400)
        if start != origin {
            let time = date(visibleRect.minY)
            origin = start
            forget()
            scroll(CGPoint(x: visibleRect.minX, y: y(time)))
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nowLine.frame = CGRect(x: 0, y: y(.now) - 1, width: bounds.width, height: 2)
        for cell in cells.values { paint(cell) }
        CATransaction.commit()
    }

    private func rebuild() {
        resize()
        for cell in cells.values { recycle(cell) }
        cells = [:]
        updateNow()
        update()
    }

    private var hasContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

    @objc private func displayOptionsChanged() {
        let wanted = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        guard wanted != hasContrast else { return }
        hasContrast = wanted
        rebuild()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    private func recycle(_ cell: Cell) {
        cell.work?.cancel()
        cell.work = nil
        cell.key = nil
        cell.programme = nil
        cell.element = nil
        cell.text.contents = nil
        cell.layer.isHidden = true
        spare.append(cell)
    }

    /// Brings the layers in line with what is on screen. Runs on every
    /// scroll step, so it touches only what changed.
    func update() {
        let visible = visibleRect
        // Without a window everything counts as visible, without an end. A load
        // can come back after the window has gone.
        guard window != nil, !channels.isEmpty, visible.height > 0 else { return }
        let area = visible.insetBy(dx: -GuideStyle.columnWidth, dy: -visible.height * 0.5)
        let columns = max(0, Int(area.minX / GuideStyle.columnWidth)) ..< min(channels.count, Int(area.maxX / GuideStyle.columnWidth) + 1)
        let from = date(max(0, area.minY)), to = date(min(bounds.height, area.maxY))
        // A block holds what begins on its day, and that can last into the next.
        let days = max(0, dayIndex(from) - 1) ... max(0, dayIndex(to))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (spot, cell) in cells where !cell.frame.intersects(area) {
            recycle(cell)
            cells[spot] = nil
        }
        var missing: [Block] = []
        for column in columns {
            for day in days {
                let block = Block(channel: channels[column].id, day: day)
                guard let programmes = blocks[block] else {
                    if !loading.contains(block) { missing.append(block) }
                    continue
                }
                for programme in programmes where programme.stop > from && programme.start < to {
                    let spot = Spot(column: column, start: programme.start)
                    if cells[spot] == nil { cells[spot] = make(programme, column) }
                }
            }
        }
        for cell in cells.values { stick(cell, to: visible.minY) }
        CATransaction.commit()
        if !missing.isEmpty { fetch(missing) }
    }

    private func dayIndex(_ date: Date) -> Int { Int((date.timeIntervalSince(origin) / 86400).rounded(.down)) }

    private func fetch(_ wanted: [Block]) {
        loading.formUnion(wanted)
        let origin = origin
        // One query per day; a day of twenty channels takes a millisecond.
        let byDay = Dictionary(grouping: wanted, by: \.day)
        let previous = load
        load = Task {
            await previous?.value
            for (day, blocks) in byDay {
                guard !Task.isCancelled else { return }
                let from = origin.addingTimeInterval(Double(day) * 86400), to = from.addingTimeInterval(86400)
                let found = (try? await session.catalog.programmes(blocks.map(\.channel), from: from, to: to)) ?? [:]
                guard !Task.isCancelled, origin == self.origin else { return }
                for block in blocks {
                    // What began the day before belongs to that block.
                    self.blocks[block] = (found[block.channel] ?? []).filter { $0.start >= from || day == 0 }
                    loading.remove(block)
                }
            }
            // Far more than fits on screen, and still bounded.
            if self.blocks.count > 6000 { self.blocks = self.blocks.filter { abs(dayIndex(date(visibleRect.midY)) - $0.key.day) <= 1 } }
            update()
            let steps = waiting
            waiting = 0
            for _ in 0 ..< abs(steps) { move(columns: steps.signum()) }
        }
    }

    private func make(_ programme: Programme, _ column: Int) -> Cell {
        let cell = spare.popLast() ?? { let c = Cell(); layer?.addSublayer(c.layer); return c }()
        cell.programme = programme
        cell.frame = frame(programme, column)
        cell.layer.isHidden = false
        cell.layer.frame = cell.frame
        cell.strip.frame = CGRect(x: 0, y: 0, width: 3, height: cell.frame.height)
        let scale = window?.backingScaleFactor ?? 2
        let height = min(cell.frame.height - 4, 240)
        cell.textHeight = height
        paint(cell)
        guard height >= 11 else { return cell }
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let key = GuideTextCache.Key(channel: channels[column].id, programme: programme, width: Int(cell.frame.width - 12), height: Int(height), isDark: isDark, hasContrast: hasContrast, scale: Int(scale))
        cell.key = key
        cell.text.contentsScale = scale
        if let image = cache.cached(key) { cell.text.contents = image } else {
            cell.work = cache.render(key, programme) { [weak cell] image in if let cell, cell.key == key { cell.text.contents = image } }
        }
        return cell
    }

    private func paint(_ cell: Cell) {
        guard let programme = cell.programme else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let column = Int(cell.frame.midX / GuideStyle.columnWidth)
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let color = GuideStyle.color(programme.genre)
            cell.layer.backgroundColor = (color?.withAlphaComponent(isDark ? 0.2 : 0.16) ?? NSColor.quaternarySystemFill).cgColor
            cell.strip.backgroundColor = (color ?? .tertiaryLabelColor).cgColor
            let isPast = programme.stop <= .now
            let keeps = channels.indices.contains(column) && channels[column].keeps(programme)
            cell.layer.opacity = isPast && !keeps ? hasContrast ? 0.85 : 0.7 : 1
            let isSelected = selected == Spot(column: column, start: programme.start)
            cell.layer.borderWidth = isSelected ? 2 : 0
            cell.layer.borderColor = NSColor.controlAccentColor.cgColor
        }
    }

    /// The title of a long programme stays readable while it scrolls off.
    private func stick(_ cell: Cell, to top: CGFloat) {
        let room = max(0, cell.frame.height - 4 - min(cell.textHeight, 34))
        let offset = min(max(0, top - cell.frame.minY), room)
        let frame = CGRect(x: 8, y: 2 + offset, width: cell.frame.width - 12, height: cell.textHeight)
        if cell.text.frame != frame { cell.text.frame = frame }
    }

    // MARK: Choosing

    private func hit(_ point: CGPoint) -> (Spot, Cell)? { cells.first { $0.value.frame.contains(point) }.map { ($0.key, $0.value) } }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let (spot, cell) = hit(convert(event.locationInWindow, from: nil)), let programme = cell.programme else { return }
        select(spot)
        if event.clickCount == 2 { onPlay?(programme, channels[spot.column]) } else if event.clickCount == 1 { onOpen?(spot, programme, channels[spot.column], cell.frame) }
    }

    private func select(_ spot: Spot?, keepsLine: Bool = false) {
        waiting = 0
        if !keepsLine, let spot, let programme = programme(spot) { line = programme.start <= .now && programme.stop > .now ? .now : programme.start.addingTimeInterval(60) }
        let old = selected
        selected = spot
        for s in [old, spot].compactMap(\.self) { cells[s].map(paint) }
        if let spot, let programme = programme(spot) {
            let area = frame(programme, spot.column)
            scrollToVisible(CGRect(x: area.minX - 8, y: area.minY - 8, width: area.width + 16, height: min(area.height + 16, 160)))
            if cells[spot] == nil { update() }
            NSAccessibility.post(element: self, notification: .selectedChildrenChanged)
        }
    }

    func programme(_ spot: Spot) -> Programme? { blocks[Block(channel: channels[spot.column].id, day: dayIndex(spot.start))]?.first { $0.start == spot.start } }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .option, .control]), !channels.isEmpty else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 123, 124: move(columns: event.keyCode == 123 ? -1 : 1)
        case 125, 126: move(rows: event.keyCode == 125 ? 1 : -1)
        case 36, 76, 49:
            guard let selected, let programme = programme(selected) else { return super.keyDown(with: event) }
            // It may have been scrolled away.
            if cells[selected] == nil { select(selected, keepsLine: true) }
            let channel = channels[selected.column]
            let isPlayable = programme.start <= .now && (programme.stop > .now || channel.keeps(programme))
            if isPlayable, event.keyCode != 49 { onPlay?(programme, channel) } else { onOpen?(selected, programme, channel, frame(programme, selected.column)) }
        default: super.keyDown(with: event)
        }
    }

    private func start() -> Spot? {
        // The first arrow lands on what is on in the middle of the view.
        let line = visibleRect.contains(CGPoint(x: visibleRect.midX, y: y(.now))) ? y(.now) : visibleRect.minY + 60
        // Some channels have an empty guide.
        return stride(from: visibleRect.minX + GuideStyle.columnWidth / 2, to: visibleRect.maxX, by: GuideStyle.columnWidth).lazy.compactMap { self.hit(CGPoint(x: $0, y: line))?.0 }.first
    }

    private func move(columns: Int) {
        guard let current = selected else { return select(start()) }
        guard waiting == 0 else { waiting += columns; return }
        // The neighbour that is on at the same time, past channels whose
        // guide is empty.
        line = max(line, date(visibleRect.minY).addingTimeInterval(60))
        let time = line, day = dayIndex(time)
        var column = current.column + columns
        while channels.indices.contains(column) {
            let id = channels[column].id
            let list = (day - 1 ... day + 1).flatMap { blocks[Block(channel: id, day: $0)] ?? [] }
            func distance(_ p: Programme) -> TimeInterval { p.start <= time && p.stop > time ? 0 : abs(p.start.timeIntervalSince(time)) }
            // Beside a gap of hours the next channel is the better neighbour.
            let found = list.min { distance($0) < distance($1) }.flatMap { distance($0) < 3 * 3600 ? $0 : nil }
            let block = Block(channel: id, day: day)
            if found != nil || blocks[block] == nil {
                scrollToVisible(CGRect(x: CGFloat(column) * GuideStyle.columnWidth, y: visibleRect.minY, width: GuideStyle.columnWidth, height: 1))
                update()
                if let found { select(Spot(column: column, start: found.start), keepsLine: true) } else {
                    waiting = columns
                    if !loading.contains(block) { fetch([block]) }
                }
                return
            }
            column += columns
        }
    }

    private func move(rows: Int) {
        guard let current = selected else { return select(start()) }
        let day = dayIndex(current.start), id = channels[current.column].id
        let list = (day - 1 ... day + 1).flatMap { blocks[Block(channel: id, day: $0)] ?? [] }
        guard let index = list.firstIndex(where: { $0.start == current.start }), list.indices.contains(index + rows) else { return }
        let spot = Spot(column: current.column, start: list[index + rows].start)
        if cells[spot] == nil { scroll(CGPoint(x: visibleRect.minX, y: max(0, y(spot.start) - visibleRect.height / 3))); update() }
        select(spot)
    }

    func clearSelection() { select(nil) }

    // MARK: Accessibility

    override func accessibilitySelectedChildren() -> [Any]? {
        guard let selected, let cell = cells[selected] else { return [] }
        return element(selected, cell).map { [$0] } ?? []
    }

    private func element(_ spot: Spot, _ cell: Cell) -> NSAccessibilityElement? {
        guard let programme = cell.programme else { return nil }
        // The same one every time, or VoiceOver loses its place.
        let channel = channels[spot.column], element = cell.element ?? GuideElement()
        cell.element = element
        element.setAccessibilityParent(self)
        element.setAccessibilityRole(.cell)
        element.setAccessibilityLabel([channel.name, programme.start.formatted(date: .omitted, time: .shortened), programme.title].joined(separator: ", "))
        element.setAccessibilityFrameInParentSpace(cell.frame)
        element.press = { [weak self] in
            guard let self else { return }
            if programme.start <= .now, programme.stop > .now || channel.keeps(programme) { onPlay?(programme, channel) } else { onOpen?(spot, programme, channel, frame(programme, spot.column)) }
        }
        return element
    }

    override func accessibilityChildren() -> [Any]? {
        let visible = visibleRect
        return cells.filter { $0.value.frame.intersects(visible) }.sorted { ($0.key.column, $0.key.start) < ($1.key.column, $1.key.start) }.compactMap { element($0.key, $0.value) }
    }

    fileprivate final class GuideElement: NSAccessibilityElement {
        var press: (() -> Void)?
        override func accessibilityPerformPress() -> Bool { press?(); return press != nil }
    }
}
