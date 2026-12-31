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
        schedule.onChange = { [weak self] in self?.view.needsLayout = true }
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
        var frame = bounds, rest: CGRect?
        if !isWatching {
            let height = (320 / session.player.aspect).rounded()
            frame = CGRect(x: bounds.width - 336, y: 16, width: 320, height: min(240, height))
        } else if !isImmersive {
            (frame, rest) = Self.arrange(CGSize(width: bounds.width, height: top), aspect: session.player.aspect, hasSchedule: schedule.hasContent)
        }
        let inset = isWatching || session.now == nil ? 0 : frame.maxY + 16
        if guide.isViewLoaded { guide.bottomInset = inset }
        if library.isViewLoaded { library.bottomInset = inset }
        video.isHidden = session.now == nil && (!isWatching || welcome != nil)
        if isAnimating { video.animator().frame = frame } else { video.frame = frame }
        if let rest { schedule.view.frame = rest }
        schedule.view.isHidden = rest == nil
        for child in [guide, library] as [NSViewController] where child.isViewLoaded { child.view.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top) }
        welcome?.frame = CGRect(x: 0, y: 0, width: bounds.width, height: top)
    }

    /// The picture is as large as its shape allows, and the schedule gets the
    /// side that is left over. Without a schedule, or with too little room for
    /// one, the picture has everything and stands in the middle.
    static func arrange(_ area: CGSize, aspect: Double, hasSchedule: Bool) -> (picture: CGRect, schedule: CGRect?) {
        let all = CGRect(origin: .zero, size: area)
        guard hasSchedule, aspect > 0 else { return (all, nil) }
        let height = (area.width / aspect).rounded(), width = (area.height * aspect).rounded()
        // Three rows, or titles long enough to read.
        if area.height - height >= 120 {
            let (below, picture) = all.divided(atDistance: area.height - height, from: .minYEdge)
            return (picture, below)
        }
        if area.width - width >= 260 {
            let (picture, beside) = all.divided(atDistance: width, from: .minXEdge)
            return (picture, beside)
        }
        return (all, nil)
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
