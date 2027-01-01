import AppKit
import TabiPlayback

/// The one bar of controls over the picture. Every button keeps its place;
/// what makes no sense right now is disabled.
final class ControlBar: NSView {
    static let height: CGFloat = 84

    var onInteraction: (() -> Void)?
    private let session: Session
    private let scrubber = Scrubber()
    private let elapsed = NSTextField(labelWithString: "")
    private let remaining = NSTextField(labelWithString: "")
    private let play: NSButton, back: NSButton, forward: NSButton, mute: NSButton, tracks: NSButton, pip: NSButton, full: NSButton
    private let live = LiveBadge()
    private let volume = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private var timer: Timer?
    /// A menu that belongs to the picture; the bar stays while it is open.
    var menuIsOpen = false

    var isBusy: Bool { menuIsOpen || scrubber.isDragging }

    init(session: Session) {
        self.session = session
        func button(_ symbol: String, _ label: String, _ action: Selector, size: CGFloat = 15) -> NSButton {
            let b = NSButton(image: Self.symbol(symbol, label, size), target: nil, action: action)
            b.isBordered = false
            b.toolTip = label
            b.setAccessibilityLabel(label)
            b.refusesFirstResponder = true
            b.contentTintColor = .white
            return b
        }
        play = button("play.fill", String(localized: "Play"), #selector(MainWindowController.togglePlay(_:)), size: 22)
        back = button("10.arrow.trianglehead.counterclockwise", String(localized: "Back 10 Seconds"), #selector(MainWindowController.skipBack(_:)))
        forward = button("10.arrow.trianglehead.clockwise", String(localized: "Forward 10 Seconds"), #selector(MainWindowController.skipForward(_:)))
        mute = button("speaker.wave.2.fill", String(localized: "Mute"), #selector(MainWindowController.toggleMute(_:)))
        tracks = button("captions.bubble", String(localized: "Audio and Subtitles"), #selector(showTracks))
        pip = button("pip.enter", String(localized: "Picture in Picture"), #selector(MainWindowController.togglePictureInPicture(_:)))
        full = button("arrow.up.left.and.arrow.down.right", String(localized: "Full Screen"), #selector(NSWindow.toggleFullScreen(_:)))
        super.init(frame: .zero)
        let glass = NSGlassEffectView()
        glass.style = .clear
        glass.cornerRadius = 22
        glass.tintColor = NSColor.black.withAlphaComponent(0.35)
        glass.effectIsInteractive = true
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
        let content = FlippedView()
        glass.contentView = content
        tracks.target = self
        live.target = self
        live.action = #selector(goLive)
        volume.controlSize = .small
        volume.target = self
        volume.action = #selector(volumeChanged)
        volume.refusesFirstResponder = true
        volume.setAccessibilityLabel(String(localized: "Volume"))
        for label in [elapsed, remaining] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = .white.withAlphaComponent(0.85)
        }
        remaining.alignment = .right
        scrubber.onStep = { [session] in session.skip($0) }
        scrubber.onSeek = { [weak self] fraction in
            guard let self, let duration = self.session.duration else { return }
            self.session.seek(to: fraction * duration)
        }
        scrubber.onDrag = { [weak self] in self?.onInteraction?(); self?.updateTime() }
        for view in [scrubber, elapsed, remaining, play, back, forward, live, mute, volume, tracks, pip, full] as [NSView] { content.addSubview(view) }
        content.onLayout = { [unowned self] size in arrange(size) }
        update()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) { onInteraction?() }
    /// Or the picture below would take it for a drag of the window.
    override func mouseDragged(with event: NSEvent) {}

    private static func symbol(_ name: String, _ label: String, _ size: CGFloat) -> NSImage {
        (NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()).withSymbolConfiguration(.init(pointSize: size, weight: .medium)) ?? NSImage()
    }

    /// Symbol, tooltip and spoken name say the same thing.
    private func name(_ button: NSButton, _ symbol: String, _ label: String, _ size: CGFloat) {
        guard button.toolTip != label || button.image?.accessibilityDescription != label || button === mute else { return }
        button.image = Self.symbol(symbol, label, size)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    var isInPictureInPicture = false { didSet { if isInPictureInPicture != oldValue { update() } } }

    private func arrange(_ size: CGSize) {
        let inset: CGFloat = 18, time: CGFloat = 58
        elapsed.frame = CGRect(x: inset, y: 13, width: time, height: 16)
        remaining.frame = CGRect(x: size.width - inset - time, y: 13, width: time, height: 16)
        scrubber.frame = CGRect(x: inset + time, y: 10, width: size.width - 2 * (inset + time), height: 22)
        var x = inset - 6
        let y: CGFloat = 36
        for (view, width) in [(play, 40), (back, 34), (forward, 34)] as [(NSView, CGFloat)] {
            view.frame = CGRect(x: x, y: y, width: width, height: 36)
            x += width + 2
        }
        x += 8
        live.frame = CGRect(x: x, y: y + 7, width: 58, height: 22)
        x += 58 + 14
        mute.frame = CGRect(x: x, y: y, width: 30, height: 36)
        volume.frame = CGRect(x: x + 32, y: y + 8, width: 84, height: 20)
        var end = size.width - inset + 6
        for view in [full, pip, tracks] {
            view.frame = CGRect(x: end - 34, y: y, width: 34, height: 36)
            end -= 38
        }
        // A narrow window keeps the slider out of the other buttons' way.
        volume.isHidden = volume.frame.maxX > end
    }

    func setTicking(_ on: Bool) {
        timer?.invalidate()
        timer = nil
        guard on else { return }
        timer = .scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateTime() } }
        updateTime()
    }

    func update() {
        let player = session.player
        let isPlaying = session.isRunning
        let playLabel = isPlaying ? String(localized: "Pause") : String(localized: "Play")
        name(play, isPlaying ? "pause.fill" : "play.fill", playLabel, 22)
        name(pip, isInPictureInPicture ? "pip.exit" : "pip.enter", isInPictureInPicture ? String(localized: "Exit Picture in Picture") : String(localized: "Picture in Picture"), 15)
        let isFull = window?.styleMask.contains(.fullScreen) == true
        name(full, isFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", isFull ? String(localized: "Exit Full Screen") : String(localized: "Full Screen"), 15)
        back.isEnabled = session.canSeek
        forward.isEnabled = session.canSeek
        let muteLabel = session.isSilent ? String(localized: "Unmute") : String(localized: "Mute")
        let volumeSymbol = session.isSilent ? "speaker.slash.fill" : player.volume < 0.34 ? "speaker.wave.1.fill" : player.volume < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        name(mute, volumeSymbol, muteLabel, 14)
        volume.floatValue = player.isMuted ? 0 : player.volume
        tracks.isEnabled = !player.tracks.tracks.filter { $0.kind != .video }.isEmpty
        let hasSubtitles = player.tracks.subtitle != nil
        tracks.image = Self.symbol(hasSubtitles ? "captions.bubble.fill" : "captions.bubble", String(localized: "Audio and Subtitles"), 15)
        updateTime()
    }

    private func updateTime() {
        live.isEnabled = session.now?.channel != nil
        live.isAtEdge = session.isAtLiveEdge
        if let duration = session.duration {
            let position = scrubber.isDragging ? scrubber.value * duration : session.position
            scrubber.isEnabled = session.canSeek
            if !scrubber.isDragging { scrubber.value = duration > 0 ? position / duration : 0 }
            elapsed.stringValue = Self.format(position)
            remaining.stringValue = "-" + Self.format(max(0, duration - position))
        } else if let programme = session.programme, session.now?.isLive == true {
            scrubber.isEnabled = false
            scrubber.value = programme.progress(at: .now)
            elapsed.stringValue = programme.start.formatted(date: .omitted, time: .shortened)
            remaining.stringValue = programme.stop.formatted(date: .omitted, time: .shortened)
        } else {
            scrubber.isEnabled = false
            scrubber.value = 0
            elapsed.stringValue = ""
            remaining.stringValue = ""
        }
        scrubber.setAccessibilityValue(elapsed.stringValue)
    }

    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds.isFinite ? seconds : 0))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    @objc private func volumeChanged() { onInteraction?(); session.setVolume(volume.floatValue, isSettled: NSApp.currentEvent?.type != .leftMouseDragged) }
    @objc private func goLive() { session.goLive() }

    @objc private func showTracks() {
        let menu = TrackMenu.make(session)
        menuIsOpen = true
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: tracks.bounds.height + 6), in: tracks)
        menuIsOpen = false
        onInteraction?()
    }
}

/// Audio and subtitle choices, for the control bar and the menu bar.
@MainActor
enum TrackMenu {
    static func make(_ session: Session) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        addAudio(to: menu, session, header: true)
        menu.addItem(.separator())
        addSubtitles(to: menu, session, header: true)
        return menu
    }

    static func addAudio(to menu: NSMenu, _ session: Session, header: Bool) {
        if header { menu.addItem(.sectionHeader(title: String(localized: "Audio"))) }
        let selection = session.player.tracks
        let audio = selection.tracks.filter { $0.kind == .audio }
        for (index, track) in audio.enumerated() {
            let name = self.name(track, index)
            if track.isDualMono {
                // One track with two languages, a Japanese speciality.
                for mode in MediaTrack.DualMono.allCases {
                    let title = switch mode {
                    case .main: String(localized: "Main Audio")
                    case .sub: String(localized: "Second Audio")
                    case .both: String(localized: "Main and Second Audio")
                    }
                    menu.addItem(ActionItem(audio.count > 1 ? "\(name), \(title)" : title, isOn: selection.audio == track.id && selection.dualMono == mode) {
                        session.player.selectAudio(track.id, dualMono: mode)
                    })
                }
            } else {
                menu.addItem(ActionItem(name, isOn: selection.audio == track.id) { session.player.selectAudio(track.id) })
            }
        }
        if audio.isEmpty { menu.addItem(disabled(String(localized: "None"))) }
    }

    static func addSubtitles(to menu: NSMenu, _ session: Session, header: Bool) {
        if header { menu.addItem(.sectionHeader(title: String(localized: "Subtitles"))) }
        let selection = session.player.tracks
        menu.addItem(ActionItem(String(localized: "Off"), isOn: selection.subtitle == nil) { session.selectSubtitle(nil) })
        for (index, track) in selection.tracks.filter({ $0.kind == .subtitle }).enumerated() {
            menu.addItem(ActionItem(name(track, index), isOn: selection.subtitle == track.id) { session.selectSubtitle(track.id) })
        }
    }

    private static func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private static func name(_ track: MediaTrack, _ index: Int) -> String {
        let language = track.language.flatMap { $0 == "und" ? nil : Locale.current.localizedString(forLanguageCode: $0) }
        let base = track.title ?? language ?? (track.kind == .subtitle ? String(localized: "Subtitles \(index + 1)") : String(localized: "Track \(index + 1)"))
        return track.channels > 2 ? "\(base) 5.1" : base
    }
}

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let body: () -> Void

