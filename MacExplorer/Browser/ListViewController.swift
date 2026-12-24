import AppKit

/// The list layout: Finder's nine columns, each shown or hidden, placed and sized per folder.
///
/// It is an outline view used flat, as Finder's list is, so folders can later expand in
/// place without replacing the control (see `FileNode.children`).
///
/// A folder's settings come in through `apply(_:previous:)`, and nothing done there is ever
/// reported back. The user's own changes are reported through the `onUser…` callbacks, each
/// from a signal AppKit gives for a user action only:
/// - visibility: `outlineView(_:userDidChangeVisibilityOf:)`, from the header menu;
/// - order: `outlineView(_:didDrag:)`, after a real header drag;
/// - widths: a resize of the column whose divider the header is dragging (`resizedColumn`), or
///   that AppKit asked to fit (a double-click on its divider), reported once, when the mouse is
///   released.
/// Window resizes, panes shown or hidden, widths set in code and AppKit's own autoresizing give
/// none of these, so they are never recorded.
final class ListViewController: NSViewController, FilePresenter, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelectionChange: (() -> Void)?
    var onOpen: (([FileNode]) -> Void)?
    var isCutPath: ((String) -> Bool)?
    var onContextMenu: (([FileNode]?) -> NSMenu?)?
    var onReturnKey: (() -> Bool)?
    var onSpaceKey: (() -> Bool)?
    var onEscapeKey: (() -> Bool)?
    var onValidateDrop: ((any NSDraggingInfo, FileNode?) -> NSDragOperation)?
    var onAcceptDrop: ((any NSDraggingInfo, FileNode?) -> Bool)?
    var canDragItems: (() -> Bool)?
    var onDragEnded: (([URL], NSDragOperation) -> Void)?
    /// The user clicked a column header.
    var onSortChange: ((SortKey, Bool) -> Void)?
    /// The user showed or hid columns in the header menu.
    var onUserSetColumnVisibility: (([(ListColumn, Bool)]) -> Void)?
    /// The user dragged (or double-clicked) dividers: the widths they gave, once the mouse is up.
    var onUserResizedColumns: (([ListColumn: Double]) -> Void)?
    /// The user dragged a header to a new place: every column id in the new order, hidden
    /// columns included.
    var onUserReorderedColumns: (([String]) -> Void)?
    /// The Size cell of a folder or a package. Without it, "--".
    var sizeContent: ((FileNode) -> CellContent)?
    /// The cells of values read after the listing (Date Last Opened, Version, Comments).
    /// Without it, empty: the value is not known yet.
    var lateContent: ((FileNode, LateAttribute) -> CellContent)?
    /// The rows on screen, so values read after the listing are read for them: reported at
    /// once when rows are displayed and when a column is shown, and 100 ms after scrolling or
    /// a resize settles.
    var onVisibleRowsChange: ((Range<Int>) -> Void)?

    let outlineView = FileOutlineView()
    /// The files of the drag that began in this list, kept until it ends.
    private var draggedURLs: [URL] = []
    private let scrollView = NSScrollView()
    private let headerView = ListHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: 28))
    private var nodes: [FileNode] = []
    /// Row of each node, so rows are found without asking the outline view one by one.
    private var rowByNode: [ObjectIdentifier: Int] = [:]
    private var isApplyingSort = false
    private var isReloading = false
    /// Set while settings are applied in code: nothing that changes then is the user's choice.
    private var isApplyingSettings = false
    private var sortKey: SortKey?

    /// What the list shows now: the last appearance applied.
    private(set) var appearance: ListAppearance?
    /// A change that arrived while the user was working in the header, applied when the mouse
    /// is released, so a divider never moves under the user's mouse.
    private var pendingAppearance: ListAppearance?
    /// The waiting change is another folder's: applied in full, not against what the list shows.
    private var pendingAppearanceIsFull = false
    /// True while the header's tracking loop runs (a divider drag, a header drag or a click).
    private(set) var isTrackingHeader = false
    /// Changes each time the list starts showing another folder (`showsAnotherFolder()`).
    private var folderGeneration = 0
    /// `folderGeneration` when the mouse went down in the header. What the mouse does there (a
    /// width, an order, a sort) is the user's choice for the folder shown then. Main-queue work
    /// runs during AppKit's tracking loop, so the window can show another folder before the
    /// mouse is released (the folder was deleted, replaced or moved to the Trash): what the
    /// mouse did is then recorded for no folder.
    private var headerFolderGeneration: Int?
    /// The sort the header shows, put back after a click made for a folder no longer shown.
    private var shownSort: NSSortDescriptor?
    /// Widths the user gave during the current tracking loop (or a menu's Auto Size), recorded
    /// together when it ends.
    private var pendingWidthChoices: [ListColumn: Double] = [:]
    /// Columns AppKit is fitting at the user's request (double-click on a divider, Auto Size
    /// All Columns): their next resize is the user's choice (Q3).
    private var pendingFitColumns: Set<ListColumn> = []
    private var isWidthFlushScheduled = false
    /// Name has no width of the folder's own: it takes the room the other columns leave.
    private(set) var nameFills = true
    /// Name could not be fitted yet (no window, or not laid out): done at the next layout.
    private var pendingNameFit = false
    /// The clip view's width Name was last fitted to.
    private var fittedClipWidth: CGFloat?
    private var isFittingName = false
    /// While Name has the folder's own (dragged) width: that width, and the list's width when it
    /// was applied (nil until the list is laid out in a window). Name then changes by as much as
    /// the list's width does (`followListWidth`).
    private var nameAnchor: (width: CGFloat, listWidth: CGFloat?)?

    private var cellFont = NSFont.systemFont(ofSize: 13)
    private let dates = DateColumnFormatter()
    private var dateTiers: [ListColumn: DateColumnFormatter.Tier] = [:]
    private var observers: [any NSObjectProtocol] = []
    /// Quick Look previews being made for this list's cells (scripts wait for them).
    private(set) var pendingPreviewLoads = 0
    /// How many times the visible date cells were formatted again (day change, clock, zone).
    private(set) var dateCellRefreshes = 0
    private var eventNumber = 0
    /// The pending report of the visible rows after a scroll or a resize (100 ms debounce).
    private var visibleRowsReport: Task<Void, Never>?

    /// The next `display` keeps the anchor row where it is on screen: a re-sort by size as sizes
    /// arrive (§4.9) must not move what the user is looking at. Reset by every display.
    var keepsScrollAnchorOnNextDisplay = false
    /// The mouse buttons held now (tests give their own).
    var pressedMouseButtons: () -> Int = { NSEvent.pressedMouseButtons }
    /// How long after a scroll, and after a selection change, the user still counts as working
    /// in the list (tests shorten them).
    var scrollQuietPeriod: Duration = .milliseconds(500)
    var selectionQuietPeriod: Duration = .seconds(1)
    /// The menus tracking now (context menus, the menu bar, pop-ups), any window's.
    private var trackingMenus: Set<ObjectIdentifier> = []
    private var lastUserScroll: ContinuousClock.Instant?
    private var lastUserSelection: ContinuousClock.Instant?
    /// Set while the list scrolls or reloads in code: those bounds changes are not the user's.
    private var isScrollingInCode = false

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        NotificationCenter.default.removeObserver(self)
    }

    override func loadView() {
        outlineView.style = .inset
        outlineView.usesAlternatingRowBackgroundColors = true
        outlineView.allowsMultipleSelection = true
        outlineView.allowsEmptySelection = true
        outlineView.allowsColumnReordering = true
        outlineView.allowsColumnResizing = true
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outlineView.rowSizeStyle = .custom
        outlineView.rowHeight = ListAppearance.rowHeight(textSize: 13, iconSize: 16)
        outlineView.autoresizesOutlineColumn = false
        outlineView.indentationPerLevel = 16
        // Never `autosaveName` or `autosaveTableColumns`: they keep one state for every folder,
        // widths changed by window resizes included.
        headerView.onTrackingBegan = { [weak self] in self?.headerTrackingBegan() }
        headerView.onTrackingEnded = { [weak self] in self?.headerTrackingEnded() }
        outlineView.headerView = headerView

        // Every column exists in every list; a folder's settings show, hide, place and size them.
        for column in ListColumn.builtInOrder {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.minWidth = column.widthRange.lowerBound
            tableColumn.maxWidth = column.widthRange.upperBound
            tableColumn.width = column.defaultWidth ?? 240
            tableColumn.isHidden = !column.isVisibleByDefault
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(
                key: column.rawValue, ascending: column.initialAscending)
            if column == .size { tableColumn.headerCell.alignment = .right }
            outlineView.addTableColumn(tableColumn)
        }
        outlineView.outlineTableColumn = outlineView.tableColumns.first
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.doubleAction = #selector(doubleClicked(_:))
        outlineView.onMenuForRow = { [weak self] row in
            guard let self else { return nil }
            if row >= 0, row < self.nodes.count {
                return self.onContextMenu?(self.selectedNodes)
            }
            return self.onContextMenu?(nil)
        }
        outlineView.onReturnKey = { [weak self] in self?.onReturnKey?() ?? false }
        outlineView.onSpaceKey = { [weak self] in self?.onSpaceKey?() ?? false }
        outlineView.onEscapeKey = { [weak self] in self?.onEscapeKey?() ?? false }
        outlineView.registerForDraggedTypes([.fileURL])
        outlineView.setDraggingSourceOperationMask(FileDrop.offeredInApp, forLocal: true)
        outlineView.setDraggingSourceOperationMask(FileDrop.offeredToOtherApps, forLocal: false)

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        view = scrollView
        updateDateTiers()
        observeDateChanges()
        observeScrolling()
        observeInteraction()
        observeWidths()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if pendingNameFit { fitNameApplying(layOutFirst: false) }
        if !nameFills, !isTrackingHeader, !isFittingName { followListWidthApplying() }
        // A taller list shows more rows.
        scheduleVisibleRowsReport()
    }

    var firstResponderView: NSView { outlineView }

    var hasSelection: Bool { !outlineView.selectedRowIndexes.isEmpty }

    var selectedNodes: [FileNode] {
        outlineView.selectedRowIndexes.compactMap { $0 < nodes.count ? nodes[$0] : nil }
    }

    func display(_ nodes: [FileNode], selecting names: Set<[UInt8]>, scrollToTop: Bool) {
        loadViewIfNeeded()
        let anchor = keepsScrollAnchorOnNextDisplay && !scrollToTop ? scrollAnchor() : nil
        keepsScrollAnchorOnNextDisplay = false
        self.nodes = nodes
        rowByNode.removeAll(keepingCapacity: true)
        for (row, node) in nodes.enumerated() { rowByNode[ObjectIdentifier(node)] = row }

        isScrollingInCode = true
        isReloading = true
        outlineView.reloadData()
        let rows = IndexSet(nodes.indices.filter { names.contains(Array(nodes[$0].name.utf8)) })
        outlineView.selectRowIndexes(rows, byExtendingSelection: false)
        isReloading = false

        if scrollToTop, !nodes.isEmpty { outlineView.scrollRowToVisible(0) }
        if scrollToTop, let first = rows.first { outlineView.scrollRowToVisible(first) }
        if let anchor { restore(anchor) }
        isScrollingInCode = false
        reportVisibleRows()
        onSelectionChange?()
    }

    func select(names: Set<[UInt8]>) {
        loadViewIfNeeded()
        isScrollingInCode = true
        isReloading = true
        let rows = IndexSet(nodes.indices.filter { names.contains(Array(nodes[$0].name.utf8)) })
        outlineView.selectRowIndexes(rows, byExtendingSelection: false)
        isReloading = false
        if let first = rows.first { outlineView.scrollRowToVisible(first) }
        isScrollingInCode = false
        onSelectionChange?()
    }

    func refreshCutAppearance() {
        let count = min(outlineView.numberOfRows, nodes.count)
        let columnCount = outlineView.numberOfColumns
        for row in 0..<count {
            guard outlineView.rowView(atRow: row, makeIfNecessary: false) != nil else { continue }
            let node = nodes[row]
            let dimmed = node.entry.isHidden || isCutPath?(node.entry.path) == true
            let alpha: CGFloat = dimmed ? 0.5 : 1
            for col in 0..<columnCount {
                if let cell = outlineView.view(atColumn: col, row: row, makeIfNecessary: false) {
                    cell.alphaValue = alpha
                }
            }
        }
    }

    func beginInlineRename(
        for node: FileNode,
        folderPath: String,
        operations: FileOperations,
        onEnd: @escaping @MainActor (_ renamedTo: String?) -> Void
    ) -> InlineRenameSession? {
        guard let row = row(of: node) else { return nil }
        let nameCol = outlineView.column(withIdentifier: ListColumn.name.identifier)
        guard nameCol >= 0 else { return nil }
        outlineView.scrollRowToVisible(row)
        outlineView.layoutSubtreeIfNeeded()
        guard let cell = outlineView.view(atColumn: nameCol, row: row, makeIfNecessary: true) as? NSTableCellView,
            let label = cell.textField
        else { return nil }
        let labelFrame = outlineView.convert(label.bounds, from: label)
        let editorHeight = max(labelFrame.height + 4, 20)
        let editorFrame = NSRect(
            x: max(labelFrame.minX - 3, 0),
            y: labelFrame.midY - editorHeight / 2,
            width: max(labelFrame.width + 6, 80),
            height: editorHeight)
        return InlineRenameSession(
            entry: node.entry,
            folderPath: folderPath,
            hostView: outlineView,
            anchorView: label,
            frame: editorFrame,
            font: cellFont,
            alignment: .natural,
            operations: operations,
            onEnd: onEnd)
    }

    /// The row that stays in place on screen through a re-sort, at its offset from the top of
    /// the clip view (§4.9): the first selected row if it is on screen, else the top row on
    /// screen. A list scrolled to the very top with no selected row on screen stays at the top
    /// instead (`row` nil): sorted by size, the largest items are at the top, and following the
    /// previous top row would scroll them off as they arrive.
    private struct ScrollAnchor {
        let row: FileNode?
        let offset: CGFloat
    }

    private func scrollAnchor() -> ScrollAnchor? {
        let visible = visibleRowRange
        guard !visible.isEmpty else { return nil }
        let bounds = scrollView.contentView.bounds
        if let selected = outlineView.selectedRowIndexes.first, visible.contains(selected) {
            return ScrollAnchor(row: nodes[selected], offset: outlineView.rect(ofRow: selected).minY - bounds.minY)
        }
        if bounds.minY <= topScrollOrigin + 0.5 { return ScrollAnchor(row: nil, offset: 0) }
        let top = visible.lowerBound
        return ScrollAnchor(row: nodes[top], offset: outlineView.rect(ofRow: top).minY - bounds.minY)
    }

    private func restore(_ anchor: ScrollAnchor) {
        let clip = scrollView.contentView
        var origin = clip.bounds.origin
        if let node = anchor.row {
            // The anchor row may have left the listing: the scroll position then stays.
            guard let row = rowByNode[ObjectIdentifier(node)] else { return }
            origin.y = outlineView.rect(ofRow: row).minY - anchor.offset
        } else {
            origin.y = topScrollOrigin
        }
        let constrained = clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin
        guard constrained != clip.bounds.origin else { return }
        clip.scroll(to: constrained)
        scrollView.reflectScrolledClipView(clip)
    }

    /// The clip view's origin when scrolled to the top: below zero under the header (its
    /// content inset). Asked of the clip view from a point above the top, by a finite amount:
    /// `-greatestFiniteMagnitude` overflows and comes back as 0, under the header.
    private var topScrollOrigin: CGFloat {
        let clip = scrollView.contentView
        let above = -(clip.contentInsets.top + clip.bounds.height + 1)
        let top = NSRect(origin: NSPoint(x: clip.bounds.minX, y: above), size: clip.bounds.size)
        return clip.constrainBoundsRect(top).minY
    }

    /// The user is working in the list, so rows must not move now (§4.9): a mouse button is
    /// held, a menu is open, the header is being dragged, or the list scrolled or its selection
    /// moved (keyboard navigation, type-select) a moment ago.
    var isInteracting: Bool {
        if pressedMouseButtons() != 0 || !trackingMenus.isEmpty || isTrackingHeader { return true }
        let now = ContinuousClock.now
        if let scroll = lastUserScroll, now - scroll < scrollQuietPeriod { return true }
        if let selection = lastUserSelection, now - selection < selectionQuietPeriod { return true }
        return false
    }

    /// Selector-based, so each is handled while it is posted (a re-sort deciding just after a
    /// scroll sees it).
    private func observeInteraction() {
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(menuBeganTracking(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(
            self, selector: #selector(menuEndedTracking(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        center.addObserver(
            self, selector: #selector(clipBoundsChanged(_:)), name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
    }

    @objc private func menuBeganTracking(_ notification: Notification) {
        if let menu = notification.object as? NSMenu { trackingMenus.insert(ObjectIdentifier(menu)) }
    }

    @objc private func menuEndedTracking(_ notification: Notification) {
        if let menu = notification.object as? NSMenu { trackingMenus.remove(ObjectIdentifier(menu)) }
    }

    /// The one observer of the clip view's bounds: a scroll by the user marks interaction, and
    /// any scroll (the code's too) reports the visible rows once it settles.
    @objc private func clipBoundsChanged(_ notification: Notification) {
        if !isScrollingInCode { lastUserScroll = .now }
        scheduleVisibleRowsReport()
    }

    func row(of node: FileNode) -> Int? { rowByNode[ObjectIdentifier(node)] }

    /// Shows the sort arrow without reporting it as a user choice.
    func showSort(_ key: SortKey, ascending: Bool) {
        loadViewIfNeeded()
        sortKey = key
        let descriptor = NSSortDescriptor(key: key.rawValue, ascending: ascending)
        shownSort = descriptor
        isApplyingSort = true
        outlineView.sortDescriptors = [descriptor]
        isApplyingSort = false
        updateSortHighlight()
    }

    /// The column showing the sort arrow: the sort column while it is shown. A hidden sort
    /// column shows none, and the rows stay sorted by it.
    var sortArrowColumn: ListColumn? {
        outlineView.highlightedTableColumn.flatMap { ListColumn(rawValue: $0.identifier.rawValue) }
    }

    private func updateSortHighlight() {
        let column = sortKey.flatMap(tableColumn)
        outlineView.highlightedTableColumn = column?.isHidden == false ? column : nil
    }

    /// Scripts: exactly what a click on a column header does.
    func simulateHeaderClick(_ key: SortKey, ascending: Bool) {
        outlineView.sortDescriptors = [NSSortDescriptor(key: key.rawValue, ascending: ascending)]
    }

    // MARK: Applying a folder's settings

    /// Shows `new`. `previous` nil applies everything (another folder is shown); otherwise
    /// only what differs from what the list shows now is touched, so a window receiving its own
    /// change back (or another window's) does not disturb anything else.
    ///
    /// Nothing done here is recorded: widths set in code report no dragged column, moves made
    /// in code are not header drags, and the visibility callbacks are ignored meanwhile.
    func apply(_ new: ListAppearance, previous: ListAppearance?) {
        loadViewIfNeeded()
        if isTrackingHeader {
            pendingAppearance = new
            if previous == nil { pendingAppearanceIsFull = true }
            return
        }
        // What the list shows is the base: a change that waited for the header (or was made
        // by a caller that skipped one) is then still applied in full. Another folder's
        // settings that waited are applied in full too.
        let base = previous == nil || pendingAppearanceIsFull ? nil : appearance
        pendingAppearance = nil
        pendingAppearanceIsFull = false
        appearance = new
        isApplyingSettings = true
        defer { isApplyingSettings = false }

        // 1. Order (hidden columns keep their places).
        for (index, setting) in new.columns.enumerated() {
            let from = outlineView.column(withIdentifier: setting.column.identifier)
            if from >= 0, from != index { outlineView.moveColumn(from, toColumn: index) }
        }
        // 2. Visibility and widths of the other columns, where the setting changed and the
        // live value differs. A hidden column keeps its width.
        let shownBefore = Set((base?.columns ?? []).filter(\.isVisible).map(\.column))
        let showsAColumn = base == nil || new.columns.contains { $0.isVisible && !shownBefore.contains($0.column) }
        for setting in new.columns where setting.column != .name {
            if let base, base.column(setting.column) == setting { continue }
            guard let tableColumn = tableColumn(setting.column) else { continue }
            if tableColumn.isHidden == setting.isVisible { tableColumn.isHidden = !setting.isVisible }
            if let width = setting.width.map({ CGFloat($0) }), tableColumn.width != width { tableColumn.width = width }
        }
        // 3. Name: the folder's own width as is, or the room the other columns leave. A width
        // set in code is not absorbed by Name, so it is fitted again whenever the visible
        // columns changed: every window on the folder then shows the same layout.
        let layoutChanged = base.map { Self.visibleColumns($0) != Self.visibleColumns(new) } ?? true
        if let name = tableColumn(.name) {
            let wasFilling = nameFills
            if let width = new.column(.name)?.width.map({ CGFloat($0) }) {
                nameFills = false
                // A Name width new to the list is applied as is. Otherwise Name goes on following
                // the window from where it was applied: a change of the other columns (a divider
                // dragged here or in another window, a column shown) does not take a followed
                // Name back to the folder's width [review round 3: `colwidth kind +10` took Name
                // from 646 back to 146].
                if nameAnchor == nil || base?.column(.name)?.width != new.column(.name)?.width {
                    anchorName(name, at: width)
                } else if layoutChanged {
                    followListWidthApplying()
                }
            } else {
                nameFills = true
                nameAnchor = nil
                if layoutChanged { fitName(layOutFirst: true) }
            }
            if nameFills != wasFilling { updateColumnAutoresizing() }
        }
        // 4. Rows.
        dates.useRelativeDates = new.useRelativeDates
        if base == nil || base?.textSize != new.textSize || base?.iconSize != new.iconSize {
            cellFont = .systemFont(ofSize: CGFloat(new.textSize))
            outlineView.rowHeight = new.rowHeight
            updateDateTiers()
            reloadAllRows()
        } else {
            if base?.useRelativeDates != new.useRelativeDates {
                reloadCells(rows: rowsWithCells, columns: ListColumn.allCases.filter(\.isDate))
            }
            if base?.showIconPreview != new.showIconPreview { reloadCells(rows: rowsWithCells, columns: [.name]) }
        }
        updateSortHighlight()
        // A column shown now may need values read for the rows on screen.
        if showsAColumn { reportVisibleRows() }
    }

    private static func visibleColumns(_ appearance: ListAppearance) -> [ListColumnSettings] {
        appearance.columns.filter(\.isVisible)
    }

    private func tableColumn(_ column: ListColumn) -> NSTableColumn? {
        let index = outlineView.column(withIdentifier: column.identifier)
        return index >= 0 ? outlineView.tableColumns[index] : nil
    }

    /// Name takes exactly the room the visible columns leave in the clip view (never less than
    /// its minimum). `sizeToFit()` is not used: it spreads the room over every column.
    private func fitName(layOutFirst: Bool) {
        guard nameFills, let name = tableColumn(.name) else { return }
        isFittingName = true
        defer { isFittingName = false }
        if layOutFirst, view.window != nil { view.superview?.layoutSubtreeIfNeeded() }
        guard view.window != nil, scrollView.contentView.bounds.width > 0 else {
            pendingNameFit = true
            return
        }
        pendingNameFit = false
        // A new width can show or hide a scroller, which changes the clip's width again.
        for _ in 0..<3 {
            let clipWidth = scrollView.contentView.bounds.width
            guard let filling = nameWidth(filling: clipWidth, name) else { return }
            let width = min(max(name.minWidth, filling), name.maxWidth)
            fittedClipWidth = clipWidth
            if abs(width - name.width) >= 0.5 { name.width = width }
            if abs(scrollView.contentView.bounds.width - clipWidth) < 0.5 { return }
        }
    }

    /// The Name width with which the visible columns take exactly `clipWidth` (with the table's
    /// insets), whatever Name's limits.
    private func nameWidth(filling clipWidth: CGFloat, _ name: NSTableColumn) -> CGFloat? {
        outlineView.tile()
        guard let last = outlineView.tableColumns.indices.last(where: { !outlineView.tableColumns[$0].isHidden })
        else { return nil }
        return name.width + clipWidth - outlineView.rect(ofColumn: last).maxX - outlineView.rect(ofColumn: 0).minX
    }

    /// The folder's own Name width, as is: the window is laid out first, so the width is the
    /// one the folder opens with in this window, and later changes of the list's width change it
    /// from there (`followListWidth`).
    private func anchorName(_ name: NSTableColumn, at width: CGFloat) {
        isFittingName = true
        defer { isFittingName = false }
        view.window?.layoutIfNeeded()
        if name.width != width { name.width = width }
        nameAnchor = (width, anchorListWidth)
    }

    /// The list's width to anchor Name's width at: nil until the list is laid out in a window.
    private var anchorListWidth: CGFloat? {
        let listWidth = scrollView.frame.width
        return view.window != nil && listWidth > 0 ? listWidth : nil
    }

    /// A Name width of the folder's own follows the window in code: Name changes by as much as
    /// the list's width changed since the width was applied, within its limits, so a window back
    /// at a size shows Name as it was at that size. A narrower list keeps what the table
    /// overflowed it by. A wider one first takes that overflow up, Name keeping its width until
    /// the columns fit the clip view, then grows by the rest [review round 3: a folder opened
    /// 23 pt too wide stayed 23 pt too wide at every larger size]. A gap the columns left keeps
    /// following the window, as it did.
    ///
    /// AppKit's first-column autoresizing does neither: while the table is wider than the clip
    /// view it changes nothing, so the table stayed wider at every smaller size, its last columns
    /// cut off [measured: `check/namedrag.out`, Name 146 at clip 599 and 499]; otherwise it makes
    /// Name fill at the first resize, and the folder's width is gone [measured in a test window:
    /// 500 became 324 at 100 pt narrower, and 424 back at the first size]. The list's own width,
    /// not the clip view's: a scroller shown or hidden is not a resize, so the folder shows its
    /// width as is whether or not its rows need one. Nothing is recorded.
    private func followListWidth() {
        guard !nameFills, let anchor = nameAnchor, let name = tableColumn(.name), view.window != nil else { return }
        let listWidth = scrollView.frame.width
        guard listWidth > 0 else { return }
        guard let anchoredWidth = anchor.listWidth else {
            // First laid out in a window now: the width as is, from here.
            nameAnchor = (anchor.width, listWidth)
            return
        }
        let growth = listWidth - anchoredWidth
        // A new width can show or hide a scroller, which changes the clip's width again.
        for _ in 0..<3 {
            let clipWidth = scrollView.contentView.bounds.width
            var width = anchor.width + growth
            if growth > 0, let filling = nameWidth(filling: clipWidth, name) {
                width = max(anchor.width, min(width, filling))
            }
            width = min(max(name.minWidth, width), name.maxWidth)
            if abs(width - name.width) >= 0.5 { name.width = width }
            if growth <= 0 || abs(scrollView.contentView.bounds.width - clipWidth) < 0.5 { return }
        }
    }

    private func followListWidthApplying() {
        let wasApplying = isApplyingSettings
        isApplyingSettings = true
        isFittingName = true
        followListWidth()
        isFittingName = false
        isApplyingSettings = wasApplying
    }

    /// AppKit's first-column autoresizing keeps a filling Name filling where it tracks the clip
    /// view (`fitName` covers where it does not). It is off while the header is tracked, so a
    /// divider drag changes only the dragged column, and while Name has the folder's own width,
    /// which follows the window in code (`followListWidth`) and must not be made to fill.
    private func updateColumnAutoresizing() {
        let style: NSTableView.ColumnAutoresizingStyle =
            nameFills && !isTrackingHeader ? .firstColumnOnlyAutoresizingStyle : .noColumnAutoresizing
        if outlineView.columnAutoresizingStyle != style { outlineView.columnAutoresizingStyle = style }
    }

    /// Name is fitted in code, and AppKit's first-column autoresizing does not keep it filling
    /// afterwards: in the first window of a launch, once the scroller style is known, it stops
    /// shrinking Name when the clip narrows, and the table overflows the clip [measured in the
    /// app: 17 pt when the legacy vertical scroller appears]. So Name is fitted again whenever
    /// the clip view's width changes: the window or a pane resized, a scroller shown or hidden,
    /// full screen. A Name width of the folder's own follows the list's width instead
    /// (`followListWidth`), so the list's own frame is observed too. Nothing is recorded.
    private func observeWidths() {
        let clip = scrollView.contentView
        clip.postsFrameChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true
        for observed in [clip, scrollView] as [NSView] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(widthsChanged(_:)), name: NSView.frameDidChangeNotification,
                object: observed)
        }
    }

    @objc private func widthsChanged(_ notification: Notification) {
        // During a header drag only the dragged column changes; Name is fitted when it ends.
        guard !isTrackingHeader, !isFittingName, view.window != nil else { return }
        guard nameFills else {
            followListWidthApplying()
            return
        }
        let width = scrollView.contentView.bounds.width
        guard width > 0, fittedClipWidth.map({ abs($0 - width) >= 0.5 }) ?? true else { return }
        fitNameApplying(layOutFirst: false)
    }

    private func fitNameApplying(layOutFirst: Bool) {
        let wasApplying = isApplyingSettings
        isApplyingSettings = true
        fitName(layOutFirst: layOutFirst)
        isApplyingSettings = wasApplying
    }

    private func reloadAllRows() {
        isReloading = true
        isScrollingInCode = true
        let selection = outlineView.selectedRowIndexes
        outlineView.reloadData()
        if outlineView.selectedRowIndexes != selection {
            outlineView.selectRowIndexes(selection, byExtendingSelection: false)
        }
        isScrollingInCode = false
        isReloading = false
        // Cells formatted again show values that may have gone stale: read them again.
        scheduleVisibleRowsReport()
    }

    private var visibleRows: IndexSet {
        IndexSet(integersIn: visibleRowRange)
    }

    /// Every row, for a change of how cells look: AppKit keeps cells for rows next to the
    /// visible ones too (responsive scrolling) and does not ask for them again when they scroll
    /// in. Reloading touches only the rows that have cells; the others are formatted when AppKit
    /// asks for theirs.
    private var rowsWithCells: IndexSet {
        IndexSet(integersIn: 0..<outlineView.numberOfRows)
    }

    /// The rows the clip view shows (empty before the list is laid out).
    var visibleRowRange: Range<Int> {
        let range = outlineView.rows(in: outlineView.visibleRect)
        guard range.location != NSNotFound, range.length > 0 else { return 0..<0 }
        let end = min(range.location + range.length, nodes.count)
        return range.location < end ? range.location..<end : 0..<0
    }

    // MARK: Visible rows

    /// Scrolling moves the clip view's bounds (`clipBoundsChanged`, registered with the
    /// interaction observers); the report waits until it settles.
    private func observeScrolling() {
        scrollView.contentView.postsBoundsChangedNotifications = true
    }

    /// Reports the visible rows 100 ms after the last scroll or resize.
    private func scheduleVisibleRowsReport() {
        guard onVisibleRowsChange != nil else { return }
        visibleRowsReport?.cancel()
        visibleRowsReport = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.visibleRowsReport = nil
            self.reportVisibleRows()
        }
    }

    /// A report of the visible rows is waiting for scrolling or a resize to settle (scripts wait
    /// for it before describing rows).
    var hasPendingVisibleRowsReport: Bool { visibleRowsReport != nil }

    private func reportVisibleRows() {
        visibleRowsReport?.cancel()
        visibleRowsReport = nil
        guard let onVisibleRowsChange else { return }
        let range = visibleRowRange
        if !range.isEmpty { onVisibleRowsChange(range) }
    }

    /// Formats these cells again (a value arrived, or the day changed). Only rows that have
    /// cells are touched; hidden columns and the other rows are formatted when they are shown.
    func reloadCells(rows: IndexSet, columns: [ListColumn]) {
        let indexes = IndexSet(
            columns.compactMap { column -> Int? in
                let index = outlineView.column(withIdentifier: column.identifier)
                return index >= 0 && !outlineView.tableColumns[index].isHidden ? index : nil
            })
        let rows = rows.intersection(IndexSet(integersIn: 0..<outlineView.numberOfRows))
        guard !rows.isEmpty, !indexes.isEmpty else { return }
        outlineView.reloadData(forRowIndexes: rows, columnIndexes: indexes)
    }

    // MARK: The header: what the user does with the mouse

    #if DEBUG
        /// Tests: runs as the header's tracking loop starts, standing in for main-queue work (a
        /// folder watcher's event) that runs while the mouse is down.
        var onHeaderTrackingBegan: (() -> Void)?
    #endif

    /// The window shows another folder: what the user is doing in the header (a width, an order,
    /// a sort) is for the folder it showed, and is not recorded for this one.
    func showsAnotherFolder() {
        folderGeneration += 1
        pendingWidthChoices = [:]
        pendingFitColumns = []
    }

    /// The mouse went down in the header for a folder the list no longer shows.
    private var isHeaderActionForAnotherFolder: Bool {
        headerFolderGeneration.map { $0 != folderGeneration } ?? false
    }

    private func headerTrackingBegan() {
        isTrackingHeader = true
        headerFolderGeneration = folderGeneration
        // Only the dragged column changes width: no neighbour shrinks to make room for it.
        updateColumnAutoresizing()
        #if DEBUG
            onHeaderTrackingBegan?()
        #endif
    }

    private func headerTrackingEnded() {
        isTrackingHeader = false
        updateColumnAutoresizing()
        if isHeaderActionForAnotherFolder {
            pendingWidthChoices = [:]
            // A click's arrow: the folder shown has its own sort. A dragged header and widths go
            // back with the folder's settings, applied below.
            if let shownSort, let key = shownSort.key.flatMap(SortKey.init(rawValue:)) {
                showSort(key, ascending: shownSort.ascending)
            }
        }
        headerFolderGeneration = nil
        finishWidthChanges()
    }

    /// Records the widths the user gave (one store write; its echo is applied at once), applies
    /// a change that waited for the mouse, then puts every other visible column back to its
    /// width for this folder and refits Name. The window then shows exactly what the folder
    /// reopens with, here and in every other window.
    private func finishWidthChanges() {
        isWidthFlushScheduled = false
        guard !isTrackingHeader else { return }
        if !pendingWidthChoices.isEmpty {
            let choices = pendingWidthChoices
            pendingWidthChoices = [:]
            // The user's Name width is the folder's at the list's width now, also when it is the
            // width the folder already had: nothing then comes back to anchor it again, and the
            // next resize would take Name back to where the folder's width was applied.
            if let width = choices[.name], !nameFills { nameAnchor = (CGFloat(width), anchorListWidth) }
            onUserResizedColumns?(choices)
        }
        if let pending = pendingAppearance { apply(pending, previous: pendingAppearanceIsFull ? nil : appearance) }
        reconcileWidths()
    }

    private func reconcileWidths() {
        guard let appearance else { return }
        let wasApplying = isApplyingSettings
        isApplyingSettings = true
        defer { isApplyingSettings = wasApplying }
        for setting in appearance.columns where setting.column != .name && setting.isVisible {
            guard let width = setting.width.map({ CGFloat($0) }), let tableColumn = tableColumn(setting.column) else {
                continue
            }
            if tableColumn.width != width { tableColumn.width = width }
        }
        if nameFills {
            fitName(layOutFirst: false)
        } else {
            followListWidthApplying()
        }
    }

    /// Auto Size All Columns from the header menu has no tracking loop: its widths are recorded
    /// on the next turn of the main loop, together.
    private func scheduleWidthFlush() {
        guard !isWidthFlushScheduled else { return }
        isWidthFlushScheduled = true
        Task { [weak self] in self?.finishWidthChanges() }
    }

    // MARK: Data source (flat for now: only the window's folder has children)

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        item == nil ? nodes.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        nodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }

    // MARK: Drag and drop

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        // A row whose item is no longer at its path (just renamed or removed, and the folder
        // not read again yet) is left out: the drag would carry a file that is not there.
        guard canDragItems?() ?? true, let node = item as? FileNode, FileDrop.itemExists(node.url) else { return nil }
        return node.url as NSURL
    }

    func outlineView(
        _ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
        forItems draggedItems: [Any]
    ) {
        draggedURLs = draggedItems.compactMap { ($0 as? FileNode)?.url }
    }

    func outlineView(
        _ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        let urls = draggedURLs
        draggedURLs = []
        onDragEnded?(urls, operation)
    }

    /// The folder a drag points at: the one whose row is under the pointer, or nil for the
    /// folder shown, when the pointer is over a file or below the last row.
    func dropFolder(under info: any NSDraggingInfo) -> FileNode? {
        let row = outlineView.row(at: outlineView.convert(info.draggingLocation, from: nil))
        guard row >= 0, row < nodes.count, nodes[row].entry.isFolder else { return nil }
        return nodes[row]
    }

    func outlineView(
        _ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        // AppKit proposes a place between two rows as often as a row. A drop here is always on
        // a folder's row or on the whole list.
        let folder = dropFolder(under: info)
        outlineView.setDropItem(folder, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return onValidateDrop?(info, folder) ?? []
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int)
        -> Bool
    {
        onAcceptDrop?(info, item as? FileNode) ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        // A click made for a folder no longer shown sorts nothing; its arrow goes back when the
        // mouse is released.
        guard !isApplyingSort, !isHeaderActionForAnotherFolder, let primary = outlineView.sortDescriptors.first,
            let key = primary.key.flatMap(SortKey.init(rawValue:))
        else { return }
        showSort(key, ascending: primary.ascending)
        onSortChange?(key, primary.ascending)
    }

    // MARK: Delegate: columns

    /// AppKit's header menu (macOS 14+) lists every column; Name is always shown.
    func outlineView(_ outlineView: NSOutlineView, userCanChangeVisibilityOf column: NSTableColumn) -> Bool {
        column.identifier != ListColumn.name.identifier
    }

    /// Called only for the user's own toggles in the header menu, never for `isHidden` set in code.
    func outlineView(_ outlineView: NSOutlineView, userDidChangeVisibilityOf columns: [NSTableColumn]) {
        guard !isApplyingSettings else { return }
        let changes = columns.compactMap { column in
            ListColumn(rawValue: column.identifier.rawValue).map { ($0, !column.isHidden) }
        }
        if !changes.isEmpty { onUserSetColumnVisibility?(changes) }
    }

    /// Name stays first: it cannot be dragged (AppKit asks with -1 first), and nothing can be
    /// dropped in front of it.
    func outlineView(_ outlineView: NSOutlineView, shouldReorderColumn columnIndex: Int, toColumn newColumnIndex: Int)
        -> Bool
    {
        columnIndex != 0 && newColumnIndex != 0
    }

    /// Sent only after the user dragged a header (never for `moveColumn` in code).
    func outlineView(_ outlineView: NSOutlineView, didDrag tableColumn: NSTableColumn) {
        guard !isApplyingSettings, !isHeaderActionForAnotherFolder else { return }
        onUserReorderedColumns?(outlineView.tableColumns.map(\.identifier.rawValue))
    }

    func outlineViewColumnDidResize(_ notification: Notification) {
        guard let tableColumn = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
            let column = ListColumn(rawValue: tableColumn.identifier.rawValue)
        else { return }
        // The date format follows the width, whoever changed it.
        if column.isDate { updateDateTier(for: column) }
        guard !isApplyingSettings, !isHeaderActionForAnotherFolder else { return }
        // AppKit names the column whose divider the user drags; every other change (window,
        // panes, code, a neighbour, Name absorbing the rest) reports -1 or another column.
        let index = outlineView.column(withIdentifier: tableColumn.identifier)
        let dragged = isTrackingHeader && index >= 0 && index == outlineView.headerView?.resizedColumn
        guard dragged || pendingFitColumns.contains(column) else { return }
        pendingWidthChoices[column] = Double(tableColumn.width.rounded())
        if !isTrackingHeader { scheduleWidthFlush() }
    }

    /// A double-click on a divider (or Auto Size All Columns) asks for the column's best width:
    /// a deliberate width choice for that column (Q3).
    func outlineView(_ outlineView: NSOutlineView, sizeToFitWidthOfColumn columnIndex: Int) -> CGFloat {
        let tableColumn = outlineView.tableColumns[columnIndex]
        guard let column = ListColumn(rawValue: tableColumn.identifier.rawValue) else { return tableColumn.width }
        pendingFitColumns.insert(column)
        Task { [weak self] in self?.pendingFitColumns.remove(column) }
        return fittingWidth(of: column, tableColumn: tableColumn)
    }

    /// The widest of the header title and the visible rows' text, with the cell's padding (and
    /// Name's icon and indentation), within the column's limits.
    private func fittingWidth(of column: ListColumn, tableColumn: NSTableColumn) -> CGFloat {
        var width = tableColumn.headerCell.cellSize.width
        let attributes: [NSAttributedString.Key: Any] = [.font: cellFont]
        let iconSize = CGFloat(appearance?.iconSize ?? 16)
        let nameInset: CGFloat =
            nodes.isEmpty
            ? outlineView.indentationPerLevel
            : outlineView.frameOfCell(atColumn: 0, row: 0).minX - outlineView.rect(ofColumn: 0).minX
        for row in visibleRows where row < nodes.count {
            let text = content(for: column, of: nodes[row]).text as NSString
            var needed = ceil(text.size(withAttributes: attributes).width) + Self.textCellPadding
            if column == .name { needed += iconSize + NameCell.iconGap + max(0, nameInset) }
            width = max(width, needed)
        }
        return min(max(width, tableColumn.minWidth), tableColumn.maxWidth)
    }

    /// The label's margins in its cell, its own insets and the space between columns.
    private static let textCellPadding: CGFloat = 4 + 4 + 3

    // MARK: Delegate: cells

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode, let tableColumn,
            let column = ListColumn(rawValue: tableColumn.identifier.rawValue)
        else { return nil }
        let cell: NSTableCellView
        let content: CellContent
        if column == .name {
            let iconSize = appearance?.iconSize ?? 16
            let identifier = NameCell.identifier(iconSize: iconSize)
            let nameCell =
                outlineView.makeView(withIdentifier: identifier, owner: nil) as? NameCell ?? NameCell(iconSize: iconSize)
            nameCell.owner = self
            nameCell.show(
                node, iconSize: iconSize, preview: appearance?.showIconPreview ?? true,
                scale: outlineView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
            content = CellContent(node.displayName)
            cell = nameCell
        } else {
            let identifier = NSUserInterfaceItemIdentifier("text." + column.rawValue)
            let textCell =
                outlineView.makeView(withIdentifier: identifier, owner: nil) as? TextCell
                ?? TextCell(identifier: identifier, alignment: column.alignment)
            content = self.content(for: column, of: node)
            textCell.textField?.stringValue = content.text
            cell = textCell
        }
        // Reused cells keep their font: set it only when it differs, so unchanged cells are not
        // laid out again.
        if let field = cell.textField, field.font != cellFont { field.font = cellFont }
        if cell.toolTip != content.toolTip { cell.toolTip = content.toolTip }
        let isCut = isCutPath?(node.entry.path) == true
        cell.alphaValue = (node.entry.isHidden || isCut) ? 0.5 : 1
        return cell
    }

    /// The text (and tooltip) of a cell.
    func content(for column: ListColumn, of node: FileNode) -> CellContent {
        let entry = node.entry
        switch column {
        case .name:
            return CellContent(node.displayName)
        case .dateModified, .dateCreated, .dateAdded:
            let date = column == .dateModified ? entry.modified : column == .dateCreated ? entry.created : entry.added
            return CellContent(dates.string(from: date, tier: tier(of: column)))
        case .size:
            // Files (symbolic links included) by their own logical size; folders and packages
            // as the size engine says, "--" until it does.
            if entry.isDirectory { return sizeContent?(node) ?? .dash }
            return entry.size.map { CellContent(FileSizeText.string($0)) } ?? .dash
        case .kind:
            return CellContent(entry.kind)
        case .dateLastOpened, .version, .comments:
            guard let attribute = column.lateAttribute else { return .empty }
            return lateContent?(node, attribute) ?? .empty
        }
    }

    /// Formats a date as this list's date cells do (Date Last Opened's values, later).
    func dateText(_ date: Date?, column: ListColumn) -> String {
        dates.string(from: date, tier: tier(of: column))
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isReloading else { return }
        lastUserSelection = .now
        onSelectionChange?()
    }

    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        guard tableColumn == nil || tableColumn?.identifier == ListColumn.name.identifier else { return nil }
        return (item as? FileNode)?.displayName
    }

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, row < nodes.count else { return }
        let selection = selectedNodes
        onOpen?(selection.contains { $0 === nodes[row] } ? selection : [nodes[row]])
    }

    fileprivate func previewLoadStarted() { pendingPreviewLoads += 1 }
    fileprivate func previewLoadEnded() { pendingPreviewLoads -= 1 }

    // MARK: Dates

    private func tier(of column: ListColumn) -> DateColumnFormatter.Tier {
        if let tier = dateTiers[column] { return tier }
        let width = tableColumn(column)?.width ?? 181
        let tier = dates.tier(fitting: width, font: cellFont)
        dateTiers[column] = tier
        return tier
    }

    private func updateDateTiers() {
        for column in ListColumn.allCases where column.isDate { updateDateTier(for: column, reloadsCells: false) }
    }

    /// The longest format that fits the column, chosen again when its width or the text size
    /// changes. Its cells are formatted again if the format changed.
    private func updateDateTier(for column: ListColumn, reloadsCells: Bool = true) {
        guard let tableColumn = tableColumn(column) else { return }
        let tier = dates.tier(fitting: tableColumn.width, font: cellFont)
        guard dateTiers[column] != tier else { return }
        dateTiers[column] = tier
        if reloadsCells { reloadCells(rows: rowsWithCells, columns: [column]) }
    }

    /// Dates read differently after midnight ("aujourd’hui" becomes "hier"), and after a change
    /// of clock, time zone or locale. Only the date cells that exist are formatted again: the
    /// listing is not read again, and the other rows are formatted when they are shown.
    private func observeDateChanges() {
        let center = NotificationCenter.default
        let refreshes: [Notification.Name] = [.NSCalendarDayChanged, .NSSystemClockDidChange]
        for name in refreshes {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshDateCells() }
                })
        }
        let rebuilds: [Notification.Name] = [.NSSystemTimeZoneDidChange, NSLocale.currentLocaleDidChangeNotification]
        for name in rebuilds {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.localeDidChange() }
                })
        }
    }

    private func refreshDateCells() {
        dateCellRefreshes += 1
        reloadCells(rows: rowsWithCells, columns: ListColumn.allCases.filter(\.isDate))
        // Date Last Opened is among them: values that went stale are read again.
        scheduleVisibleRowsReport()
    }

    private func localeDidChange() {
        dates.rebuild()
        dateTiers = [:]
        updateDateTiers()
        refreshDateCells()
    }
}

