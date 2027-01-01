import AppKit
import TabiCatalog

/// Movies and series of all sources, and what is half watched.
final class LibraryViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    enum Kind: Int { case movies, series }
    private enum Item { case movie(Movie), series(Series), unfinished(Unfinished) }

    private let session: Session
    private let kindControl = NSSegmentedControl(labels: [String(localized: "Movies"), String(localized: "Series")], trackingMode: .selectOne, target: nil, action: nil)
    private let category = NSPopUpButton()
    private let collection = LibraryCollectionView()
    private let empty = NSTextField(labelWithString: "")
    private var kind = Kind.movies
    private var chosen: String?
    private var unfinished: [Unfinished] = []
    private var movies: [Movie] = []
    private var series: [Series] = []
    private var load: Task<Void, Never>?
    private var isStale = false
    private var detail: SeriesViewController?
    /// Room for the picture in the corner, so that it never covers the end.
    var bottomInset: CGFloat = 0 { didSet { if bottomInset != oldValue { applyInset() } } }

    init(session: Session) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
        session.observe(self) { [weak self] event in
            guard let self, isViewLoaded else { return }
            switch event {
            case .library: reload()
            // Marks and bars change with every save; the whole list only
            // follows when somebody comes back to it.
            case .history: isStale = true; if session.place == .library { reloadUnfinished() }
            case .place: if session.place == .library, isStale { reload() }
            default: break
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        kindControl.role = .tabs
        kindControl.selectedSegment = 0
        kindControl.target = self
        kindControl.action = #selector(kindChanged)
        category.target = self
        category.action = #selector(categoryChanged)
        category.setAccessibilityLabel(String(localized: "Category"))
        collection.collectionViewLayout = NSCollectionViewCompositionalLayout { [weak self] section, environment in self?.layout(section, environment) }
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.backgroundColors = [.clear]
        collection.register(PosterItem.self, forItemWithIdentifier: PosterItem.id)
        collection.register(SectionTitle.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: SectionTitle.id)
        collection.onOpen = { [weak self] in self?.open($0) }
        let scroll = NSScrollView()
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        empty.textColor = .secondaryLabelColor
        let root = NSView()
        for view in [scroll, kindControl, category, empty] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            kindControl.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), kindControl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            category.centerYAnchor.constraint(equalTo: kindControl.centerYAnchor), category.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20), category.widthAnchor.constraint(equalToConstant: 200),
            scroll.topAnchor.constraint(equalTo: kindControl.bottomAnchor, constant: 8), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: root.centerXAnchor), empty.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        view = root
        reload()
    }

    var keyView: NSView { detail?.keyView ?? collection }

    private func layout(_ section: Int, _ environment: any NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        let width = environment.container.effectiveContentSize.width - 40
        let gap: CGFloat = 16
        let result: NSCollectionLayoutSection
        if section == 0, unfinished.isEmpty {
            let none = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(1))
            return NSCollectionLayoutSection(group: .horizontal(layoutSize: none, subitems: [NSCollectionLayoutItem(layoutSize: none)]))
        }
        if section == 0 {
            // Half watched: one row that scrolls sideways.
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .fractionalHeight(1)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .absolute(120), heightDimension: .absolute(220)), subitems: [item])
            result = NSCollectionLayoutSection(group: group)
            result.interGroupSpacing = gap
            result.orthogonalScrollingBehavior = .continuous
        } else {
            let columns = max(2, Int((width + gap) / (140 + gap)))
            let cell = ((width - gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
            let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(cell), heightDimension: .fractionalHeight(1)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute((cell * 1.5).rounded() + 40)), subitem: item, count: columns)
            group.interItemSpacing = .fixed(gap)
            result = NSCollectionLayoutSection(group: group)
            result.interGroupSpacing = gap
        }
        let header = NSCollectionLayoutBoundarySupplementaryItem(layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(34)), elementKind: NSCollectionView.elementKindSectionHeader, alignment: .top)
        if section == 0 { result.boundarySupplementaryItems = [header] }
        result.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 20, bottom: 20, trailing: 20)
        return result
    }

    private func applyInset() {
        for scroll in [collection.enclosingScrollView, detail?.keyView.enclosingScrollView] {
            scroll?.automaticallyAdjustsContentInsets = false
            scroll?.contentInsets.bottom = bottomInset
        }
    }

    /// Something else was chosen; a refresh leaves the shelves where they are.
    private var startsAtTop = false

    private func reload() {
        load?.cancel()
        load = Task {
            let catalog = session.catalog, kind = kind
            let categories = (try? await kind == .movies ? catalog.movieCategories() : catalog.seriesCategories()) ?? []
            let chosen = chosen.flatMap { categories.contains($0) ? $0 : nil }
            let movies = kind == .movies ? (try? await catalog.movies(category: chosen)) ?? [] : []
            let series = kind == .series ? (try? await catalog.series(category: chosen)) ?? [] : []
            let unfinished = (try? await catalog.unfinished()) ?? []
            // All at once: the collection reads these while it scrolls.
            guard !Task.isCancelled else { return }
            (self.chosen, self.movies, self.series, self.unfinished) = (chosen, movies, series, unfinished)
            isStale = false
            category.removeAllItems()
            category.addItem(withTitle: String(localized: "All Categories"))
            category.menu?.addItem(.separator())
            for name in categories { category.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: "")) }
            category.selectItem(at: chosen.flatMap { categories.firstIndex(of: $0) }.map { $0 + 2 } ?? 0)
            category.isEnabled = !categories.isEmpty
            collection.reloadData()
            if startsAtTop { startsAtTop = false; collection.scroll(.zero) }
            let isEmpty = kind == .movies ? movies.isEmpty : series.isEmpty
            empty.stringValue = kind == .movies ? String(localized: "No Movies") : String(localized: "No Series")
            empty.isHidden = !isEmpty || !unfinished.isEmpty || detail != nil
        }
    }

    private func reloadUnfinished() {
        Task {
            let list = (try? await session.catalog.unfinished()) ?? []
            guard list != unfinished else { return }
            unfinished = list
            collection.reloadSections([0])
        }
    }

    @objc private func kindChanged() {
        kind = Kind(rawValue: kindControl.selectedSegment) ?? .movies
        chosen = nil
        startsAtTop = true
        (movies, series) = ([], [])
        collection.reloadData()
        reload()
    }

    @objc private func categoryChanged() {
        chosen = category.indexOfSelectedItem < 2 ? nil : category.titleOfSelectedItem
        startsAtTop = true
        reload()
    }

    // MARK: Series

    func open(_ series: Series) {
        loadViewIfNeeded()
        closeSeries()
        let next = SeriesViewController(session: session, series: series)
        next.onBack = { [weak self] in self?.closeSeries() }
        addChild(next)
        next.view.frame = view.bounds
        next.view.autoresizingMask = [.width, .height]
        for sub in view.subviews { sub.isHidden = true }
        view.addSubview(next.view)
        detail = next
        applyInset()
        view.window?.makeFirstResponder(next.keyView)
    }

    private func closeSeries() {
        guard let old = detail else { return }
        detail = nil
        old.view.removeFromSuperview()
        old.removeFromParent()
        for sub in view.subviews { sub.isHidden = false }
        empty.isHidden = !(kind == .movies ? movies.isEmpty : series.isEmpty) || !unfinished.isEmpty
        view.window?.makeFirstResponder(collection)
    }

    // MARK: Collection

    func numberOfSections(in _: NSCollectionView) -> Int { 2 }
    func collectionView(_: NSCollectionView, numberOfItemsInSection section: Int) -> Int { section == 0 ? unfinished.count : kind == .movies ? movies.count : series.count }

    private func item(_ path: IndexPath) -> Item? {
        if path.section == 0 { return unfinished.indices.contains(path.item) ? .unfinished(unfinished[path.item]) : nil }
        if kind == .movies { return movies.indices.contains(path.item) ? .movie(movies[path.item]) : nil }
        return series.indices.contains(path.item) ? .series(series[path.item]) : nil
    }

    func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let cell = view.makeItem(withIdentifier: PosterItem.id, for: path) as! PosterItem
        switch item(path) {
        case .movie(let m): cell.show(m.name, m.poster, progress: m.duration.flatMap { m.resume > 0 ? m.resume / $0 : nil }, isWatched: m.isWatched)
        case .series(let s): cell.show(s.name, s.poster, progress: nil, isWatched: false)
        case .unfinished(.movie(let m)): cell.show(m.name, m.poster, progress: m.duration.map { m.resume / $0 }, isWatched: false)
        case .unfinished(.episode(let e, let s)): cell.show("\(s.name) \(e.season)-\(e.number)", s.poster, progress: e.duration.map { e.resume / $0 }, isWatched: false)
        case nil: break
        }
        cell.onPress = { [weak self] in self?.open(path) }
        return cell
    }

    func collectionView(_ view: NSCollectionView, viewForSupplementaryElementOfKind kind: String, at path: IndexPath) -> NSView {
        let title = view.makeSupplementaryView(ofKind: kind, withIdentifier: SectionTitle.id, for: path) as! SectionTitle
        title.label.stringValue = path.section == 0 && !unfinished.isEmpty ? String(localized: "Continue Watching") : ""
        return title
    }

    private func open(_ path: IndexPath) {
        switch item(path) {
        case .movie(let m), .unfinished(.movie(let m)): session.play(m)
        case .series(let s): open(s)
        case .unfinished(.episode(let e, let s)): session.play(e, of: s)
        case nil: break
        }
    }
}