    init(_ title: String, isOn: Bool = false, _ body: @escaping () -> Void) {
        self.body = body
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        state = isOn ? .on : .off
    }

    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }
    @objc private func run() { body() }
}

/// Red dot at the newest picture, hollow when behind. A click catches up.
final class LiveBadge: NSControl {
    var isAtEdge = false { didSet { if isAtEdge != oldValue { needsDisplay = true; describe() } } }
    override var isEnabled: Bool { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        describe()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func describe() {
        let label = isAtEdge ? String(localized: "Live") : String(localized: "Go to Live")
        toolTip = label
        setAccessibilityLabel(label)
    }

    override func draw(_: NSRect) {
        let alpha: CGFloat = isEnabled ? 1 : 0.3
        let dot = NSBezierPath(ovalIn: CGRect(x: 5, y: bounds.midY - 3.5, width: 7, height: 7))
        if isAtEdge { NSColor.systemRed.withAlphaComponent(alpha).setFill(); dot.fill() } else { NSColor.white.withAlphaComponent(alpha * 0.8).setStroke(); dot.lineWidth = 1.5; dot.stroke() }
        let text = NSAttributedString(string: String(localized: "LIVE", comment: "Badge"), attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.white.withAlphaComponent(isAtEdge ? alpha : alpha * 0.8)])
        text.draw(at: CGPoint(x: 17, y: bounds.midY - text.size().height / 2))
    }

