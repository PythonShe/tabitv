import AppKit
import TabiCatalog

/// Says what is coming while a channel opens, long before its picture.
final class ChannelBanner: NSView {
    private let logo = LogoView()
    private let name = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")
    private let bar = ProgressLine()
    private var timer: Timer?

    init() {
        super.init(frame: .zero)
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = 18
        glass.autoresizingMask = [.width, .height]
        glass.frame = bounds
        addSubview(glass)
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        title.font = .systemFont(ofSize: 12)
        title.textColor = .secondaryLabelColor
        for label in [name, title] { label.lineBreakMode = .byTruncatingTail; label.cell?.usesSingleLineMode = true }
        let content = FlippedView()
        for view in [logo, name, title, bar] as [NSView] { content.addSubview(view) }
        content.autoresizingMask = [.width, .height]
        glass.contentView = content
        content.onLayout = { [unowned self] size in
            logo.frame = CGRect(x: 14, y: 18, width: 56, height: 36)
            name.frame = CGRect(x: 82, y: 14, width: size.width - 98, height: 20)
            title.frame = CGRect(x: 82, y: 35, width: size.width - 98, height: 17)
            bar.frame = CGRect(x: 84, y: 57, width: size.width - 102, height: 2)
        }
        alphaValue = 0
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_: NSPoint) -> NSView? { nil }

    func show(_ now: Session.Now, programme: Programme?) {
        refresh(now, programme: programme)
        timer?.invalidate()
        isHidden = false
        NSAnimationContext.runAnimationGroup { $0.duration = 0.1; animator().alphaValue = 1 }
    }

    func refresh(_ now: Session.Now, programme: Programme?) {
        switch now {
        case .channel(let channel), .recording(let channel, _):
            logo.show(channel.logo, name: channel.name)
            name.stringValue = [channel.number.map(String.init), channel.name].compactMap(\.self).joined(separator: "  ")
            title.stringValue = programme?.title ?? ""
            bar.value = programme?.progress(at: .now)
        case .movie(let movie):
            logo.show(movie.poster, name: movie.name)
            name.stringValue = movie.name
            title.stringValue = movie.category ?? ""
            bar.value = nil
        case .episode(let episode, let series):
            logo.show(series.poster, name: series.name)
            name.stringValue = series.name
            title.stringValue = episode.title
            bar.value = nil
        }
    }

    var isShown: Bool { !isHidden }

    /// At once, for a picture that is about to become a tile.
    func dismiss() {
        timer?.invalidate()
        isHidden = true
        alphaValue = 0
    }

    func hide(after delay: TimeInterval) {
        timer?.invalidate()
        guard !isHidden else { return }
        timer = .scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                NSAnimationContext.runAnimationGroup { $0.duration = 0.25; self.animator().alphaValue = 0 } completionHandler: {
                    MainActor.assumeIsolated { if self.alphaValue == 0 { self.isHidden = true } }
                }
            }
        }
    }
}

final class FlippedView: NSView {
    var onLayout: ((CGSize) -> Void)?
    var onPress: (() -> Void)?
    override func accessibilityPerformPress() -> Bool { onPress?(); return onPress != nil }
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); onLayout?(bounds.size) }
}

/// How much of a programme is over.
final class ProgressLine: NSView {
    var value: Double? { didSet { if value != oldValue { needsDisplay = true } } }
    var tint = NSColor.controlAccentColor { didSet { needsDisplay = true } }

    override func draw(_: NSRect) {
        guard let value else { return }
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 1, yRadius: 1).fill()
        tint.setFill()
        NSBezierPath(roundedRect: CGRect(x: 0, y: 0, width: bounds.width * value, height: bounds.height), xRadius: 1, yRadius: 1).fill()
    }
}
