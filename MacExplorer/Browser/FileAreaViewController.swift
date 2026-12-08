import AppKit

protocol FileAreaDelegate: AnyObject {
    func fileArea(_ area: FileAreaViewController, open nodes: [FileNode])
    func fileAreaSelectionDidChange(_ area: FileAreaViewController)
    func fileArea(_ area: FileAreaViewController, userChoseSort key: SortKey, ascending: Bool)
    func fileArea(_ area: FileAreaViewController, userChoseThumbnailSize size: Double)
    /// The user showed or hid list columns (the header menu).
    func fileArea(_ area: FileAreaViewController, userSetColumns changes: [(ListColumn, Bool)])
    /// The user dragged (or double-clicked) column dividers: the widths given.
    func fileArea(_ area: FileAreaViewController, userResizedColumns widths: [ListColumn: Double])
    /// The user dragged a column header: every column id in the new order.
    func fileArea(_ area: FileAreaViewController, userReorderedColumns order: [String])
}

/// Shows one folder's items in the folder's own layout, with a status bar below.
///
/// It reports what the user chooses (sort, thumbnail size, columns) to its delegate; it never
/// stores settings itself. Settings come in through `show(folder:settings:)` and `apply(settings:)`.
final class FileAreaViewController: NSViewController {
    weak var delegate: FileAreaDelegate?

    let list = ListViewController()
    let thumbnails = ThumbnailViewController()
    private var presenter: (any FilePresenter)?

    private let container = NSView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let sizeSlider = NSSlider(
        value: FolderViewSettings.defaults.thumbnailSize,
        minValue: FolderViewSettings.thumbnailSizeRange.lowerBound,
        maxValue: FolderViewSettings.thumbnailSizeRange.upperBound, target: nil, action: nil)

    private(set) var folder: FolderIdentity?
    private(set) var settings = FolderViewSettings.defaults
    /// The folder itself, parent of the nodes shown.
    private(set) var rootNode: FileNode?
    private(set) var displayedNodes: [FileNode] = []

    var showHiddenFiles = true {
        didSet {
            if oldValue != showHiddenFiles { Task { await refreshDisplay() } }
        }
    }

    private var rawEntries: [FileEntry] = []
    /// True once the shown folder's listing (or the error reading it) has arrived. Nothing is
    /// displayed before, so the selection the folder was opened with waits for its items.
    private var hasListing = false
    private var nodesByName: [String: FileNode] = [:]
    private var loadError: (any Error)?
    private var pendingSelection: Set<String>?
    private var scrollToTopOnNextDisplay = false
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0
    /// The folder changed again while it was being read: one more read follows.
    private var needsReload = false
    private var displayGeneration = 0
    private var pendingDisplays = 0
    private(set) var isLoading = false
    /// How many times the folder was read (scripts check that a refresh did not read it again).
    private(set) var listingReads = 0

    /// Where Date Last Opened, Version and Comments come from (tests give their own, with a spy
    /// reader and a fake home).
    var attributes: ItemAttributeStore = .shared
    /// Folder sizes, shared by every window (two windows on one folder share each walk). The
    /// rows the list shows with a size observe theirs there (`updateSizeObservations`). Nil
    /// (tests that do not size): nothing is sized, and folders and packages show "--".
    var sizes: FolderSizeService? {
        didSet {
            guard sizes !== oldValue else { return }
            endSizeObservations(immediately: true)
            updateSizeObservations()
        }
    }
    /// A window nobody can see (minimised, hidden, covered) starts no size work: its rows keep
    /// their values and catch up when it is seen again. Scripted runs and tests count their
    /// windows, which are never on screen, as seen.
    var countsWindowAsSeen = AppEnvironment.isScripted
    /// The rows sized now, by `FileEntry.path`.
    private var sizeObservations: [String: ObservedSize] = [:]
    /// The states of those rows, as their Size cells and a sort by size use them.
    private var sizeStates: [String: SizeState] = [:]
    /// Raised at every state change, so a display sorted by size knows whether values came in
    /// while it was sorting.
    private var sizeStateVersion = 0
    /// While observations are made or ended together: the Size cells to format again at the end
    /// (one reload for a whole listing, not one per row).
    private var sizeCellsToReload: Set<String>?
    /// The folder's volume is local. Packages there are sized whatever Calculate all sizes says
    /// (a package is a file to the user, D14); on a network volume only the rows on screen are
    /// sized, packages included only with the option (Q6).
    private(set) var folderIsOnLocalVolume = true
    private var nodesByPath: [String: FileNode] = [:]
    /// The window closed (`stopSizing`).
    private var isSizingStopped = false