private final class SectionTitle: NSView {
    static let id = NSUserInterfaceItemIdentifier("title")
    let label = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.autoresizingMask = [.width]
        label.frame = CGRect(x: -2, y: 8, width: frame.width, height: 20)
        addSubview(label)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// Opens on a click or Return, while arrows only move the selection.
private final class LibraryCollectionView: NSCollectionView {
    var onOpen: ((IndexPath) -> Void)?

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if event.clickCount == 1, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) { onOpen?(path) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) { selectionIndexPaths = [path] }
    }

    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode), let path = selectionIndexPaths.first { onOpen?(path) } else { super.keyDown(with: event) }
    }
}

private final class PosterItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("poster")
    var onPress: (() -> Void)?
    private let poster = LogoView(), name = NSTextField(labelWithString: ""), bar = ProgressLine(), check = NSImageView()

    override func loadView() {
        let root = FlippedView()
        poster.fills = true
        poster.cornerRadius = 8
        name.allowsExpansionToolTips = true
        name.maximumNumberOfLines = 2
        name.lineBreakMode = .byTruncatingTail
        name.cell?.wraps = true
        name.cell?.truncatesLastVisibleLine = true
        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: String(localized: "Watched"))
        check.symbolConfiguration = .init(paletteColors: [.white, .controlAccentColor])
        for view in [poster, name, bar, check] as [NSView] { root.addSubview(view) }
        root.onLayout = { [unowned self] size in
            let height = size.height - 40
            poster.frame = CGRect(x: 0, y: 0, width: size.width, height: height)
            bar.frame = CGRect(x: 8, y: height - 10, width: size.width - 16, height: 3)
            check.frame = CGRect(x: size.width - 26, y: 8, width: 18, height: 18)
            // Labels draw their text two points in.
            name.frame = CGRect(x: -2, y: height + 5, width: size.width + 4, height: 32)
        }
        root.setAccessibilityElement(true)
        root.setAccessibilityRole(.button)
        root.onPress = { [unowned self] in onPress?() }
        view = root
    }

    override var isSelected: Bool {
        didSet {
            poster.layer?.borderWidth = isSelected ? 3 : 0
            poster.layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
    }

    func show(_ title: String, _ image: String?, progress: Double?, isWatched: Bool) {
        view.layoutSubtreeIfNeeded()
        poster.show(image, name: title)
        name.show(title, size: 12)
        bar.value = progress
        check.isHidden = !isWatched
        view.setAccessibilityLabel(isWatched ? [title, String(localized: "Watched")].joined(separator: ", ") : title)
    }
}

