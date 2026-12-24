import AppKit
import os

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
    /// Where files dragged over this area are dropped: on one of the folders shown, or into
    /// the folder itself.
    weak var dropTarget: (any FileDropTarget)?

    let list = ListViewController()
    let thumbnails = ThumbnailViewController()
    private var presenter: (any FilePresenter)?

    private let container = NSView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    /// Shown while a drag would drop into the folder as a whole. The list draws its own.
    let dropFrame = DropFrameView()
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

    var isCutPath: ((String) -> Bool)? {
        didSet {
            list.isCutPath = isCutPath
            thumbnails.isCutPath = isCutPath
        }
    }
    var onContextMenu: (([FileNode]?) -> NSMenu?)? {
        didSet {
            list.onContextMenu = onContextMenu
            thumbnails.onContextMenu = onContextMenu
        }
    }
    var onReturnKey: (() -> Bool)? {
        didSet {
            list.onReturnKey = onReturnKey
            thumbnails.onReturnKey = onReturnKey
        }
    }
    var onSpaceKey: (() -> Bool)? {
        didSet {
            list.onSpaceKey = onSpaceKey
            thumbnails.onSpaceKey = onSpaceKey
        }
    }
    var onEscapeKey: (() -> Bool)? {
        didSet {
            list.onEscapeKey = onEscapeKey
            thumbnails.onEscapeKey = onEscapeKey
        }
    }

    private(set) var renameSession: InlineRenameSession?
    var isRenaming: Bool { renameSession != nil }

    private var rawEntries: [FileEntry] = []
    /// True once the shown folder's listing (or the error reading it) has arrived.
    private var hasListing = false
    /// Keyed by raw UTF-8 bytes so canonically equivalent NFC/NFD names never collide.
    private var nodesByName: [[UInt8]: [FileNode]] = [:]
    private var nodesByPath: [[UInt8]: FileNode] = [:]
    private var nodesByFileID: [UInt64: FileNode] = [:]
    private var loadError: (any Error)?
    private var pendingSelection: Set<[UInt8]>?
    /// Items just put in the folder (pasted or dropped), to select when the listing numbered
    /// `listing` or a later one is shown: the first one read after they arrived.
    private var arrivals: (names: Set<[UInt8]>, listing: Int)?
    /// The number of the listing the rows come from.
    private var shownListing = 0
    private var scrollToTopOnNextDisplay = false
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var needsReload = false
    private var displayGeneration = 0
    private var pendingDisplays = 0
    private(set) var isLoading = false
    /// How many times the folder was read (scripts check that a refresh did not read it again).
    private(set) var listingReads = 0

    /// Where Date Last Opened, Version and Comments come from.
    var attributes: ItemAttributeStore = .shared
    /// Folder sizes, shared by every window.
    var sizes: FolderSizeService? {
        didSet {
            guard sizes !== oldValue else { return }
            endSizeObservations(immediately: true)
            updateSizeObservations()
        }
    }
    /// Scripted runs and tests count offscreen windows as seen.
    var countsWindowAsSeen = AppEnvironment.isScripted
    private var sizeObservations: [[UInt8]: ObservedSize] = [:]
    private var sizeStates: [[UInt8]: SizeState] = [:]
    private var sizeStateVersion = 0
    private var sizeCellsToReload: Set<[UInt8]>?
    private(set) var folderIsOnLocalVolume = true
    private var isSizingStopped = false

    private var statusGeneration = 0
    private var statusTask: Task<Void, Never>?
    private var temporaryStatusTask: Task<Void, Never>?

    private struct ObservedSize {
        let observation: SizeObservation
        let fileID: UInt64?
        let isVolumeRoot: Bool
    }

    /// When a list sorted by size is sorted again as sizes arrive. Tests shorten it.
    struct SizeResortTiming {
        var firstWait: Duration = .seconds(2)
        var between: Duration = .milliseconds(500)
        var retry: Duration = .milliseconds(250)
    }

    var sizeResortTiming = SizeResortTiming()
    private var sizeSortDisplayedAt: ContinuousClock.Instant?
    private var lastSizeResortAt: ContinuousClock.Instant?
    private var sizeResortWanted = false
    private var sizeResortTask: Task<Void, Never>?
    private static let sizeResortPoll: Duration = .milliseconds(50)
    private(set) var sizeResortCount = 0
    private(set) var pendingAttributeLoads = 0
    private var lateValuesInFlight: [LateAttribute: Set<[UInt8]>] = [:]
    private var lateSortGeneration: Int?
    static let sortingNoticeDelay: Duration = .milliseconds(150)
    private(set) var displayCount = 0

    var isBusy: Bool { isLoading || pendingDisplays > 0 || pendingAttributeLoads > 0 }
    var statusText: String { statusLabel.stringValue }
    var onDisplayChange: (() -> Void)?

    var showsSubfolders: Bool {
        rawEntries.contains { $0.isFolder && !$0.isSymbolicLink && (showHiddenFiles || !$0.isHidden) }
    }

    var hasSelection: Bool { presenter?.hasSelection ?? false }
    var selectedNodes: [FileNode] { presenter?.selectedNodes ?? [] }
    var preferredFirstResponder: NSView? { presenter?.firstResponderView }

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        loadTask?.cancel()
        sizeResortTask?.cancel()
        statusTask?.cancel()
        temporaryStatusTask?.cancel()
    }

    // MARK: View

    override func loadView() {
        let root = FileAreaView(frame: NSRect(x: 0, y: 0, width: 760, height: 600))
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

        dropFrame.isHidden = true
        for view in [container, statusBar, separator, statusLabel, sizeSlider, messageLabel, dropFrame] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        root.addSubview(container)
        root.addSubview(statusBar)
        statusBar.addSubview(separator)
        statusBar.addSubview(statusLabel)
        statusBar.addSubview(sizeSlider)
        container.addSubview(messageLabel)
        container.addSubview(dropFrame)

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
            dropFrame.topAnchor.constraint(equalTo: container.topAnchor),
            dropFrame.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dropFrame.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            dropFrame.bottomAnchor.constraint(equalTo: container.bottomAnchor),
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
            presenter.isCutPath = isCutPath
            presenter.onContextMenu = onContextMenu
            presenter.onReturnKey = onReturnKey
            presenter.onSpaceKey = onSpaceKey
            presenter.onEscapeKey = onEscapeKey
            presenter.onValidateDrop = { [weak self] info, node in self?.dragOperation(info, onto: node) ?? [] }
            presenter.onAcceptDrop = { [weak self] info, node in self?.acceptDrop(info, onto: node) ?? false }
            // No drag begins while a name is being typed or applied: it would carry the old name.
            presenter.canDragItems = { [weak self] in self?.isRenaming == false }
            presenter.onDragEnded = { [weak self] urls, operation in
                // What the destination did, another app included: 0 nothing, 1 copy, 16 move, 32 Trash.
                Log.files.notice("Drag of \(urls.count) item(s) ended with operation \(operation.rawValue)")
                if operation == .delete { self?.dropTarget?.draggedToTrash(urls) }
            }
        }
        thumbnails.onWholeFolderDropTarget = { [weak self] targeted in self?.dropFrame.isHidden = !targeted }
        // Files released where neither the list nor the grid takes them (the column headers,
        // the status bar, a message) go into the folder shown.
        root.registerForDraggedTypes([.fileURL])
        root.onDragOver = { [weak self] info in
            guard let self else { return [] }
            let operation = self.dragOperation(info, onto: nil)
            self.dropFrame.isHidden = operation == []
            return operation
        }
        root.onDragLeft = { [weak self] in self?.dropFrame.isHidden = true }
        root.onDrop = { [weak self] info in
            self?.dropFrame.isHidden = true
            return self?.acceptDrop(info, onto: nil) ?? false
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
            self?.updateSizeObservations()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowOcclusionChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipboardDidChange(_:)), name: FileClipboard.didChangeNotification,
            object: nil)
        view = root
    }

    // MARK: Drag and drop

    /// What dropping on `node`, a folder among the items, would do; nil stands for the folder
    /// shown. Nothing while a name is being typed or applied, as for Paste: the folder under
    /// the pointer may be the one about to change its name.
    private func dragOperation(_ info: any NSDraggingInfo, onto node: FileNode?) -> NSDragOperation {
        guard !isRenaming, let destination = node?.url ?? folder?.url else { return [] }
        return dropTarget?.dragOperation(for: info, onto: destination) ?? []
    }

    private func acceptDrop(_ info: any NSDraggingInfo, onto node: FileNode?) -> Bool {
        guard !isRenaming, let destination = node?.url ?? folder?.url else { return false }
        return dropTarget?.acceptDrop(info, onto: destination) ?? false
    }

    // MARK: Inline Rename & Cut State

    @discardableResult
    func beginInlineRename(
        for node: FileNode,
        operations: FileOperations,
        onEnd: (@MainActor (_ renamedTo: String?) -> Void)? = nil
    ) -> Bool {
        guard let folder, let presenter else { return false }
        endInlineRename(quietly: true)
        guard let session = presenter.beginInlineRename(
            for: node,
            folderPath: folder.path,
            operations: operations,
            onEnd: { [weak self] renamedTo in
                self?.renameSession = nil
                onEnd?(renamedTo)
            }
        ) else { return false }
        renameSession = session
        return true
    }

    func endInlineRename(quietly: Bool = true) {
        guard let session = renameSession else { return }
        renameSession = nil
        if quietly {
            session.endQuietly()
        } else {
            session.cancel()
        }
    }

    func refreshCutAppearance() {
        presenter?.refreshCutAppearance()
    }

    /// O(1) lookup of a currently displayed node matching `entry` (exact path bytes first, then fileID).
    func listedNode(matching entry: FileEntry) -> FileNode? {
        if let byPath = nodesByPath[Array(entry.path.utf8)] {
            if entry.fileID == nil || byPath.entry.fileID == nil || byPath.entry.fileID == entry.fileID {
                return byPath
            }
            // Item at path was replaced by a different file: do not confuse them.
            return nil
        }
        if let fileID = entry.fileID, let byID = nodesByFileID[fileID] {
            return byID
        }
        return nil
    }

    /// O(1) lookup by exact disk filename bytes.
    func node(named diskName: String) -> FileNode? {
        nodesByName[Array(diskName.utf8)]?.first
    }

    @objc private func clipboardDidChange(_ notification: Notification) {
        refreshCutAppearance()
    }

    // MARK: Showing a folder

    /// Shows `folder` with `settings`. The layout switches first, then the contents load.
    func show(folder: FolderIdentity, settings: FolderViewSettings, selecting names: Set<String>) {
        loadViewIfNeeded()
        endInlineRename(quietly: true)
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        needsReload = false
        displayGeneration += 1
        lateSortGeneration = nil
        if self.folder.map({ !Self.isSameFolder($0, folder) }) ?? true { list.showsAnotherFolder() }
        self.folder = folder
        let values = try? folder.url.resourceValues(forKeys: Set(FileEntry.resourceKeys))
        rootNode = FileNode(entry: FileEntry(url: folder.url, values: values), parent: nil)
        rawEntries = []
        hasListing = false
        nodesByName = [:]
        nodesByPath = [:]
        nodesByFileID = [:]
        displayedNodes = []
        loadError = nil
        pendingSelection = Set(names.map { Array($0.utf8) })
        arrivals = nil
        scrollToTopOnNextDisplay = true
        thumbnails.clear()
        endSizeObservations(immediately: false)
        sizeSortDisplayedAt = nil
        lastSizeResortAt = nil
        sizeResortWanted = false
        folderIsOnLocalVolume =
            (try? folder.url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
        presenter?.display([], selecting: Set<[UInt8]>(), scrollToTop: true)
        apply(settings: settings, force: true)
        updateMessage()
        updateStatus()
        reload()
    }

    private static func isSameFolder(_ a: FolderIdentity, _ b: FolderIdentity) -> Bool {
        guard a.key.volume == b.key.volume, a.volumeRootPath == b.volumeRootPath,
            a.supportsPersistentIDs == b.supportsPersistentIDs
        else { return false }
        return a.supportsPersistentIDs ? a.inode == b.inode : a.key.path.utf8.elementsEqual(b.key.path.utf8)
    }

    /// Reads the folder again, and selects and reveals `names` once they are listed: items
    /// that have just been put in the folder, which the rows do not show yet.
    func reload(selectingArrivals names: Set<String>) {
        // The listing that will show them: the one this starts, or, if one is being read, the
        // one after it.
        arrivals = (Set(names.map { Array($0.utf8) }), loadGeneration + 1)
        reload()
    }

    /// Reads the folder again (it changed on disk). Selection and scroll position stay.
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
            let result: Result<([FileEntry], FileEntry?), any Error>
            do {
                let entries = try await FolderLoader.load(url)
                let rootEntry: FileEntry? = await Task.detached(priority: .userInitiated) {
                    let fresh = URL(fileURLWithPath: FolderIdentity.fileSystemPath(url), isDirectory: true)
                    guard let values = try? fresh.resourceValues(forKeys: Set(FileEntry.resourceKeys)) else {
                        return nil
                    }
                    return FileEntry(url: url, values: values)
                }.value
                result = .success((entries, rootEntry))
            } catch {
                result = .failure(error)
            }
            guard let self, generation == self.loadGeneration else { return }
            self.shownListing = generation
            switch result {
            case .success: PrivacyGrants.shared.recordListing(of: path, error: nil)
            case .failure(let error) where !(error is CancellationError):
                PrivacyGrants.shared.recordListing(of: path, error: error)
            case .failure: break
            }
            switch result {
            case .success(let (entries, rootEntry)):
                self.rawEntries = entries
                self.loadError = nil
                if let rootEntry { self.rootNode?.update(rootEntry) }
            case .failure(let error) where error is CancellationError:
                self.isLoading = false
                return
            case .failure(let error):
                self.rawEntries = []
                self.loadError = error
            }
            self.hasListing = true
            await self.refreshDisplay()
            guard generation == self.loadGeneration else { return }
            self.isLoading = false
            if self.needsReload {
                self.needsReload = false
                self.reload()
            }
        }
    }

    /// Applies settings that changed (the user's choice here or in another window showing this folder).
    func apply(settings new: FolderViewSettings, force: Bool = false) {
        loadViewIfNeeded()
        let old = settings
        settings = new
        let sortsAgain =
            !force
            && (new.sortKey != old.sortKey || new.sortAscending != old.sortAscending
                || (new.layout != old.layout && new.sortKey == .size))
        if sortsAgain && isSortingBySize {
            sizeSortDisplayedAt = nil
            lastSizeResortAt = nil
        }
        if force || presenter == nil || new.layout != old.layout { install(new.layout) }
        list.apply(ListAppearance(new), previous: force ? nil : ListAppearance(old))
        list.showSort(new.sortKey, ascending: new.sortAscending)
        if force || new.thumbnailSize != old.thumbnailSize {
            thumbnails.setThumbnailSize(new.thumbnailSize, final: true)
            sizeSlider.doubleValue = new.thumbnailSize
        }
        sizeSlider.isHidden = new.layout != .thumbnails
        if force || new.calculateAllSizes != old.calculateAllSizes || new.layout != old.layout {
            updateSizeObservations()
        }
        if sortsAgain { Task { await refreshDisplay() } }
    }

    func select(names: Set<String>) {
        let byteNames = Set(names.map { Array($0.utf8) })
        guard hasListing else {
            pendingSelection = byteNames
            return
        }
        presenter?.select(names: byteNames)
    }

    func openSelection() {
        let nodes = selectedNodes
        if !nodes.isEmpty { delegate?.fileArea(self, open: nodes) }
    }

    /// Scripts: what dragging the size slider and letting go does.
    func simulateSliderChange(_ value: Double) {
        userSetThumbnailSize(value, final: true)
    }

    func showTemporaryStatus(_ message: String, duration: Duration = .seconds(2)) {
        temporaryStatusTask?.cancel()
        statusLabel.stringValue = message
        temporaryStatusTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            self.temporaryStatusTask = nil
            self.updateStatus()
        }
    }

    // MARK: Private

    private func install(_ layout: FolderLayout) {
        let next: any FilePresenter = layout == .list ? list : thumbnails
        guard presenter !== next else { return }
        endInlineRename(quietly: true)
        let selection = Set(presenter?.selectedNodes.map { Array($0.name.utf8) } ?? [])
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

    private func refreshDisplay(resortingBySize: Bool = false) async {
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
        if sortKey == .size, settings.layout == .list { values.folderSizes = knownFolderSizes() }
        if let attribute = sortKey.lateAttribute {
            lateSortGeneration = generation
            scheduleSortingNotice(for: generation)
            let loaded = await attributes.load(visible, wanted: [attribute], context: folder.path, qos: .utility)
            guard generation == displayGeneration, key == self.folder?.key else { return }
            values = SortValues(loaded, sortingBy: attribute)
        }
        let sorted = await FileSorter.sortedInBackground(visible, by: sortKey, ascending: ascending, values: values)
        guard generation == displayGeneration, key == self.folder?.key else { return }
        if resortingBySize, list.isInteracting || isRenaming {
            scheduleSizeResort()
            return
        }
        applyDisplay(sorted, resortingBySize: resortingBySize, sizeVersion: sizeVersion)
    }

    private func scheduleSortingNotice(for generation: Int) {
        Task { [weak self] in
            try? await Task.sleep(for: Self.sortingNoticeDelay)
            guard let self, self.lateSortGeneration == generation, generation == self.displayGeneration else { return }
            self.statusLabel.stringValue = String(localized: "Sorting…")
        }
    }

    private func applyDisplay(_ entries: [FileEntry], resortingBySize: Bool = false, sizeVersion: Int? = nil) {
        lateSortGeneration = nil
        displayCount += 1
        var selection = pendingSelection ?? Set(selectedNodes.map { Array($0.name.utf8) })
        pendingSelection = nil
        var revealed: Set<[UInt8]>?
        if let arrivals, shownListing >= arrivals.listing {
            self.arrivals = nil
            // Arrivals that are not shown (hidden files) leave the selection as it is.
            if entries.contains(where: { arrivals.names.contains(Array($0.name.utf8)) }) {
                selection = arrivals.names
                revealed = arrivals.names
            }
        }

        // Consume reusable nodes per raw UTF-8 name key so NFC/NFD siblings never collide and
        // two rows never share the same FileNode object instance in NSOutlineView.
        var pool = nodesByName
        var reused: [[UInt8]: [FileNode]] = [:]
        reused.reserveCapacity(entries.count)
        var byPath: [[UInt8]: FileNode] = [:]
        byPath.reserveCapacity(entries.count)
        var byFileID: [UInt64: FileNode] = [:]
        byFileID.reserveCapacity(entries.count)

        let nodes = entries.map { entry -> FileNode in
            let nameKey = Array(entry.name.utf8)
            let pathKey = Array(entry.path.utf8)
            let node: FileNode
            if var list = pool[nameKey], !list.isEmpty {
                node = list.removeFirst()
                pool[nameKey] = list
                node.update(entry)
            } else {
                node = FileNode(entry: entry, parent: rootNode)
            }
            reused[nameKey, default: []].append(node)
            byPath[pathKey] = node
            if let fileID = entry.fileID, byFileID[fileID] == nil {
                byFileID[fileID] = node
            }
            return node
        }

        nodesByName = reused
        nodesByPath = byPath
        nodesByFileID = byFileID
        displayedNodes = nodes
        rootNode?.children = nodes

        let scrollToTop = scrollToTopOnNextDisplay
        scrollToTopOnNextDisplay = false
        if isSortingBySize {
            if resortingBySize {
                lastSizeResortAt = .now
                sizeResortCount += 1
                list.keepsScrollAnchorOnNextDisplay = true
            } else {
                sizeSortDisplayedAt = .now
                lastSizeResortAt = nil
            }
            sizeResortWanted = sizeVersion.map { $0 != sizeStateVersion } ?? false
        }
        presenter?.display(nodes, selecting: selection, scrollToTop: scrollToTop)
        if let revealed { presenter?.select(names: revealed) }  // scrolls the first one into view
        updateMessage()
        updateStatus()
        updateSizeObservations()
        if sizeResortWanted { scheduleSizeResort() }
        onDisplayChange?()
    }

    // MARK: Values read after the listing

    private var shownLateAttributes: Set<LateAttribute> {
        guard settings.layout == .list else { return [] }
        return Set(settings.columns.filter(\.isVisible).compactMap(\.column.lateAttribute))
    }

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

    private func loadLateValues(forRows rows: Range<Int>) {
        let shown = shownLateAttributes
        guard let folder, !shown.isEmpty else { return }
        let nodes = displayedNodes[rows.clamped(to: displayedNodes.indices)]
        var entries: [FileEntry] = []
        var wanted: Set<LateAttribute> = []
        for entry in nodes.map(\.entry) {
            let pathKey = Array(entry.path.utf8)
            let lacking = shown.filter {
                attributes.cached(entry, $0) == nil && lateValuesInFlight[$0]?.contains(pathKey) != true
            }
            guard !lacking.isEmpty else { continue }
            entries.append(entry)
            wanted.formUnion(lacking)
        }
        guard !entries.isEmpty else { return }
        let pathKeys = entries.map { Array($0.path.utf8) }
        for attribute in wanted { lateValuesInFlight[attribute, default: []].formUnion(pathKeys) }
        pendingAttributeLoads += 1
        let store = attributes
        Task { [weak self] in
            await store.load(entries, wanted: wanted, context: folder.path, qos: .userInitiated)
            guard let self else { return }
            self.pendingAttributeLoads -= 1
            for attribute in wanted { self.lateValuesInFlight[attribute]?.subtract(pathKeys) }
            guard folder.key == self.folder?.key else { return }
            self.reloadLateCells(for: entries)
        }
    }

    private func reloadLateCells(for entries: [FileEntry]) {
        let rows = IndexSet(
            entries.compactMap { entry in nodesByPath[Array(entry.path.utf8)].flatMap { list.row(of: $0) } })
        list.reloadCells(rows: rows, columns: ListColumn.allCases.filter { $0.lateAttribute != nil })
    }

    // MARK: Folder sizes

    enum RowSizing: Equatable {
        case walk
        case capacity
    }

    static func sizing(of entry: FileEntry, layout: FolderLayout, calculateAllSizes: Bool, onLocalVolume: Bool)
        -> RowSizing?
    {
        guard layout == .list, entry.isDirectory, !entry.isSymbolicLink else { return nil }
        if entry.isVolume { return calculateAllSizes ? .capacity : nil }
        return calculateAllSizes || (entry.isPackage && onLocalVolume) ? .walk : nil
    }

    private func updateSizeObservations() {
        guard let sizes, let folder, !isSizingStopped else { return }
        let layout = settings.layout
        let calculates = settings.calculateAllSizes
        let local = folderIsOnLocalVolume
        let onScreen = layout == .list ? list.visibleRowRange : 0..<0
        let reach = max(onScreen.count, 1) * 2
        let nearby = max(0, onScreen.lowerBound - reach)..<(onScreen.upperBound + reach)
        var wanted: [[UInt8]: (entry: FileEntry, priority: SizePriority)] = [:]
        for (row, node) in displayedNodes.enumerated() {
            let entry = node.entry
            guard Self.sizing(of: entry, layout: layout, calculateAllSizes: calculates, onLocalVolume: local) != nil
            else { continue }
            let visible = onScreen.contains(row)
            if !local && !visible { continue }
            wanted[Array(entry.path.utf8)] = (entry, visible ? .visible : nearby.contains(row) ? .nearby : .folder)
        }
        guard !wanted.isEmpty || !sizeObservations.isEmpty else { return }
        let active = windowIsSeen
        var changed = false
        sizeCellsToReload = []
        sizes.performBatch {
            for (pathKey, observed) in sizeObservations where wanted[pathKey] == nil {
                if nodesByPath[pathKey] != nil {
                    observed.observation.cancelNow()
                    sizeCellsToReload?.insert(pathKey)
                } else {
                    observed.observation.cancel()
                }
                sizeObservations[pathKey] = nil
                if sizeStates.removeValue(forKey: pathKey) != nil {
                    sizeStateVersion += 1
                    changed = true
                }
            }
            for (pathKey, want) in wanted {
                let entry = want.entry
                if let observed = sizeObservations[pathKey], observed.fileID == entry.fileID,
                    observed.isVolumeRoot == entry.isVolume
                {
                    observed.observation.priority = want.priority
                    observed.observation.isActive = active
                    continue
                }
                let request = SizeRequest(entry: entry, context: folder, isNetwork: !local)
                let observation = sizes.observe(request, priority: want.priority, isActive: active) {
                    [weak self] state in
                    self?.sizeStateChanged(pathKey, state)
                }
                sizeObservations[pathKey]?.observation.cancel()
                sizeObservations[pathKey] = ObservedSize(
                    observation: observation, fileID: entry.fileID, isVolumeRoot: entry.isVolume)
                if sizeStates[pathKey] != observation.state {
                    sizeStates[pathKey] = observation.state
                    sizeStateVersion += 1
                    sizeCellsToReload?.insert(pathKey)
                    changed = true
                }
            }
        }
        let cells = sizeCellsToReload ?? []
        sizeCellsToReload = nil
        reloadSizeCells(cells)
        if changed { scheduleSizeResort() }
    }

    private func sizeStateChanged(_ pathKey: [UInt8], _ state: SizeState) {
        guard sizeStates[pathKey] != state else { return }
        sizeStates[pathKey] = state
        sizeStateVersion += 1
        if sizeCellsToReload != nil {
            sizeCellsToReload?.insert(pathKey)
        } else {
            reloadSizeCells([pathKey])
        }
        scheduleSizeResort()
    }

    private func reloadSizeCells(_ pathKeys: Set<[UInt8]>) {
        guard !pathKeys.isEmpty else { return }
        let rows = IndexSet(pathKeys.compactMap { nodesByPath[$0].flatMap { list.row(of: $0) } })
        list.reloadCells(rows: rows, columns: [.size])
    }

    private func sizeCellContent(_ node: FileNode) -> CellContent {
        guard let state = sizeStates[Array(node.entry.path.utf8)] else { return .dash }
        return SizeCellContent.content(for: state, locations: sizes?.locations ?? .current)
    }

    private func knownFolderSizes() -> [[UInt8]: Int64] {
        var known: [[UInt8]: Int64] = [:]
        for (pathKey, state) in sizeStates {
            if case .ready(let size, _) = state { known[pathKey] = size.logical }
        }
        return known
    }

    func stopSizing() {
        isSizingStopped = true
        endInlineRename(quietly: true)
        loadTask?.cancel()
        loadTask = nil
        sizeResortWanted = false
        sizeResortTask?.cancel()
        sizeResortTask = nil
        statusTask?.cancel()
        statusTask = nil
        temporaryStatusTask?.cancel()
        temporaryStatusTask = nil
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

    @objc private func windowOcclusionChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === view.window, let sizes else { return }
        let active = windowIsSeen
        sizes.performBatch {
            for observed in sizeObservations.values { observed.observation.isActive = active }
        }
    }

    // MARK: Sorting by size while sizes arrive

    private var isSortingBySize: Bool { settings.layout == .list && settings.sortKey == .size }

    private func scheduleSizeResort() {
        guard isSortingBySize, hasListing, !isSizingStopped else { return }
        sizeResortWanted = true
        guard sizeResortTask == nil else { return }
        sizeResortTask = Task { [weak self] in await self?.resortBySizeWhenDue() }
    }

    private func resortBySizeWhenDue() async {
        while sizeResortWanted, !Task.isCancelled {
            guard isSortingBySize, hasListing else {
                sizeResortWanted = false
                break
            }
            let now = ContinuousClock.now
            guard let due = nextSizeResort(now: now) else {
                sizeResortWanted = false
                break
            }
            if due > now {
                try? await Task.sleep(for: min(due - now, Self.sizeResortPoll))
                continue
            }
            // Wait before calling refreshDisplay when interacting OR renaming (prevents 0ms CPU spin loop).
            if list.isInteracting || isRenaming {
                try? await Task.sleep(for: sizeResortTiming.retry)
                continue
            }
            sizeResortWanted = false
            await refreshDisplay(resortingBySize: true)
        }
        sizeResortTask = nil
    }

    private func nextSizeResort(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        if let last = lastSizeResortAt { return last + sizeResortTiming.between }
        guard let shown = sizeSortDisplayedAt else { return nil }
        if everyRowOnScreenHasItsSize { return now }
        return shown + sizeResortTiming.firstWait
    }

    private var everyRowOnScreenHasItsSize: Bool {
        for row in list.visibleRowRange where row < displayedNodes.count {
            let pathKey = Array(displayedNodes[row].entry.path.utf8)
            guard sizeObservations[pathKey] != nil else { continue }
            switch sizeStates[pathKey] {
            case .ready?, .unavailable?: continue
            case .unknown?, .computing?, nil: return false
            }
        }
        return true
    }

    // MARK: Scripts and tests: sizes

    var sizedRowStates: [(name: String, state: SizeState)] {
        displayedNodes.filter { $0.entry.isDirectory && !$0.entry.isSymbolicLink }.map {
            ($0.name, sizeStates[Array($0.entry.path.utf8)] ?? .unknown)
        }
    }

    var hasPendingSizeResort: Bool { sizeResortWanted || sizeResortTask != nil }
    var sizeObservationCount: Int { sizeObservations.count }
    func sizeObservation(at path: String) -> SizeObservation? { sizeObservations[Array(path.utf8)]?.observation }

    @objc private func sliderMoved(_ slider: NSSlider) {
        let type = NSApp.currentEvent?.type
        let isFinal = type != .leftMouseDown && type != .leftMouseDragged
        userSetThumbnailSize(slider.doubleValue.rounded(), final: isFinal)
    }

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
        statusGeneration += 1
        let gen = statusGeneration
        statusTask?.cancel()
        statusTask = nil
        guard let folder else {
            if temporaryStatusTask == nil { statusLabel.stringValue = "" }
            return
        }
        let baseText = String(localized: "\(displayedNodes.count) items")
        if temporaryStatusTask == nil {
            statusLabel.stringValue = baseText
        }
        let url = folder.url
        statusTask = Task.detached(priority: .utility) { [weak self] in
            let free = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.statusGeneration == gen, self.temporaryStatusTask == nil else { return }
                if let free {
                    let formatted = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
                    self.statusLabel.stringValue = baseText + ", " + String(localized: "\(formatted) available")
                } else {
                    self.statusLabel.stringValue = baseText
                }
            }
        }
    }
}

/// The file area's own view, which takes the drags its list or grid does not.
final class FileAreaView: NSView {
    /// A drag of files is over the area: what releasing it here would do.
    var onDragOver: ((any NSDraggingInfo) -> NSDragOperation)?
    /// The drag left the area, or ended.
    var onDragLeft: (() -> Void)?
    /// The drag was released over the area. Returns whether the drop was taken.
    var onDrop: ((any NSDraggingInfo) -> Bool)?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        onDragOver?(sender) ?? []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        onDragOver?(sender) ?? []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragLeft?()
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onDragLeft?()
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDrop?(sender) ?? false
    }
}

/// The outline around the file area while a drag would drop into the folder shown.
final class DropFrameView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 6, yRadius: 6)
        outline.lineWidth = 2
        NSColor.controlAccentColor.setStroke()
        outline.stroke()
    }

    /// Clicks and drags go to what is under it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
