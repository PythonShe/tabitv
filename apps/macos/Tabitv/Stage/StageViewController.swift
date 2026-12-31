import AppKit
import TabiCatalog

/// Holds the picture and whatever goes with it, and decides who gets which
/// part of the window.
final class StageViewController: NSViewController {
    private let session: Session
    let video: VideoView
    private let schedule: ScheduleViewController
    private(set) lazy var guide = GuideViewController(session: session)
    private(set) lazy var library = LibraryViewController(session: session)
    private var welcome: AddSourceView?

    /// The picture owns the whole window: no channel list, or full screen.
    var isImmersive = false { didSet { if isImmersive != oldValue { view.needsLayout = true } } }

    init(session: Session) {
        self.session = session
        video = VideoView(session: session)
        schedule = ScheduleViewController(session: session)
        super.init(nibName: nil, bundle: nil)
        addChild(schedule)
        session.observe(self) { [weak self] event in
            switch event {
            case .place, .now: self?.arrange()
            case .aspect: self?.view.needsLayout = true
            case .sources: self?.updateWelcome()
            default: break
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = StageView()
        root.onLayout = { [unowned self] in layout() }
        root.addSubview(schedule.view)
        root.addSubview(video)
        view = root
        video.onClickInTile = { [session] in session.show(.watch) }
        arrange()
    }

    private func arrange() {
        guard isViewLoaded else { return }
        switch session.place {
        case .watch: break
        case .guide: if guide.parent == nil { addChild(guide); view.addSubview(guide.view, positioned: .below, relativeTo: video) }
        case .library: if library.parent == nil { addChild(library); view.addSubview(library.view, positioned: .below, relativeTo: video) }
        }
        if guide.isViewLoaded { guide.view.isHidden = session.place != .guide || welcome != nil }
        if library.isViewLoaded { library.view.isHidden = session.place != .library || welcome != nil }
        let animates = view.window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animates ? 0.25 : 0
            context.allowsImplicitAnimation = animates
            isAnimating = animates
            layout()
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                self?.isAnimating = false
                self?.layout()
            }
        }
    }

    private var isAnimating = false

    private func layout() {
        let bounds = view.bounds, safe = view.safeAreaInsets
        let top = bounds.height - safe.top
        let isWatching = session.place == .watch
        video.isTile = !isWatching
        var frame = bounds
        if !isWatching {
            let height = (320 / session.player.aspect).rounded()
            frame = CGRect(x: bounds.width - 336, y: 16, width: 320, height: min(240, height))
        } else if !isImmersive {
            // Whole rows below the picture, or nothing.
            let height = (bounds.width / session.player.aspect).rounded()
            let isTight = top - height < 120 || session.now?.channel == nil
            frame = isTight ? CGRect(x: 0, y: 0, width: bounds.width, height: top) : CGRect(x: 0, y: top - height, width: bounds.width, height: height)
        }
        let inset = isWatching || session.now == nil ? 0 : frame.maxY + 16
        if guide.isViewLoaded { guide.bottomInset = inset }
        if library.isViewLoaded { library.bottomInset = inset }
        video.isHidden = session.now == nil && (!isWatching || welcome != nil)
        if isAnimating { video.animator().frame = frame } else { video.frame = frame }
        schedule.view.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, frame.minY))
        schedule.view.isHidden = !isWatching || isImmersive || frame.minY < 1
        for child in [guide, library] as [NSViewController] where child.isViewLoaded { child.view.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top) }
        welcome?.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top)
    }

    /// An empty app is one field to paste an address into.
    private func updateWelcome() {
        guard isViewLoaded else { return }
        if session.sources.isEmpty, welcome == nil {
            // The last source was removed from somewhere else.
            if session.place != .watch { session.show(.watch) }
            let view = AddSourceView(session: session, style: .welcome)
            view.onLateProblem = { [weak self] problem in
                guard let self else { return }
                let sheet = AddSourceSheet(session: self.session)
                presentAsSheet(sheet)
                sheet.content.fail(problem)
            }
            self.view.addSubview(view)
            welcome = view
            arrange()
            view.focus()
        } else if !session.sources.isEmpty, let old = welcome {
            welcome = nil
            old.removeFromSuperview()
            arrange()
        }
    }

    var welcomeView: AddSourceView? { welcome }
}

private final class StageView: NSView {
    var onLayout: (() -> Void)?
    override func layout() { super.layout(); onLayout?() }
}