    private struct ObservedSize {
        let observation: SizeObservation
        /// What the observation was made for: a folder made again at the same path (a new file
        /// ID) is observed anew, so its walk saves its total under the new folder's ID.
        let fileID: UInt64?
        let isVolumeRoot: Bool
    }

    /// When a list sorted by size is sorted again as sizes arrive (§4.9). Tests shorten it.
    struct SizeResortTiming {
        /// The first re-sort after a display: once every row on screen has its size, or this
        /// long after the display, whichever comes first.
        var firstWait: Duration = .seconds(2)
        /// Later ones: at most one per this long.
        var between: Duration = .milliseconds(500)
        /// Deferred while the user is working in the list: tried again after this long.
        var retry: Duration = .milliseconds(250)
    }

    var sizeResortTiming = SizeResortTiming()
    /// The display (not a re-sort) sorted by size, and the last re-sort since. Both nil while
    /// that display is on its way (a folder being shown, or the list just switched to a sort by
    /// size, from another sort or from the thumbnails layout): re-sorts wait for it.
    private var sizeSortDisplayedAt: ContinuousClock.Instant?
    private var lastSizeResortAt: ContinuousClock.Instant?
    /// Sizes changed since the order shown was worked out.
    private var sizeResortWanted = false
    private var sizeResortTask: Task<Void, Never>?
    /// While waiting for a re-sort, how often "every row on screen has its size" is checked.
    private static let sizeResortPoll: Duration = .milliseconds(50)
    /// How many re-sorts were displayed (tests check sizes arriving together re-sort once).
    private(set) var sizeResortCount = 0
    /// This area's reads of those values for the rows on screen. Counted per area, so neither
    /// another window nor a parallel test ever makes this one look busy.
    private(set) var pendingAttributeLoads = 0
    /// The rows (by path) whose values this area is reading now, per attribute: a scroll or a
    /// resize reported while a read is in flight does not read the same rows again.
    private var lateValuesInFlight: [LateAttribute: Set<String>] = [:]
    /// The display waiting for every row's value of the sort column (Date Last Opened, Version
    /// or Comments): "Sorting…" shows if it takes more than `sortingNoticeDelay`.
    private var lateSortGeneration: Int?
    static let sortingNoticeDelay: Duration = .milliseconds(150)
    /// How many times rows were displayed (tests check a late-value sort displays once).
    private(set) var displayCount = 0

    /// True while contents are being read or sorted, or values read for the rows on screen
    /// (scripts wait on it).
    var isBusy: Bool { isLoading || pendingDisplays > 0 || pendingAttributeLoads > 0 }

    /// The status bar's text ("12 items, 4 GB available", or "Sorting…").
    var statusText: String { statusLabel.stringValue }

    /// The rows shown changed (the View Options panel enables Apply to Subfolders from them).
    var onDisplayChange: (() -> Void)?

    /// Whether the folder shows a subfolder (filtered as shown, so hidden folders count only
    /// while hidden files are shown): Apply to Subfolders has something to do.
    var showsSubfolders: Bool {
        rawEntries.contains { $0.isFolder && !$0.isSymbolicLink && (showHiddenFiles || !$0.isHidden) }
    }

    var selectedNodes: [FileNode] { presenter?.selectedNodes ?? [] }
    var preferredFirstResponder: NSView? { presenter?.firstResponderView }

