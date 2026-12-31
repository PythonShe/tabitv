import AppKit
import TabiPlayback

/// Waiting and trouble, shown in the middle of the picture.
final class StatusView: NSView {
    private let session: Session
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let retry = NSButton()
    private var timers: [Timer] = []
    private var isWaiting = false

    init(session: Session) {
        self.session = session
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        spinner.controlSize = .regular
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        label.shadow = { let s = NSShadow(); s.shadowBlurRadius = 5; s.shadowColor = .black; return s }()
        retry.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: String(localized: "Try Again"))?.withSymbolConfiguration(.init(pointSize: 17, weight: .medium))
        retry.toolTip = String(localized: "Try Again")
        retry.bezelStyle = .glass
        retry.controlSize = .extraLarge
        retry.borderShape = .circle
        retry.target = self
        retry.action = #selector(tryAgain)
        for view in [spinner, label, retry] as [NSView] { addSubview(view); view.isHidden = true }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self || hit === label || hit === spinner ? nil : hit
    }

    override func layout() {
        super.layout()
        let middle = CGPoint(x: bounds.midX, y: bounds.midY)
        spinner.frame = CGRect(x: middle.x - 16, y: middle.y - 16, width: 32, height: 32)
        let width = min(420, bounds.width - 40)
        let height = label.sizeThatFits(CGSize(width: width, height: 60)).height
        label.frame = CGRect(x: middle.x - width / 2, y: middle.y - (retry.isHidden ? 34 : 0) - (retry.isHidden ? height : 0), width: width, height: height)
        retry.frame = CGRect(x: middle.x - 20, y: middle.y - 56, width: 40, height: 40)
    }

    /// Another channel starts its own waiting.
    func reset() {
        show(nil, canRetry: false)
        update()
    }

    func update() {
        switch session.state {
        case .failed(let error): show(Self.text(for: error, isChannel: session.now?.channel != nil), canRetry: true)
        case .opening, .buffering: wait()
        case .idle, .playing, .paused, .ended: show(nil, canRetry: false)
        }
    }

    /// Short waits stay invisible: a spinner that flashes on every channel
    /// change is worse than none.
    private func wait() {
        guard !isWaiting else { return }
        show(nil, canRetry: false)
        isWaiting = true
        timers = [
            .scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.spinner.isHidden = false; self?.spinner.startAnimation(nil) }
            },
            .scheduledTimer(withTimeInterval: 10, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.label.stringValue = String(localized: "Reconnecting")
                    self.label.isHidden = false
                    self.needsLayout = true
                }
            },
        ]
    }

    private func show(_ text: String?, canRetry: Bool) {
        isWaiting = false
        timers.forEach { $0.invalidate() }
        timers = []
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        label.stringValue = text ?? ""
        label.isHidden = text == nil
        retry.isHidden = !canRetry
        needsLayout = true
        if let text { NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue]) }
    }

    @objc private func tryAgain() { session.retry() }

    static func text(for error: StreamError, isChannel: Bool) -> String {
        switch error {
        case .denied where !isChannel: String(localized: "The provider refused this video.")
        case .notFound where !isChannel: String(localized: "This video no longer exists.")
        case .server where !isChannel, .unreachable where !isChannel, .cancelled where !isChannel: String(localized: "The video cannot be reached.")
        case .timedOut where !isChannel: String(localized: "The server does not answer.")
        case .notAStream where !isChannel, .unsupported where !isChannel: String(localized: "This video cannot be played.")
        case .protected where !isChannel: String(localized: "This video is encrypted.")
        case .offline: String(localized: "This Mac is not connected to the internet.")
        case .denied: String(localized: "The provider refused this channel.")
        case .notFound: String(localized: "This channel no longer exists.")
        case .server, .unreachable, .cancelled: String(localized: "The channel cannot be reached.")
        case .timedOut: String(localized: "The channel does not answer.")
        case .notAStream, .unsupported: String(localized: "This channel cannot be played.")
        case .protected: String(localized: "This channel is encrypted.")
        case .ended: String(localized: "The broadcast has ended.")
        }
    }
}
