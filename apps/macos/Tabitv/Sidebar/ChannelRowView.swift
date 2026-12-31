import AppKit
import TabiCatalog

/// One channel: logo, name, what is on, and its number in a column of its
/// own. Frames are fixed, so no content ever moves another.
final class ChannelRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("channel")
    private let logo = LogoView()
    private let name = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")
    private let number = NSTextField(labelWithString: "")
    private let star = NSImageView()
    private let bar = ProgressLine()
    private var spoken = ""
    private var hasGuide = false { didSet { if hasGuide != oldValue { needsLayout = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        name.font = .systemFont(ofSize: 13, weight: .medium)
        title.font = .systemFont(ofSize: 12)
        title.textColor = .secondaryLabelColor
        number.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        number.textColor = .tertiaryLabelColor
        number.alignment = .right
        for label in [name, title, number] { label.lineBreakMode = .byTruncatingTail; label.cell?.usesSingleLineMode = true }
        star.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 8, weight: .regular))
        star.contentTintColor = .tertiaryLabelColor
        for view in [logo, name, title, number, star, bar] as [NSView] { addSubview(view) }
        textField = name
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let w = bounds.width, right: CGFloat = number.stringValue.isEmpty ? 6 : 46
        logo.frame = CGRect(x: 4, y: 12, width: 44, height: 28)
        name.frame = CGRect(x: 58, y: hasGuide ? 8 : 17, width: max(0, w - 58 - right), height: 17)
        title.frame = CGRect(x: 58, y: 25, width: max(0, w - 58 - 6), height: 16)
        number.frame = CGRect(x: w - 46, y: hasGuide ? 9 : 18, width: 42, height: 15)
        star.frame = CGRect(x: 40, y: 34, width: 11, height: 11)
        bar.frame = CGRect(x: 60, y: 44, width: max(0, w - 60 - 8), height: 2)
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { bar.tint = backgroundStyle == .emphasized ? .white : .controlAccentColor }
    }

    func show(_ channel: Channel, programme: Programme?, at now: Date) {
        logo.show(channel.logo, name: channel.name)
        name.stringValue = channel.name
        name.textColor = channel.isMissing ? .tertiaryLabelColor : .labelColor
        if number.stringValue.isEmpty != (channel.number == nil) { needsLayout = true }
        number.stringValue = channel.number.map(String.init) ?? ""
        star.isHidden = !channel.isFavorite
        hasGuide = channel.hasGuide
        spoken = [channel.number.map(String.init), channel.name].compactMap(\.self).joined(separator: ", ")
        show(programme, at: now)
    }

    func show(_ programme: Programme?, at now: Date) {
        title.stringValue = programme?.title ?? ""
        bar.value = programme?.progress(at: now)
        setAccessibilityLabel([spoken, programme?.title].compactMap(\.self).joined(separator: ", "))
    }
}

/// A line of the search results that is not a channel.
final class ResultRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("result")
    private let logo = LogoView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        title.font = .systemFont(ofSize: 13, weight: .medium)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        for label in [title, detail] { label.lineBreakMode = .byTruncatingTail; label.cell?.usesSingleLineMode = true }
        for view in [logo, title, detail] as [NSView] { addSubview(view) }
        textField = title
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        logo.frame = CGRect(x: 4, y: 12, width: 44, height: 28)
        title.frame = CGRect(x: 58, y: 9, width: max(0, bounds.width - 64), height: 17)
        detail.frame = CGRect(x: 58, y: 27, width: max(0, bounds.width - 64), height: 16)
    }

    func show(title: String, detail: String, artwork: String?, name: String) {
        logo.show(artwork, name: name)
        self.title.stringValue = title
        self.detail.stringValue = detail
        setAccessibilityLabel("\(title), \(detail)")
    }
}