// MARK: - Scripts and tests: the user's mouse in the header

extension ListViewController {
    /// The columns as shown, in table order: `id:on|off:width`, Name as `fit(width)` while it
    /// fills the window.
    var columnsDescription: [String] {
        outlineView.tableColumns.map { tableColumn in
            let id = tableColumn.identifier.rawValue
            let width = Int(tableColumn.width.rounded())
            let shown = id == ListColumn.name.rawValue && nameFills ? "fit(\(width))" : "\(width)"
            return "\(id):\(tableColumn.isHidden ? "off" : "on"):\(shown)"
        }
    }

    var tableWidth: CGFloat { outlineView.frame.width }
    var clipWidth: CGFloat { scrollView.contentView.bounds.width }

    /// The live width of a column.
    func width(of column: ListColumn) -> CGFloat? { tableColumn(column)?.width }

    /// A width set in code, as applying settings does (without its guard): AppKit reports no
    /// dragged column for it, so it is never recorded.
    func setWidthInCode(_ column: ListColumn, _ width: CGFloat) {
        tableColumn(column)?.width = width
    }

    /// A drag of the divider on the right edge of `column`'s header by `dx` points: mouse down,
    /// eight drag events, mouse up, through AppKit's own tracking loop. Needs a window.
    func simulateDividerDrag(_ column: ListColumn, by dx: CGFloat) {
        let index = outlineView.column(withIdentifier: column.identifier)
        guard index >= 0 else { return }
        trackHeader(from: headerView.headerRect(ofColumn: index).maxX - 1, by: dx, steps: 8)
    }