    // MARK: View

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 600))
        addChild(list)
        addChild(thumbnails)

        let statusBar = NSView()
        let separator = NSBox()
        separator.boxType = .separator
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sizeSlider.controlSize = .small
        sizeSlider.isContinuous = true
        sizeSlider.target = self
        sizeSlider.action = #selector(sliderMoved(_:))
        sizeSlider.toolTip = String(localized: "Thumbnail size")

        messageLabel.alignment = .center
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.isHidden = true

        for view in [container, statusBar, separator, statusLabel, sizeSlider, messageLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        root.addSubview(container)
        root.addSubview(statusBar)
        statusBar.addSubview(separator)
        statusBar.addSubview(statusLabel)
        statusBar.addSubview(sizeSlider)
        container.addSubview(messageLabel)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: root.topAnchor),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 26),
            separator.topAnchor.constraint(equalTo: statusBar.topAnchor),
            separator.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
            statusLabel.centerXAnchor.constraint(equalTo: statusBar.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: statusBar.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: sizeSlider.leadingAnchor, constant: -12),
            sizeSlider.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -14),
            sizeSlider.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            sizeSlider.widthAnchor.constraint(equalToConstant: 110),
            messageLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            messageLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            messageLabel.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor, constant: -48),
        ])

        for presenter in [list, thumbnails] as [any FilePresenter] {
            presenter.onSelectionChange = { [weak self] in
                guard let self else { return }
                self.delegate?.fileAreaSelectionDidChange(self)
            }
            presenter.onOpen = { [weak self] nodes in
                guard let self else { return }
                self.delegate?.fileArea(self, open: nodes)
            }
        }
        list.onSortChange = { [weak self] key, ascending in
            guard let self else { return }
            self.delegate?.fileArea(self, userChoseSort: key, ascending: ascending)
        }
        list.onUserSetColumnVisibility = { [weak self] changes in
            guard let self else { return }
            self.delegate?.fileArea(self, userSetColumns: changes)
        }
        list.onUserResizedColumns = { [weak self] widths in
            guard let self else { return }
            self.delegate?.fileArea(self, userResizedColumns: widths)
        }
        list.onUserReorderedColumns = { [weak self] order in
            guard let self else { return }
            self.delegate?.fileArea(self, userReorderedColumns: order)
        }
        list.lateContent = { [weak self] node, attribute in
            self?.lateCellContent(node, attribute) ?? .empty
        }
        list.sizeContent = { [weak self] node in
            self?.sizeCellContent(node) ?? .dash
        }
        list.onVisibleRowsChange = { [weak self] rows in
            self?.loadLateValues(forRows: rows)
            // Rows on screen are sized first (and, on a network volume, only they are).
            self?.updateSizeObservations()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowOcclusionChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification,
            object: nil)
        view = root
    }

    // MARK: Showing a folder

    /// Shows `folder` with `settings`. The layout switches first, then the contents load.
    func show(folder: FolderIdentity, settings: FolderViewSettings, selecting names: Set<String>) {
        loadViewIfNeeded()
        // Only a change of folder stops a read in progress; a sort still running for the
        // previous folder must not be displayed here.
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        needsReload = false
        displayGeneration += 1
        lateSortGeneration = nil
        // What the user is doing in the list's header is for the folder shown so far. The same
        // folder renamed or moved (followed by the window) is still that folder.
        if self.folder.map({ !Self.isSameFolder($0, folder) }) ?? true { list.showsAnotherFolder() }
        self.folder = folder
        let values = try? folder.url.resourceValues(forKeys: Set(FileEntry.resourceKeys))
        rootNode = FileNode(entry: FileEntry(url: folder.url, values: values), parent: nil)
        rawEntries = []
        hasListing = false
        nodesByName = [:]
        displayedNodes = []
        loadError = nil
        pendingSelection = names
        scrollToTopOnNextDisplay = true
        // Before the new settings apply, so the new thumbnail size does not start Quick Look
        // requests for the items of the folder being left.
        thumbnails.clear()
        // The rows of the folder being left: their walks go on for the grace period (Back, a
        // look into a subfolder and out again), then stop.
        endSizeObservations(immediately: false)
        nodesByPath = [:]
        sizeSortDisplayedAt = nil
        lastSizeResortAt = nil
        sizeResortWanted = false
        folderIsOnLocalVolume =
            (try? folder.url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
        presenter?.display([], selecting: [], scrollToTop: true)
        apply(settings: settings, force: true)
        updateMessage()
        updateStatus()
        reload()
    }

    /// Where inodes last, a folder keeps its inode when renamed or moved; elsewhere it is known
    /// by its path. On one mounted volume: two volumes mounted at once can have one volume key
    /// (two exFAT volumes with one serial; two FAT volumes with one, see
    /// `FolderIdentity.volumeKey`), and the folders at one path on each are two folders.
    private static func isSameFolder(_ a: FolderIdentity, _ b: FolderIdentity) -> Bool {
        guard a.key.volume == b.key.volume, a.volumeRootPath == b.volumeRootPath,
            a.supportsPersistentIDs == b.supportsPersistentIDs
        else { return false }
        return a.supportsPersistentIDs ? a.inode == b.inode : a.key.path.utf8.elementsEqual(b.key.path.utf8)
    }

    /// Reads the folder again (it changed on disk). Selection and scroll position stay.
    ///
    /// A read in progress is not restarted: a large folder that keeps changing would never
    /// finish. It is read once more when the current read ends.
    func reload() {
        guard let folder else { return }
        guard !isLoading else {
            needsReload = true
            return
        }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        listingReads += 1
        let url = folder.url
        let path = folder.path
        loadTask = Task { [weak self] in
            let result: Result<[FileEntry], any Error>
            do {
                result = .success(try await FolderLoader.load(url))
            } catch {
                result = .failure(error)
            }
            guard let self, generation == self.loadGeneration else { return }
            // A privacy-protected place (or ~/Library) the user opened is one background work
            // may enter for the rest of the session; a refusal takes that back.
            switch result {
            case .success: PrivacyGrants.shared.recordListing(of: path, error: nil)
            case .failure(let error) where !(error is CancellationError):
                PrivacyGrants.shared.recordListing(of: path, error: error)
            case .failure: break
            }
            switch result {
            case .success(let entries):
                self.rawEntries = entries
                self.loadError = nil
            case .failure(let error) where error is CancellationError:
                self.isLoading = false
                return
            case .failure(let error):
                self.rawEntries = []
                self.loadError = error
            }
            self.hasListing = true
            // The folder's own details (shown when nothing is selected) change with its items.
            let fresh = URL(fileURLWithPath: FolderIdentity.fileSystemPath(url), isDirectory: true)
            if let values = try? fresh.resourceValues(forKeys: Set(FileEntry.resourceKeys)) {
                self.rootNode?.update(FileEntry(url: url, values: values))
            }
            await self.refreshDisplay()
            guard generation == self.loadGeneration else { return }
            self.isLoading = false
            if self.needsReload {
                self.needsReload = false
                self.reload()
            }
        }
    }

    /// Applies settings that changed (the user's choice here or in another window showing
    /// this folder).
    func apply(settings new: FolderViewSettings, force: Bool = false) {
        loadViewIfNeeded()
        let old = settings
        settings = new
        // The rows are sorted again for a new sort, and for a new layout while sorted by size:
        // the list orders folders by the sizes it knows, the thumbnails layout sizes nothing and
        // puts folders and packages by name below the files (Q7, D21). Without it, the layout
        // switched to would keep the order the other one worked out.
        let sortsAgain =
            !force
            && (new.sortKey != old.sortKey || new.sortAscending != old.sortAscending
                || (new.layout != old.layout && new.sortKey == .size))
        if sortsAgain && isSortingBySize {
            // Re-sorts as sizes arrive wait for that display: the first one's wait counts from it
            // (§4.9), and none runs on the timing of an earlier display or another layout's.
            sizeSortDisplayedAt = nil
            lastSizeResortAt = nil
        }
        if force || presenter == nil || new.layout != old.layout { install(new.layout) }
        // The list keeps its columns and look while the thumbnails are shown, so switching
        // back shows them at once.
        list.apply(ListAppearance(new), previous: force ? nil : ListAppearance(old))
        list.showSort(new.sortKey, ascending: new.sortAscending)
        if force || new.thumbnailSize != old.thumbnailSize {
            thumbnails.setThumbnailSize(new.thumbnailSize, final: true)
            sizeSlider.doubleValue = new.thumbnailSize
        }
        sizeSlider.isHidden = new.layout != .thumbnails
        // Which rows are sized depends on these two only: a sort by size starts no walk (D21).
        if force || new.calculateAllSizes != old.calculateAllSizes || new.layout != old.layout {
            updateSizeObservations()
        }
        // After the observations: the thumbnails layout has dropped the list's sizes by then.
        if sortsAgain { Task { await refreshDisplay() } }
    }

    func select(names: Set<String>) {
        guard hasListing else {
            pendingSelection = names
            return
        }
        presenter?.display(displayedNodes, selecting: names, scrollToTop: false)
    }

    func openSelection() {
        let nodes = selectedNodes
        if !nodes.isEmpty { delegate?.fileArea(self, open: nodes) }
    }

    /// Scripts: what dragging the size slider and letting go does.
    func simulateSliderChange(_ value: Double) {
        userSetThumbnailSize(value, final: true)
    }

    // MARK: Private

    private func install(_ layout: FolderLayout) {
        let next: any FilePresenter = layout == .list ? list : thumbnails
        guard presenter !== next else { return }
        let selection = Set(presenter?.selectedNodes.map(\.name) ?? [])
        let hadFocus = presenter.map { view.window?.firstResponder === $0.firstResponderView } ?? false
        presenter?.view.removeFromSuperview()
        let nextView = next.view
        nextView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(nextView, positioned: .below, relativeTo: messageLabel)
        NSLayoutConstraint.activate([
            nextView.topAnchor.constraint(equalTo: container.topAnchor),
            nextView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            nextView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            nextView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        presenter = next
        next.display(displayedNodes, selecting: selection, scrollToTop: false)
        if hadFocus { view.window?.makeFirstResponder(next.firstResponderView) }
    }

    /// Filters and sorts the listing, then shows it. A newer display, or a change of folder
    /// while sorting, drops this one.
    ///
    /// A sort by Date Last Opened, Version or Comments first reads that value for every row,
    /// then sorts once: rows never move as values arrive. Meanwhile the previous display stays
    /// (the header arrow has already moved), with "Sorting…" in the status bar if the wait
    /// passes 150 ms.
    ///
    /// A sort by size uses the sizes known now (`resortingBySize`: a re-sort as more arrive,
    /// §4.9). It is dropped if the user started working in the list meanwhile, and tried again.
    private func refreshDisplay(resortingBySize: Bool = false) async {
        // The listing's own display applies the filter and sort current by then.
        guard hasListing, let folder else { return }
        displayGeneration += 1
        let generation = displayGeneration
        let key = folder.key
        pendingDisplays += 1
        defer { pendingDisplays -= 1 }
        let visible = showHiddenFiles ? rawEntries : rawEntries.filter { !$0.isHidden }
        let sortKey = settings.sortKey
        let ascending = settings.sortAscending
        var values = SortValues()
        let sizeVersion = sizeStateVersion
        // Only the list sorts folders by their sizes; in the thumbnails layout they have none (Q7).
        if sortKey == .size, settings.layout == .list { values.folderSizes = knownFolderSizes() }
        if let attribute = sortKey.lateAttribute {
            lateSortGeneration = generation
            scheduleSortingNotice(for: generation)
            let loaded = await attributes.load(visible, wanted: [attribute], context: folder.path, qos: .utility)
            guard generation == displayGeneration, key == self.folder?.key else { return }
            // From what the load gave back, not from the store: in a folder of more rows than
            // the store keeps it has already dropped some, which would sort as having none.
            values = SortValues(loaded, sortingBy: attribute)
        }
        let sorted = await FileSorter.sortedInBackground(visible, by: sortKey, ascending: ascending, values: values)
        guard generation == displayGeneration, key == self.folder?.key else { return }
        // Rows never move under the user: a click, a scroll or a menu began during the sort.
        if resortingBySize, list.isInteracting {
            scheduleSizeResort()
            return
        }
        applyDisplay(sorted, resortingBySize: resortingBySize, sizeVersion: sizeVersion)
    }

    /// "Sorting…" once a late-value sort has waited `sortingNoticeDelay`, until it displays.
    private func scheduleSortingNotice(for generation: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: Self.sortingNoticeDelay)
            guard let self, self.lateSortGeneration == generation, generation == self.displayGeneration else { return }
            self.statusLabel.stringValue = String(localized: "Sorting…")
        }
    }

    /// Shows `entries`. `sizeVersion`: the size states the order was worked out from (sizes that
    /// came in since call for a re-sort).
    private func applyDisplay(_ entries: [FileEntry], resortingBySize: Bool = false, sizeVersion: Int? = nil) {
        lateSortGeneration = nil
        displayCount += 1
        let selection = pendingSelection ?? Set(selectedNodes.map(\.name))
        pendingSelection = nil
        var reused: [String: FileNode] = [:]
        reused.reserveCapacity(entries.count)
        var byPath: [String: FileNode] = [:]
        byPath.reserveCapacity(entries.count)
        let nodes = entries.map { entry -> FileNode in
            let node = nodesByName[entry.name] ?? FileNode(entry: entry, parent: rootNode)
            node.update(entry)
            reused[entry.name] = node
            byPath[entry.path] = node
            return node
        }
        nodesByName = reused
        nodesByPath = byPath
        displayedNodes = nodes
        rootNode?.children = nodes
        let scrollToTop = scrollToTopOnNextDisplay
        scrollToTopOnNextDisplay = false
        if isSortingBySize {
            if resortingBySize {
                lastSizeResortAt = .now
                sizeResortCount += 1
                // The selected row, or the top one, stays where it is on screen.
                list.keepsScrollAnchorOnNextDisplay = true
            } else {
                sizeSortDisplayedAt = .now
                lastSizeResortAt = nil
            }
            sizeResortWanted = sizeVersion.map { $0 != sizeStateVersion } ?? false
        }
        presenter?.display(nodes, selecting: selection, scrollToTop: scrollToTop)
        // The other layout reloads from `displayedNodes` when it is switched to.
        updateMessage()
        updateStatus()
        // Rows that came are sized, rows that left stop being sized (after their grace period).
        updateSizeObservations()
        if sizeResortWanted { scheduleSizeResort() }
        onDisplayChange?()
    }

    // MARK: Values read after the listing

    /// The late-value columns the list shows now (none in the thumbnails layout).
    private var shownLateAttributes: Set<LateAttribute> {
        guard settings.layout == .list else { return [] }
        return Set(settings.columns.filter(\.isVisible).compactMap(\.column.lateAttribute))
    }

    /// A lazy cell: empty while its value is being read, then the value, or what shows for
    /// none ("--" for Date Last Opened, blank for Version and Comments).
    private func lateCellContent(_ node: FileNode, _ attribute: LateAttribute) -> CellContent {
        let cell = attributes.cell(node.entry, attribute) { [list] date in
            list.dateText(date, column: .dateLastOpened)
        }
        switch cell {
        case .loading: return .empty
        case .missing: return attribute == .lastOpened ? .dash : .empty
        case .value(let text): return CellContent(text)
        }
    }

    /// Reads the shown late-value columns for the rows on screen that lack them, then formats
    /// those cells again.
    private func loadLateValues(forRows rows: Range<Int>) {
        let shown = shownLateAttributes
        guard let folder, !shown.isEmpty else { return }
        let nodes = displayedNodes[rows.clamped(to: displayedNodes.indices)]
        var entries: [FileEntry] = []
        var wanted: Set<LateAttribute> = []
        for entry in nodes.map(\.entry) {
            let lacking = shown.filter {
                attributes.cached(entry, $0) == nil && lateValuesInFlight[$0]?.contains(entry.path) != true
            }
            guard !lacking.isEmpty else { continue }
            entries.append(entry)
            wanted.formUnion(lacking)
        }
        guard !entries.isEmpty else { return }
        let paths = entries.map(\.path)
        for attribute in wanted { lateValuesInFlight[attribute, default: []].formUnion(paths) }
        pendingAttributeLoads += 1
        let store = attributes
        Task { [weak self] in
            await store.load(entries, wanted: wanted, context: folder.path, qos: .userInitiated)
            guard let self else { return }
            self.pendingAttributeLoads -= 1
            for attribute in wanted { self.lateValuesInFlight[attribute]?.subtract(paths) }
            guard folder.key == self.folder?.key else { return }
            self.reloadLateCells(for: entries)
        }
    }

    private func reloadLateCells(for entries: [FileEntry]) {
        let rows = IndexSet(entries.compactMap { entry in nodesByName[entry.name].flatMap { list.row(of: $0) } })
        list.reloadCells(rows: rows, columns: ListColumn.allCases.filter { $0.lateAttribute != nil })
    }

    // MARK: Folder sizes

    /// How a row's Size cell gets a value, if it does (§6.2).
    enum RowSizing: Equatable {
        /// Its folder is walked (`FolderSizeService`).
        case walk
        /// A mount point: the volume's used capacity, never walked.
        case capacity
    }

    /// Which rows are sized, only where sizes are shown (D21): in the list layout, folders while
    /// the folder's Calculate all sizes is on, and packages on a local volume always (D14; a
    /// package is a file to the user). Never a symbolic link (nothing is followed, D24), never a
    /// file (its own size is in its entry). A mount point shows its volume's used capacity, with
    /// the option only. Sorting by size changes none of this: it never starts a walk.
    static func sizing(of entry: FileEntry, layout: FolderLayout, calculateAllSizes: Bool, onLocalVolume: Bool)
        -> RowSizing?
    {
        guard layout == .list, entry.isDirectory, !entry.isSymbolicLink else { return nil }
        if entry.isVolume { return calculateAllSizes ? .capacity : nil }
        return calculateAllSizes || (entry.isPackage && onLocalVolume) ? .walk : nil
    }

    /// Makes the observations match the rows that are sized now, by path (never cancel and
    /// observe again, which would restart walks at every reload of a folder changing during a
    /// build):
    /// - a row still sized keeps its observation; only its priority follows the screen;
    /// - a row newly sized is observed;
    /// - a row that left the listing ends with the grace period (it may come back with the next
    ///   reload, or the user may come back);
    /// - a row still listed but no longer sized (Calculate all sizes turned off, the thumbnails
    ///   layout, scrolled off screen on a network volume) stops at once.
    ///
    /// Rows on screen come first, then those within two screens, then the rest. On a network
    /// volume only the rows on screen are observed (Q6).
    private func updateSizeObservations() {
        guard let sizes, let folder, !isSizingStopped else { return }
        let layout = settings.layout
        let calculates = settings.calculateAllSizes
        let local = folderIsOnLocalVolume
        let onScreen = layout == .list ? list.visibleRowRange : 0..<0
        let reach = max(onScreen.count, 1) * 2
        let nearby = max(0, onScreen.lowerBound - reach)..<(onScreen.upperBound + reach)
        var wanted: [String: (entry: FileEntry, priority: SizePriority)] = [:]
        for (row, node) in displayedNodes.enumerated() {
            let entry = node.entry
            guard Self.sizing(of: entry, layout: layout, calculateAllSizes: calculates, onLocalVolume: local) != nil
            else { continue }
            let visible = onScreen.contains(row)
            if !local && !visible { continue }
            wanted[entry.path] = (entry, visible ? .visible : nearby.contains(row) ? .nearby : .folder)
        }
        guard !wanted.isEmpty || !sizeObservations.isEmpty else { return }
        let active = windowIsSeen
        var changed = false
        sizeCellsToReload = []
        sizes.performBatch {
            for (path, observed) in sizeObservations where wanted[path] == nil {
                if nodesByPath[path] != nil {
                    observed.observation.cancelNow()
                    // Back to "--".
                    sizeCellsToReload?.insert(path)
                } else {
                    observed.observation.cancel()
                }
                sizeObservations[path] = nil
                if sizeStates.removeValue(forKey: path) != nil {
                    sizeStateVersion += 1
                    changed = true
                }
            }
            for (path, want) in wanted {
                let entry = want.entry
                if let observed = sizeObservations[path], observed.fileID == entry.fileID,
                    observed.isVolumeRoot == entry.isVolume
                {
                    observed.observation.priority = want.priority
                    observed.observation.isActive = active
                    continue
                }
                let request = SizeRequest(entry: entry, context: folder, isNetwork: !local)
                let observation = sizes.observe(request, priority: want.priority, isActive: active) {
                    [weak self] state in
                    self?.sizeStateChanged(path, state)
                }
                // The new observation first: a walk running for the row goes on.
                sizeObservations[path]?.observation.cancel()
                sizeObservations[path] = ObservedSize(
                    observation: observation, fileID: entry.fileID, isVolumeRoot: entry.isVolume)
                // A row other windows already observe gave no state change: its state is known.
                if sizeStates[path] != observation.state {
                    sizeStates[path] = observation.state
                    sizeStateVersion += 1
                    sizeCellsToReload?.insert(path)
                    changed = true
                }
            }
        }
        let cells = sizeCellsToReload ?? []
        sizeCellsToReload = nil
        reloadSizeCells(cells)
        if changed { scheduleSizeResort() }
    }

    /// A row's size changed: its cell shows it at once, and a list sorted by size is sorted again
    /// soon (`scheduleSizeResort`).
    private func sizeStateChanged(_ path: String, _ state: SizeState) {
        guard sizeStates[path] != state else { return }
        sizeStates[path] = state
        sizeStateVersion += 1
        if sizeCellsToReload != nil {
            sizeCellsToReload?.insert(path)
        } else {
            reloadSizeCells([path])
        }
        scheduleSizeResort()
    }

    private func reloadSizeCells(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        let rows = IndexSet(paths.compactMap { nodesByPath[$0].flatMap { list.row(of: $0) } })
        list.reloadCells(rows: rows, columns: [.size])
    }

    /// The Size cell of a folder or package: "--" while it is not sized or not known.
    private func sizeCellContent(_ node: FileNode) -> CellContent {
        guard let state = sizeStates[node.entry.path] else { return .dash }
        return SizeCellContent.content(for: state, locations: sizes?.locations ?? .current)
    }

    /// The sizes known now, of the rows that are sized (stale ones included): rows that are not
    /// sized sort as unknown, like their "--" cells (D21).
    private func knownFolderSizes() -> [String: Int64] {
        var known: [String: Int64] = [:]
        for (path, state) in sizeStates {
            if case .ready(let size, _) = state { known[path] = size.logical }
        }
        return known
    }

    /// The window is closing: every walk only it wanted stops now, and nothing is sized or sorted
    /// again here (a listing still being read when the window closed must not start walks).
    func stopSizing() {
        isSizingStopped = true
        sizeResortWanted = false
        endSizeObservations(immediately: true)
    }

    private func endSizeObservations(immediately: Bool) {
        guard !sizeObservations.isEmpty else { return }
        let ending = sizeObservations.values.map(\.observation)
        sizeObservations = [:]
        sizeStates = [:]
        sizeStateVersion += 1
        let end = {
            for observation in ending {
                if immediately { observation.cancelNow() } else { observation.cancel() }
            }
        }
        if let sizes { sizes.performBatch(end) } else { end() }
    }

    private var windowIsSeen: Bool {
        countsWindowAsSeen || view.window?.occlusionState.contains(.visible) == true
    }

    /// Minimised, hidden or covered, then seen again: what came due meanwhile is done now.
    @objc private func windowOcclusionChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === view.window, let sizes else { return }
        let active = windowIsSeen
        sizes.performBatch {
            for observed in sizeObservations.values { observed.observation.isActive = active }
        }
    }

    // MARK: Sorting by size while sizes arrive (§4.9)

    private var isSortingBySize: Bool { settings.layout == .list && settings.sortKey == .size }

    /// Sizes came in: a list sorted by size is sorted again, without moving rows under the user:
    /// - the first time after a display once every row on screen has its size, or 2 s after the
    ///   display, whichever comes first; then at most twice a second;
    /// - never while the user clicks, drags, scrolls, moves the selection or has a menu open
    ///   (`ListViewController.isInteracting`): tried again 250 ms later;
    /// - the selected row (or the top one) stays where it is on screen.
    private func scheduleSizeResort() {
        guard isSortingBySize, hasListing, !isSizingStopped else { return }
        sizeResortWanted = true
        guard sizeResortTask == nil else { return }
        sizeResortTask = Task { [weak self] in await self?.resortBySizeWhenDue() }
    }

    private func resortBySizeWhenDue() async {
        while sizeResortWanted {
            guard isSortingBySize, hasListing else {
                sizeResortWanted = false
                break
            }
            let now = ContinuousClock.now
            guard let due = nextSizeResort(now: now) else {
                // The display on its way sorts with every size known by then, and asks for a
                // re-sort itself if more came in while it sorted.
                sizeResortWanted = false
                break
            }
            if due > now {
                try? await Task.sleep(for: min(due - now, Self.sizeResortPoll))
                continue
            }
            if list.isInteracting {
                try? await Task.sleep(for: sizeResortTiming.retry)
                continue
            }
            sizeResortWanted = false
            await refreshDisplay(resortingBySize: true)
        }
        sizeResortTask = nil
    }

    /// When the next re-sort is due; nil while the display sorted by size is still to come. Before
    /// it, a list just switched to has no rows on screen yet, which would count as "every row on
    /// screen has its size" and re-sort at once, and no time to count the first wait from.
    private func nextSizeResort(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        if let last = lastSizeResortAt { return last + sizeResortTiming.between }
        guard let shown = sizeSortDisplayedAt else { return nil }
        if everyRowOnScreenHasItsSize { return now }
        return shown + sizeResortTiming.firstWait
    }

    /// Every sized row on screen has a value, or never will (it cannot be sized).
    private var everyRowOnScreenHasItsSize: Bool {
        for row in list.visibleRowRange where row < displayedNodes.count {
            let path = displayedNodes[row].entry.path
            guard sizeObservations[path] != nil else { continue }
            switch sizeStates[path] {
            case .ready?, .unavailable?: continue
            case .unknown?, .computing?, nil: return false
            }
        }
        return true
    }

    // MARK: Scripts and tests: sizes

    /// Each folder and package row shown, with the state its Size cell shows (`.unknown`, "--",
    /// for a row that is not sized).
    var sizedRowStates: [(name: String, state: SizeState)] {
        displayedNodes.filter { $0.entry.isDirectory && !$0.entry.isSymbolicLink }.map {
            ($0.name, sizeStates[$0.entry.path] ?? .unknown)
        }
    }

    /// A re-sort by size is waiting or running.
    var hasPendingSizeResort: Bool { sizeResortWanted || sizeResortTask != nil }

    var sizeObservationCount: Int { sizeObservations.count }

    func sizeObservation(at path: String) -> SizeObservation? { sizeObservations[path]?.observation }

    @objc private func sliderMoved(_ slider: NSSlider) {
        let type = NSApp.currentEvent?.type
        let isFinal = type != .leftMouseDown && type != .leftMouseDragged
        userSetThumbnailSize(slider.doubleValue.rounded(), final: isFinal)
    }

    /// The user is setting the thumbnail size (the status bar's slider, the View Options
    /// slider, View ▸ Increase/Decrease Icon Size): the thumbnails follow as it moves, and the
    /// size the user lets go at is recorded.
    func userSetThumbnailSize(_ value: Double, final: Bool) {
        loadViewIfNeeded()
        sizeSlider.doubleValue = value
        thumbnails.setThumbnailSize(value, final: final)
        if final {
            settings.thumbnailSize = value
            delegate?.fileArea(self, userChoseThumbnailSize: value)
        }
    }

    private func updateMessage() {
        if let loadError {
            messageLabel.stringValue = loadError.localizedDescription
            messageLabel.isHidden = false
        } else {
            messageLabel.isHidden = true
        }
    }

    private func updateStatus() {
        guard let folder else {
            statusLabel.stringValue = ""
            return
        }
        var text = String(localized: "\(displayedNodes.count) items")
        let values = try? folder.url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage {
            let formatted = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
            text += ", " + String(localized: "\(formatted) available")
        }
        statusLabel.stringValue = text
    }
}