    // At the newest picture it would only tune the same channel again.
    override func mouseDown(with event: NSEvent) { _ = accessibilityPerformPress() }
    override func accessibilityPerformPress() -> Bool { isEnabled && !isAtEdge && sendAction(action, to: target) }
}

/// A thin line that grows a knob under the pointer.
final class Scrubber: NSView {
    var value = 0.0 { didSet { if value != oldValue { needsDisplay = true } } }
    var isEnabled = false { didSet { if isEnabled != oldValue { needsDisplay = true } } }
    private(set) var isDragging = false
    var onSeek: ((Double) -> Void)?
    var onStep: ((TimeInterval) -> Void)?
    var onDrag: (() -> Void)?
    private var isHovered = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(String(localized: "Position"))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func accessibilityPerformIncrement() -> Bool { step(10) }
    override func accessibilityPerformDecrement() -> Bool { step(-10) }
    private func step(_ time: TimeInterval) -> Bool { if isEnabled { onStep?(time) }; return isEnabled }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with _: NSEvent) { isHovered = true }
    override func mouseExited(with _: NSEvent) { isHovered = false }

    override func draw(_: NSRect) {
        let height: CGFloat = isEnabled && (isHovered || isDragging) ? 6 : 4
        let track = CGRect(x: 4, y: bounds.midY - height / 2, width: bounds.width - 8, height: height)
        NSColor.white.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2).fill()
        let done = track.width * max(0, min(1, value))
        NSColor.white.withAlphaComponent(isEnabled ? 0.95 : 0.6).setFill()
        if done > 0 { NSBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: max(height, done), height: height), xRadius: height / 2, yRadius: height / 2).fill() }
        if isEnabled, isHovered || isDragging {
            NSColor.white.setFill()
            NSBezierPath(ovalIn: CGRect(x: track.minX + done - 6, y: bounds.midY - 6, width: 12, height: 12)).fill()
        }
    }

    private func move(_ event: NSEvent) {
        value = max(0, min(1, (convert(event.locationInWindow, from: nil).x - 4) / max(1, bounds.width - 8)))
        onDrag?()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        move(event)
    }

    override func mouseDragged(with event: NSEvent) { if isDragging { move(event) } }

    /// Seeks once, at the end: each seek is a new request to the provider.
    override func mouseUp(with _: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        onSeek?(value)
        needsDisplay = true
    }
}