/// The episodes of one series, by season.
final class SeriesViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private enum Row { case season(Int), episode(Episode) }
    private let session: Session, series: Series
    private let table = NSTableView()
    private let spinner = NSProgressIndicator()
    private let empty = NSTextField(labelWithString: String(localized: "No Episodes"))
    private let retry = NSButton()
    private var rows: [Row] = []
    var onBack: (() -> Void)?

    init(session: Session, series: Series) {
        self.session = session
        self.series = series
        super.init(nibName: nil, bundle: nil)
        session.observe(self) { [weak self] in if $0 == .history, self?.rows.isEmpty == false { self?.reload(fetch: false) } }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    var keyView: NSView { table }

    override func loadView() {
        let back = NSButton(image: NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: String(localized: "Back")) ?? NSImage(), target: self, action: #selector(goBack))
        back.bezelStyle = .glass
        back.borderShape = .circle
        back.toolTip = String(localized: "Back")
        back.keyEquivalent = "\u{1B}"
        let title = NSTextField(labelWithString: "")
        title.show(series.name, size: 20, weight: .semibold)
        title.allowsExpansionToolTips = true
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 44
        table.floatsGroupRows = false
        table.backgroundColor = .clear
        table.addTableColumn(NSTableColumn(identifier: .init("main")))
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(open)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        empty.textColor = .secondaryLabelColor
        empty.isHidden = true
        retry.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: String(localized: "Try Again"))
        retry.toolTip = String(localized: "Try Again")
        retry.bezelStyle = .glass
        retry.borderShape = .circle
        retry.controlSize = .large
        retry.target = self
        retry.action = #selector(tryAgain)
        retry.isHidden = true
        let root = NSView()
        for view in [back, title, scroll, spinner, empty, retry] as [NSView] { view.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(view) }
        NSLayoutConstraint.activate([
            back.topAnchor.constraint(equalTo: root.topAnchor, constant: 12), back.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            title.centerYAnchor.constraint(equalTo: back.centerYAnchor), title.leadingAnchor.constraint(equalTo: back.trailingAnchor, constant: 12), title.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),
            scroll.topAnchor.constraint(equalTo: back.bottomAnchor, constant: 12), scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10), scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            spinner.centerXAnchor.constraint(equalTo: root.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            empty.centerXAnchor.constraint(equalTo: root.centerXAnchor), empty.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            retry.centerXAnchor.constraint(equalTo: root.centerXAnchor), retry.topAnchor.constraint(equalTo: empty.bottomAnchor, constant: 12),
        ])
        view = root
        reload(fetch: true)
    }

    private func reload(fetch: Bool) {
        if rows.isEmpty { spinner.startAnimation(nil) }
        Task {
            var problem: String?
            var episodes: [Episode] = []
            do { episodes = try await fetch ? session.refresher.episodes(of: series) : session.catalog.storedEpisodes(of: series.id) } catch {
                problem = SourceText.problem((error as? CatalogError) ?? .unreachable)
                episodes = (try? await session.catalog.storedEpisodes(of: series.id)) ?? []
            }
            spinner.stopAnimation(nil)
            empty.stringValue = problem ?? String(localized: "No Episodes")
            retry.isHidden = problem == nil || !episodes.isEmpty
            let isFirst = rows.isEmpty, chosen = selectedEpisode?.id
            rows = Dictionary(grouping: episodes, by: \.season).sorted { $0.key < $1.key }.flatMap { [Row.season($0.key)] + $0.value.map(Row.episode) }
            empty.isHidden = !rows.isEmpty
            table.reloadData()
            // Progress is saved while an episode plays, and that comes here too.
            if isFirst { goToNext() } else if let index = rows.firstIndex(where: { if case .episode(let e) = $0 { e.id == chosen } else { false } }) { table.selectRowIndexes([index], byExtendingSelection: false) }
        }
    }

    private var selectedEpisode: Episode? { if rows.indices.contains(table.selectedRow), case .episode(let e) = rows[table.selectedRow] { e } else { nil } }

    /// The episode to go on with: the last one begun, or the one after the
    /// last one watched.
    private func goToNext() {
        func episode(_ row: Int) -> Episode? { if case .episode(let e) = rows[row] { e } else { nil } }
        let all = rows.indices.filter { episode($0) != nil }
        let last = all.lastIndex { episode($0).map { $0.resume > 0 || $0.isWatched } == true }
        guard let index = last.map({ episode(all[$0])!.resume > 0 ? $0 : min($0 + 1, all.count - 1) }) ?? all.indices.first else { return }
        let row = all[index]
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.layoutSubtreeIfNeeded()
        // With the row above it, which may be the name of the season.
        if !table.visibleRect.contains(table.rect(ofRow: row)) { table.scroll(CGPoint(x: 0, y: table.rect(ofRow: row - 1).minY)) }
    }

    @objc private func tryAgain() {
        empty.isHidden = true
        retry.isHidden = true
        reload(fetch: true)
    }

    @objc private func goBack() { onBack?() }

    @objc private func open() {
        guard rows.indices.contains(table.clickedRow), case .episode(let episode) = rows[table.clickedRow] else { return }
        session.play(episode, of: series)
    }

    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode), let episode = selectedEpisode { session.play(episode, of: series) } else { super.keyDown(with: event) }
    }

    func numberOfRows(in _: NSTableView) -> Int { rows.count }
    func tableView(_: NSTableView, isGroupRow row: Int) -> Bool { if case .season = rows[row] { true } else { false } }
    func tableView(_: NSTableView, shouldSelectRow row: Int) -> Bool { if case .episode = rows[row] { true } else { false } }
    func tableView(_: NSTableView, heightOfRow row: Int) -> CGFloat { if case .season = rows[row] { 30 } else { 44 } }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: EpisodeRow.identifier, owner: nil) as? EpisodeRow ?? EpisodeRow()
        switch rows[row] {
        case .season(let number): cell.show(season: number)
        case .episode(let episode): cell.show(episode)
        }
        return cell
    }

    private final class EpisodeRow: NSTableCellView {
        static let identifier = NSUserInterfaceItemIdentifier("episode")
        private let number = NSTextField(labelWithString: ""), title = NSTextField(labelWithString: ""), length = NSTextField(labelWithString: "")
        private let bar = ProgressLine(), check = NSImageView()
        private var isSeason = false

        init() {
            super.init(frame: .zero)
            identifier = Self.identifier
            number.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            number.textColor = .secondaryLabelColor
            number.alignment = .right
            title.lineBreakMode = .byTruncatingTail
            title.allowsExpansionToolTips = true
            length.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            length.textColor = .secondaryLabelColor
            length.alignment = .right
            check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: String(localized: "Watched"))
            check.contentTintColor = .secondaryLabelColor
            for view in [number, title, length, bar, check] as [NSView] { addSubview(view) }
            textField = title
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }

        override var backgroundStyle: NSView.BackgroundStyle {
            didSet { bar.tint = backgroundStyle == .emphasized ? .white : .controlAccentColor }
        }

        override func layout() {
            super.layout()
            let w = bounds.width
            number.frame = CGRect(x: 0, y: 13, width: 32, height: 17)
            title.frame = CGRect(x: isSeason ? 4 : 46, y: isSeason ? 7 : 13, width: max(0, w - 160), height: 17)
            check.frame = CGRect(x: w - 100, y: 14, width: 16, height: 16)
            length.frame = CGRect(x: w - 80, y: 13, width: 72, height: 17)
            bar.frame = CGRect(x: 46, y: 36, width: max(0, w - 54), height: 2)
        }

        func show(season: Int) {
            isSeason = true
            title.show(String(localized: "Season \(season)"), size: 13, weight: .semibold)
            number.stringValue = ""
            length.stringValue = ""
            bar.value = nil
            check.isHidden = true
            needsLayout = true
        }

        func show(_ episode: Episode) {
            isSeason = false
            number.stringValue = "\(episode.number)"
            title.show(episode.title.isEmpty ? String(localized: "Episode \(episode.number)") : episode.title, size: 13)
            length.stringValue = episode.duration.map(ControlBar.format) ?? ""
            bar.value = episode.duration.flatMap { episode.resume > 0 ? episode.resume / $0 : nil }
            check.isHidden = !episode.isWatched
            needsLayout = true
        }
    }
}
