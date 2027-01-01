import AppKit
import TabiPlayback

/// The picture with everything drawn over it. There is one for the life of
/// the window; layouts move and resize it.
final class VideoView: NSView {
    private let session: Session
    let controls: ControlBar
    private let picture: CALayer
    private let banner = ChannelBanner()
    private let status: StatusView
    private let numberLabel = NSTextField(labelWithString: "")
    private let shade = CAGradientLayer()
    private var hideTimer: Timer?
    private var tracking: NSTrackingArea?
    private var digits = ""
    private var digitTimer: Timer?
    private var swipe: CGFloat = 0
    private var pinch: CGFloat = 0
    private var voiceOver: NSKeyValueObservation?
    /// A channel chosen in the guide says its name once the picture is back.
    private var owesBanner = false
    private var feedLayer: CALayer?

    /// The controls came or went; the window's title bar goes with them.
    var onControls: ((Bool) -> Void)?
    var onClickInTile: (() -> Void)?
    private(set) var showsControls = false

    /// As a tile next to the guide only the picture shows.
    var isTile = false {
        didSet {
            guard isTile != oldValue else { return }
            layer?.cornerRadius = isTile ? 10 : 0
            shadow = isTile ? { let s = NSShadow(); s.shadowBlurRadius = 16; s.shadowColor = .black.withAlphaComponent(0.4); return s }() : nil
            if isTile { setControls(false) }
            if isTile {
                owesBanner = banner.isShown && session.state != .playing
                banner.dismiss()
            } else if owesBanner, let now = session.now {
                owesBanner = false
                banner.show(now, programme: session.programme)
                if session.state == .playing { banner.hide(after: 2.5) }
            }
            setAccessibilityRole(isTile ? .button : .group)
            setAccessibilityLabel(isTile ? String(localized: "Watch") : String(localized: "Video"))
            // It may have stopped while there was no room for controls.
            if !isTile, isStill { setControls(true) }
            needsLayout = true
        }
    }

    init(session: Session) {
        self.session = session
        controls = ControlBar(session: session)
        picture = session.player.renderer.layer
        status = StatusView(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.masksToBounds = true
        layer?.addSublayer(picture)
        shade.colors = [NSColor.clear.cgColor, NSColor.black.withAlphaComponent(0.55).cgColor]
        shade.opacity = 0
        layer?.addSublayer(shade)
        // The controls sit on a picture, whatever the system appearance.
        appearance = NSAppearance(named: .darkAqua)

        numberLabel.font = .monospacedDigitSystemFont(ofSize: 34, weight: .semibold)
        numberLabel.textColor = .white
        numberLabel.alignment = .right
        numberLabel.shadow = { let s = NSShadow(); s.shadowBlurRadius = 6; s.shadowColor = .black; return s }()
        for view in [status, banner, numberLabel, controls] as [NSView] { addSubview(view) }
        controls.alphaValue = 0
        controls.isHidden = true
        controls.onInteraction = { [weak self] in self?.pointerMoved() }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Video"))

        session.observe(self) { [weak self] event in self?.handle(event) }
        voiceOver = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
            Task { @MainActor in if NSWorkspace.shared.isVoiceOverEnabled { self?.setControls(true) } else { self?.scheduleHide() } }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let aspect = session.player.aspect
        var size = CGSize(width: bounds.width, height: bounds.width / aspect)
        if size.height > bounds.height { size = CGSize(width: bounds.height * aspect, height: bounds.height) }
        let scale = window?.backingScaleFactor ?? 2
        // Whole pixels, or the picture would be resampled once more.
        size = CGSize(width: (size.width * scale).rounded() / scale, height: (size.height * scale).rounded() / scale)
        let origin = CGPoint(x: ((bounds.width - size.width) / 2 * scale).rounded() / scale, y: ((bounds.height - size.height) / 2 * scale).rounded() / scale)
        picture.frame = CGRect(origin: origin, size: size)
        picture.contentsScale = scale
        feedLayer?.frame = picture.frame
        shade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: min(180, bounds.height))
        shade.startPoint = CGPoint(x: 0.5, y: 1)
        shade.endPoint = CGPoint(x: 0.5, y: 0)
        CATransaction.commit()
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        session.player.renderer.setDrawableSize(pixels)
        session.player.setPictureHeight(Int(pixels.height))

        let width = min(720, bounds.width - 32)
        controls.frame = CGRect(x: ((bounds.width - width) / 2).rounded(), y: 16, width: max(0, width), height: ControlBar.height)
        let top = bounds.height - safeAreaInsets.top
        banner.frame = CGRect(x: 20, y: top - 92, width: min(400, bounds.width - 40), height: 72)
        numberLabel.frame = CGRect(x: bounds.width - 220, y: top - 64, width: 200, height: 44)
        status.frame = bounds
    }