    /// A click on `column`'s header, through AppKit's own tracking loop: it sorts, as the user's
    /// click does. Needs a window.
    func simulateHeaderMouseClick(_ column: ListColumn) {
        let index = outlineView.column(withIdentifier: column.identifier)
        guard index >= 0 else { return }
        trackHeader(from: headerView.headerRect(ofColumn: index).midX, by: 0, steps: 0)
    }

    /// A double-click on the divider on the right edge of `column`'s header.
    func simulateDividerDoubleClick(_ column: ListColumn) {
        let index = outlineView.column(withIdentifier: column.identifier)
        guard index >= 0 else { return }
        let x = headerView.headerRect(ofColumn: index).maxX - 1
        trackHeader(from: x, by: 0, steps: 0, clickCount: 1)
        trackHeader(from: x, by: 0, steps: 0, clickCount: 2)
    }

    /// A drag of `column`'s header to the place of the shown column now at `index`, counting
    /// shown columns only, as the user sees them (Name is 0): hidden columns have no header to
    /// drag to.
    func simulateHeaderDrag(_ column: ListColumn, to index: Int) {
        let shown = outlineView.tableColumns.indices.filter { !outlineView.tableColumns[$0].isHidden }
        let from = outlineView.column(withIdentifier: column.identifier)
        guard let position = shown.firstIndex(of: from), index >= 0, index < shown.count, index != position else {
            return
        }
        let source = headerView.headerRect(ofColumn: from)
        let destination = headerView.headerRect(ofColumn: shown[index])
        // Lined up with the target's far edge, so the dragged header passes all of it.
        let dx = index > position ? destination.maxX - source.maxX : destination.minX - source.minX
        trackHeader(from: source.midX, by: dx, steps: 12)
    }

