import AppKit
import TabiCatalog
import UniformTypeIdentifiers

/// One field that takes an address, a login message or a file.
final class AddSourceView: NSView, NSTextFieldDelegate {
    enum Style { case welcome, sheet }

    private let session: Session
    private let field = NSTextField()
    private let user = NSTextField()
    private let password = NSSecureTextField()
    private let add = NSButton(title: String(localized: "Add"), target: nil, action: nil)
    private let choose = NSButton()
    private let cancel = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let problem = NSTextField(wrappingLabelWithString: "")
    private let style: Style
    private var work: Task<Void, Never>?
    private var needsLogin = false { didSet { needsLayout = true } }
    var onDone: (() -> Void)?

    init(session: Session, style: Style) {
        self.session = session
        self.style = style
        super.init(frame: CGRect(x: 0, y: 0, width: 480, height: 190))
        field.placeholderString = String(localized: "Playlist or Server Address")
        user.placeholderString = String(localized: "User Name")
        password.placeholderString = String(localized: "Password")
        for f in [field, user, password] {
            f.controlSize = .large
            f.font = .systemFont(ofSize: 14)
            f.bezelStyle = .roundedBezel
            f.delegate = self
            f.cell?.usesSingleLineMode = true
            f.cell?.isScrollable = true
            f.contentType = f === user ? .username : f === password ? .password : .URL
        }
        choose.image = NSImage(systemSymbolName: "folder", accessibilityDescription: String(localized: "Open File"))
        choose.toolTip = String(localized: "Open File")
        choose.bezelStyle = .push
        choose.controlSize = .large
        choose.target = self
        choose.action = #selector(chooseFile)
        add.bezelStyle = .push
        add.controlSize = .large
        add.keyEquivalent = "\r"
        add.target = self
        add.action = #selector(submit)
        cancel.bezelStyle = .push
        cancel.controlSize = .large
        cancel.keyEquivalent = "\u{1B}"
        cancel.target = self
        cancel.action = #selector(close)
        cancel.isHidden = style == .welcome
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        problem.textColor = .systemRed
        problem.font = .systemFont(ofSize: 12)
        problem.maximumNumberOfLines = 2
        for view in [field, choose, user, password, problem, spinner, cancel, add] as [NSView] { addSubview(view) }
        registerForDraggedTypes([.fileURL, .URL, .string])
        updateButtons()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func focus() { window?.makeFirstResponder(field) }

    override func layout() {
        super.layout()
        let width: CGFloat = 440, height: CGFloat = 30
        let x = ((bounds.width - width) / 2).rounded()
        // The login fields have their place from the start: nothing jumps.
        var y = style == .welcome ? ((bounds.height - 70) / 2).rounded() : 20
        field.frame = CGRect(x: x, y: y, width: width - 46, height: height)
        choose.frame = CGRect(x: x + width - 40, y: y, width: 40, height: height)
        y += height + 10
        if style == .welcome { return layoutWelcome(x, y, width, height) }
        user.frame = CGRect(x: x, y: y, width: (width - 10) / 2, height: height)
        password.frame = CGRect(x: x + (width + 10) / 2, y: y, width: (width - 10) / 2, height: height)
        user.isHidden = !needsLogin
        password.isHidden = !needsLogin
        problem.frame = CGRect(x: x, y: needsLogin ? y + height + 8 : y, width: width, height: 34)
        y += height + 46
        add.sizeToFit()
        cancel.sizeToFit()
        let button = max(add.frame.width, cancel.frame.width, 80)
        add.frame = CGRect(x: x + width - button, y: y, width: button, height: height)
        cancel.frame = CGRect(x: x + width - 2 * button - 10, y: y, width: button, height: height)
        spinner.frame = CGRect(x: (cancel.isHidden ? add.frame.minX : cancel.frame.minX) - 28, y: y + 7, width: 16, height: 16)
    }

    /// The button has the end of the second line, the login the rest of it.
    private func layoutWelcome(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        add.sizeToFit()
        let button = max(add.frame.width, 90), login = (width - button - 20) / 2
        user.frame = CGRect(x: x, y: y, width: login, height: height)
        password.frame = CGRect(x: x + login + 10, y: y, width: login, height: height)
        add.frame = CGRect(x: x + width - button, y: y, width: button, height: height)
        user.isHidden = !needsLogin
        password.isHidden = !needsLogin
        spinner.frame = CGRect(x: x + width + 12, y: y + 7, width: 16, height: 16)
        problem.frame = CGRect(x: x, y: y + height + 10, width: width, height: 34)
    }

    func controlTextDidChange(_ note: Notification) {
        problem.stringValue = ""
        if note.object as? NSTextField === field, needsLogin { needsLogin = false }
        updateButtons()
    }

    private func updateButtons() {
        let isReady = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!needsLogin || !user.stringValue.isEmpty)
        add.isEnabled = isReady && work == nil
        field.isEnabled = work == nil
        choose.isEnabled = work == nil
    }