    /// The layer Picture in Picture starts from and returns to.
    func showFeed(_ next: CALayer?) {
        feedLayer?.removeFromSuperlayer()
        feedLayer = next
        guard let next else { return }
        // Starting needs a size, and the next layout may come too late for it.
        next.frame = picture.frame
        layer?.insertSublayer(next, above: picture)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { session.player.renderer.start() } else { session.player.renderer.stop() }
    }

    // MARK: Events

    private func handle(_ event: Session.Event) {
        switch event {
        case .now:
            controls.update()
            status.reset()
            owesBanner = isTile
            if let now = session.now, !isTile { banner.show(now, programme: session.programme) } else { banner.hide(after: 0) }
        case .programme:
            controls.update()
            if let now = session.now { banner.refresh(now, programme: session.programme) }
        case .state:
            controls.update()
            status.update()
            if session.state == .playing { banner.hide(after: 2.5) }
            if isStill || NSWorkspace.shared.isVoiceOverEnabled { setControls(true) } else { scheduleHide() }
        case .tracks, .volume, .sources: controls.update()
        case .aspect: needsLayout = true
        case .minute: controls.update()
        default: break
        }
    }

    // MARK: Controls

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking.map(removeTrackingArea)
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) { pointerMoved() }
    override func mouseEntered(with event: NSEvent) { pointerMoved() }
    override func mouseExited(with event: NSEvent) { if !mustStay { setControls(false) } }

    func pointerMoved() {
        guard !isTile, session.now != nil else { return }
        setControls(true)
        scheduleHide()
    }

    /// Nothing moves until somebody presses play.
    private var isStill: Bool { session.state == .paused || session.state == .ended }

    private var mustStay: Bool {
        isStill || controls.isBusy || NSWorkspace.shared.isVoiceOverEnabled
    }

    private func scheduleHide() {
        hideTimer?.invalidate()
        guard showsControls else { return }
        hideTimer = .scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let point = self.convert(self.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
                if self.mustStay || self.controls.frame.contains(point) || self.isPointerInTitleBar { return self.scheduleHide() }
                self.setControls(false)
                if self.bounds.contains(point), self.window?.isKeyWindow == true { NSCursor.setHiddenUntilMouseMoves(true) }
            }
        }
    }

    /// The title bar goes with the controls, so it counts as one of them.
    private var isPointerInTitleBar: Bool {
        guard let window else { return false }
        let point = window.mouseLocationOutsideOfEventStream
        return point.y > window.contentLayoutRect.maxY && NSRect(origin: .zero, size: window.frame.size).contains(point)
    }

    private func setControls(_ visible: Bool) {
        let visible = visible && !isTile && session.now != nil
        guard visible != showsControls else { return }
        showsControls = visible
        if visible { controls.isHidden = false; controls.update() }
        controls.setTicking(visible)
        let time = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : visible ? 0.15 : 0.25
        NSAnimationContext.runAnimationGroup { context in
            context.duration = time
            controls.animator().alphaValue = visible ? 1 : 0
        } completionHandler: { [weak self] in
            // Invisible glass still costs the compositor.
            MainActor.assumeIsolated { if let self, !self.showsControls { self.controls.isHidden = true } }
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(time)
        shade.opacity = visible ? 1 : 0
        CATransaction.commit()
        onControls?(visible)
    }

    // MARK: Mouse and gestures

    override func mouseDown(with event: NSEvent) {
        if isTile { return }
        window?.makeFirstResponder(nextResponder)
        if event.clickCount == 2 { window?.toggleFullScreen(nil) } else if !showsControls { pointerMoved() }
    }

    override func accessibilityPerformPress() -> Bool { if isTile { onClickInTile?() }; return isTile }
    override func mouseUp(with event: NSEvent) { if isTile { onClickInTile?() } }
    override var mouseDownCanMoveWindow: Bool { !isTile }

    /// The system moves the window only by its title bar, which fades away
    /// over the picture.
    override func mouseDragged(with event: NSEvent) {
        guard !isTile, let window, !window.styleMask.contains(.fullScreen) else { return }
        window.performDrag(with: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isTile }

    override func menu(for _: NSEvent) -> NSMenu? {
        guard !isTile, let now = session.now else { return nil }
        typealias W = MainWindowController
        let menu = NSMenu()
        // The window names, ticks and disables these as in the menu bar.
        func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "") }
        func add(_ title: String, _ fill: (NSMenu, Session, Bool) -> Void) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), tracks = NSMenu()
            tracks.autoenablesItems = false
            fill(tracks, session, false)
            item.submenu = tracks
            menu.addItem(item)
        }
        menu.allowsContextMenuPlugIns = false
        add(String(localized: "Play"), #selector(W.togglePlay(_:)))
        if now.channel != nil { add(String(localized: "Go to Live"), #selector(W.goLive(_:))) }
        menu.addItem(.separator())
        add(String(localized: "Audio")) { TrackMenu.addAudio(to: $0, $1, header: $2) }
        add(String(localized: "Subtitles")) { TrackMenu.addSubtitles(to: $0, $1, header: $2) }
        menu.addItem(.separator())
        add(String(localized: "Picture in Picture"), #selector(W.togglePictureInPicture(_:)))
        let isFull = window?.styleMask.contains(.fullScreen) == true
        add(isFull ? String(localized: "Exit Full Screen") : String(localized: "Full Screen"), #selector(NSWindow.toggleFullScreen(_:)))
        menu.addItem(.separator())
        add(String(localized: "Enhance Picture"), #selector(W.toggleEnhance(_:)))
        add(String(localized: "Smooth Motion"), #selector(W.toggleSmoothMotion(_:)))
        if now.channel != nil {
            menu.addItem(.separator())
            add(String(localized: "Add to Favorites"), #selector(W.toggleFavorite(_:)))
        }
        return menu
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        controls.menuIsOpen = true
        pointerMoved()
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        controls.menuIsOpen = false
        pointerMoved()
    }

    override func magnify(with event: NSEvent) {
        guard !isTile, let window else { return }
        let isFull = window.styleMask.contains(.fullScreen)
        if event.phase == .began { pinch = 0 }
        let before = pinch
        pinch += event.magnification
        let limit: CGFloat = 0.15
        // Once per gesture, when it passes the limit.
        if !isFull, before <= limit, pinch > limit { window.toggleFullScreen(nil) }
        if isFull, before >= -limit, pinch < -limit { window.toggleFullScreen(nil) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard !isTile, session.canSeek, event.phase != [] else { return super.scrollWheel(with: event) }
        if event.phase == .began { swipe = 0 }
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) { swipe += event.scrollingDeltaX }
        if event.phase == .ended, abs(swipe) > 20 { session.skip((-Double(swipe) / 6).rounded()) }
    }

    // MARK: Number entry

    func enter(digit: Int) {
        digits = String((digits + "\(digit)").suffix(5))
        numberLabel.stringValue = digits
        digitTimer?.invalidate()
        digitTimer = .scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in MainActor.assumeIsolated { _ = self?.commitNumber() } }
    }

    func commitNumber() -> Bool {
        guard let number = Int(digits) else { return false }
        cancelNumber()
        if let channel = session.channel(number: number) { session.play(channel, at: .now) } else { NSSound.beep() }
        return true
    }

    @discardableResult
    func cancelNumber() -> Bool {
        defer { digits = ""; numberLabel.stringValue = ""; digitTimer?.invalidate() }
        return !digits.isEmpty
    }
}