    /// AppKit's header menu, as a right click on the header builds it.
    func headerMenu() -> NSMenu? {
        guard let window = outlineView.window else { return nil }
        let point = headerView.convert(NSPoint(x: headerView.headerRect(ofColumn: 0).midX, y: headerView.bounds.midY), to: nil)
        guard
            let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)
        else { return nil }
        return headerView.menu(for: event)
    }

    /// The first rows as their cells show them: `name | text of each shown column`, a
    /// Quick Look icon marked `{preview}`, a Size tooltip as `{tip: …}` (its lines joined by
    /// " / ", so each row stays on one line).
    func describeRows(_ count: Int) -> [String] {
        let shown = outlineView.tableColumns.indices.filter { !outlineView.tableColumns[$0].isHidden }
        return (0..<min(count, nodes.count)).map { row in
            shown.map { index in
                let cell = outlineView.view(atColumn: index, row: row, makeIfNecessary: true) as? NSTableCellView
                var text = cell?.textField?.stringValue ?? ""
                if let nameCell = cell as? NameCell, nameCell.showsPreview { text += " {preview}" }
                if outlineView.tableColumns[index].identifier == ListColumn.size.identifier, let tip = cell?.toolTip {
                    text += " {tip: \(tip.replacingOccurrences(of: "\n", with: " / "))}"
                }
                return text
            }.joined(separator: " | ")
        }
    }

    /// `describeRows` once the Quick Look previews of those rows are in (scripts' `rows`, tests).
    /// A row off screen has no cell until one is asked for, and its preview starts only then: the
    /// cells are made first, then the previews they started are waited for, and only then are
    /// they described. A cell made off screen is temporary: AppKit may reuse it before its
    /// preview comes, which cancels the load. Describing then makes a new one, which finds the
    /// preview cached or starts it again, so the wait repeats while describing starts loads, up
    /// to `timeout` in all.
    func describeRowsOncePreviewsAreIn(_ count: Int, timeout: TimeInterval = 5) async -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        outlineView.layoutSubtreeIfNeeded()
        let shown = outlineView.tableColumns.indices.filter { !outlineView.tableColumns[$0].isHidden }
        for row in 0..<min(count, nodes.count) {
            for index in shown { _ = outlineView.view(atColumn: index, row: row, makeIfNecessary: true) }
        }
        var rows: [String]
        repeat {
            while pendingPreviewLoads > 0, Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            rows = describeRows(count)
        } while pendingPreviewLoads > 0 && Date() < deadline
        return rows
    }

    private func trackHeader(from x: CGFloat, by dx: CGFloat, steps: Int, clickCount: Int = 1) {
        guard let window = outlineView.window else { return }
        func event(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent? {
            eventNumber += 1
            let point = headerView.convert(NSPoint(x: x, y: headerView.bounds.midY), to: nil)
            return NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: eventNumber, clickCount: clickCount,
                pressure: type == .leftMouseUp ? 0 : 1)
        }
        if steps > 0 {
            for step in 1...steps {
                if let drag = event(.leftMouseDragged, x + dx * CGFloat(step) / CGFloat(steps)) {
                    NSApp.postEvent(drag, atStart: false)
                }
            }
        }
        if let up = event(.leftMouseUp, x + dx) { NSApp.postEvent(up, atStart: false) }
        guard let down = event(.leftMouseDown, x) else { return }
        // Runs AppKit's tracking loop, which takes the posted events and returns on mouse up.
        headerView.mouseDown(with: down)
        // Whatever the loop did not take is not left for the app.
        while NSApp.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp], until: Date(), inMode: .default, dequeue: true) != nil
        {}
    }
}