    /// Fills in what was pasted, dropped or opened, and starts.
    func take(_ text: String) {
        // The login asked for belongs to another server.
        needsLogin = false
        user.stringValue = ""
        password.stringValue = ""
        field.stringValue = text.trimmingCharacters(in: .whitespacesAndNewlines)
        updateButtons()
        submit()
    }

    @objc private func submit() {
        guard work == nil, !field.stringValue.isEmpty else { return }
        problem.stringValue = ""
        spinner.startAnimation(nil)
        let text = field.stringValue, name = needsLogin ? user.stringValue : nil, secret = needsLogin ? password.stringValue : nil
        work = Task {
            defer {
                work = nil
                spinner.stopAnimation(nil)
                updateButtons()
                // A disabled field loses the focus; whoever has to correct
                // something gets it back.
                if !problem.stringValue.isEmpty, let window, window.firstResponder === window { window.makeFirstResponder(needsLogin ? password : field) }
            }
            do {
                switch try await SourceDetector().detect(text, username: name, password: secret) {
                case .source(let source): try await save(source)
                case .needsLogin:
                    needsLogin = true
                    window?.makeFirstResponder(user)
                }
            } catch is CancellationError {} catch {
                problem.stringValue = SourceText.problem((error as? CatalogError) ?? .unreachable)
            }
        }
        updateButtons()
    }

    private func save(_ source: Source) async throws {
        let added = try await session.catalog.add(source)
        let refresher = session.refresher
        // The list fills while it loads; there is nothing to wait for here.
        Task { try? await refresher.refresh(added.id) }
        onDone?()
    }

    @objc private func close() {
        work?.cancel()
        onDone?()
    }

    // MARK: Files

    @objc private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.m3uPlaylist, .text, .gzip]
        panel.allowsMultipleSelection = false
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] answer in if answer == .OK, let url = panel.url { self?.take(file: url) } }
    }

    func take(file url: URL) {
        Task {
            do {
                let bookmark = try await Self.bookmark(url)
                try await save(Source(kind: .file, name: url.deletingPathExtension().lastPathComponent, url: "", bookmark: bookmark))
            } catch { problem.stringValue = SourceText.problem(CatalogError.notFound) }
        }
    }

    /// The file may be on a server that is asleep.
    @concurrent private static func bookmark(_ url: URL) async throws -> Data { try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]) }

    override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation { info.draggingPasteboard.canReadObject(forClasses: [NSURL.self, NSString.self]) ? .copy : [] }

    override func performDragOperation(_ info: any NSDraggingInfo) -> Bool {
        let board = info.draggingPasteboard
        if let url = (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first {
            if url.isFileURL { take(file: url) } else { take(url.absoluteString) }
            return true
        }
        guard let text = board.string(forType: .string) else { return false }
        take(text)
        return true
    }
}

/// Words for what went wrong with a source.
enum SourceText {
    static func problem(_ error: CatalogError) -> String {
        switch error {
        case .offline: String(localized: "This Mac is not connected to the internet.")
        case .unreachable: String(localized: "The server cannot be reached.")
        case .wrongLogin: String(localized: "The user name or password is wrong.")
        case .expired: String(localized: "The account has expired.")
        case .notFound: String(localized: "There is nothing at this address.")
        case .server: String(localized: "The server reported an error.")
        case .notAPlaylist: String(localized: "This is not a playlist.")
        case .empty: String(localized: "The playlist is empty.")
        }
    }

    static func problem(_ problem: Source.Problem) -> String {
        switch problem {
        case .offline: self.problem(CatalogError.offline)
        case .unreachable: self.problem(CatalogError.unreachable)
        case .wrongLogin: self.problem(CatalogError.wrongLogin)
        case .expired: self.problem(CatalogError.expired)
        case .notFound: self.problem(CatalogError.notFound)
        case .server: self.problem(CatalogError.server(0))
        case .notAPlaylist: self.problem(CatalogError.notAPlaylist)
        case .empty: self.problem(CatalogError.empty)
        }
    }
}

final class AddSourceSheet: NSViewController {
    let content: AddSourceView
    init(session: Session) {
        content = AddSourceView(session: session, style: .sheet)
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 480, height: 190)
        content.onDone = { [weak self] in self.map { $0.presentingViewController?.dismiss($0) } }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func loadView() { view = content }
    override func viewDidAppear() { super.viewDidAppear(); content.focus() }
}