final class FileOutlineView: NSOutlineView {
    var onMenuForRow: ((_ row: Int) -> NSMenu?)?
    var onReturnKey: (() -> Bool)?
    var onSpaceKey: (() -> Bool)?
    var onEscapeKey: (() -> Bool)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = self.row(at: point)
        if row >= 0 {
            if !selectedRowIndexes.contains(row) {
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            return onMenuForRow?(row)
        }
        return onMenuForRow?(-1)
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if (event.keyCode == 36 || event.keyCode == 76), mods.isEmpty {
            if onReturnKey?() == true { return }
        } else if event.keyCode == 53, mods.isEmpty {
            if onEscapeKey?() == true { return }
        } else if event.charactersIgnoringModifiers == " ", mods.isEmpty {
            if onSpaceKey?() == true { return }
        }
        super.keyDown(with: event)
    }
}

// MARK: - Cells

private final class NameCell: NSTableCellView {
    static let iconGap: CGFloat = 6

    /// One identifier per icon size, so the icon's constraints never change.
    static func identifier(iconSize: Int) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("name.\(iconSize)")
    }

    weak var owner: ListViewController?
    /// True once the icon is the file's Quick Look preview.
    private(set) var showsPreview = false
    private var shownEntry: FileEntry?
    private var previewTask: Task<Void, Never>?

    init(iconSize: Int) {
        super.init(frame: .zero)
        identifier = Self.identifier(iconSize: iconSize)
        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        // An image view takes drags of files for itself, and refuses them: left as it is, a
        // drag over the icon would never reach the list.
        icon.unregisterDraggedTypes()
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        for view in [icon, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: CGFloat(iconSize)),
            icon.heightAnchor.constraint(equalToConstant: CGFloat(iconSize)),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Self.iconGap),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        imageView = icon
        textField = label
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The Finder icon, or with icon previews on, a file's Quick Look thumbnail drawn as an
    /// icon, once it is there. Folders, packages and symbolic links keep the Finder icon, as in
    /// Finder, and so do files whose thumbnail is unreadable at this size (text, source code
    /// and fonts below 33 pt; see `IconPreview`).
    func show(_ node: FileNode, iconSize: Int, preview: Bool, scale: CGFloat) {
        cancelPreview()
        textField?.stringValue = node.displayName
        let entry = node.entry
        shownEntry = entry
        showsPreview = false
        let size = CGFloat(iconSize)
        guard preview, !entry.isDirectory, !entry.isSymbolicLink, IconPreview.isLegible(entry, atPointSize: size)
        else {
            imageView?.image = node.icon
            return
        }
        let cache = ThumbnailCache.shared
        if let cached = cache.cachedThumbnail(for: entry, pointSize: size, scale: scale, iconMode: true) {
            imageView?.image = cached
            showsPreview = true
            return
        }
        imageView?.image = node.icon
        owner?.previewLoadStarted()
        previewTask = Task { [weak self, weak owner] in
            defer { owner?.previewLoadEnded() }
            let image = await cache.thumbnail(for: entry, pointSize: size, scale: scale, iconMode: true)
            // The cell may show another item by now.
            guard let self, !Task.isCancelled, self.shownEntry == entry, let image else { return }
            self.imageView?.image = image
            self.showsPreview = true
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelPreview()
        shownEntry = nil
        showsPreview = false
    }

    private func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
    }
}

private final class TextCell: NSTableCellView {
    init(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment) {
        super.init(frame: .zero)
        self.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.alignment = alignment
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        textField = label
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}
