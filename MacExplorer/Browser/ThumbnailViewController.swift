import AppKit
import CoreText

/// The thumbnails layout: a grid of Quick Look thumbnails with names below.
final class ThumbnailViewController: NSViewController, FilePresenter, NSCollectionViewDataSource, NSCollectionViewDelegate {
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
    /// A drag now points at the folder shown as a whole (true), or no longer does.
    var onWholeFolderDropTarget: ((Bool) -> Void)?

    let collectionView = FileCollectionView()
    private let flowLayout = NSCollectionViewFlowLayout()
    /// The items shown, in order (tests check the order the grid itself shows).
    private(set) var nodes: [FileNode] = []
    private(set) var thumbnailSize: CGFloat = CGFloat(FolderViewSettings.defaults.thumbnailSize)
    private var isReloading = false

    override func loadView() {
        flowLayout.minimumInteritemSpacing = 8
        flowLayout.minimumLineSpacing = 12
        flowLayout.sectionInset = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        collectionView.collectionViewLayout = flowLayout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.textBackgroundColor]
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ThumbnailItem.self, forItemWithIdentifier: ThumbnailItem.identifier)
        collectionView.onDoubleClick = { [weak self] index in
            guard let self, index < self.nodes.count else { return }
            let selection = self.selectedNodes
            let clicked = self.nodes[index]
            self.onOpen?(selection.contains { $0 === clicked } ? selection : [clicked])
        }
        collectionView.onTypeSelect = { [weak self] text in self?.typeSelect(text) }
        collectionView.onMenuForItem = { [weak self] index in
            guard let self else { return nil }
            if let index, index < self.nodes.count {
                let indexPath = IndexPath(item: index, section: 0)
                if !self.collectionView.selectionIndexPaths.contains(indexPath) {
                    self.isReloading = true
                    self.collectionView.selectionIndexPaths = [indexPath]
                    self.isReloading = false
                    self.onSelectionChange?()
                }
                return self.onContextMenu?(self.selectedNodes)
            }
            return self.onContextMenu?(nil)
        }
        collectionView.onReturnKey = { [weak self] in self?.onReturnKey?() ?? false }
        collectionView.onSpaceKey = { [weak self] in self?.onSpaceKey?() ?? false }
        collectionView.onEscapeKey = { [weak self] in self?.onEscapeKey?() ?? false }
        collectionView.registerForDraggedTypes([.fileURL])
        collectionView.setDraggingSourceOperationMask(FileDrop.offeredInApp, forLocal: true)
        collectionView.setDraggingSourceOperationMask(FileDrop.offeredToOtherApps, forLocal: false)
        collectionView.onDragOver = { [weak self] info in self?.dragMoved(info) ?? [] }
        collectionView.onDragLeft = { [weak self] in self?.showDropTarget(nil, wholeFolder: false) }
        collectionView.onDrop = { [weak self] info in self?.dragReleased(info) ?? false }
        updateItemSize()

        let scrollView = NSScrollView()
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        view = scrollView
    }

    var firstResponderView: NSView { collectionView }

    var hasSelection: Bool { !collectionView.selectionIndexPaths.isEmpty }

    var selectedNodes: [FileNode] {
        collectionView.selectionIndexPaths.sorted().compactMap { $0.item < nodes.count ? nodes[$0.item] : nil }
    }

    func display(_ nodes: [FileNode], selecting names: Set<[UInt8]>, scrollToTop: Bool) {
        loadViewIfNeeded()
        self.nodes = nodes
        isReloading = true
        collectionView.reloadData()
        let selection = Set(
            nodes.indices.filter { names.contains(Array(nodes[$0].name.utf8)) }.map { IndexPath(item: $0, section: 0) })
        collectionView.selectionIndexPaths = selection
        isReloading = false
        if scrollToTop { collectionView.scroll(.zero) }
        if scrollToTop, let first = selection.min() {
            collectionView.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge)
        }
        onSelectionChange?()
    }

    func select(names: Set<[UInt8]>) {
        loadViewIfNeeded()
        isReloading = true
        let selection = Set(
            nodes.indices.filter { names.contains(Array(nodes[$0].name.utf8)) }.map { IndexPath(item: $0, section: 0) })
        collectionView.selectionIndexPaths = selection
        isReloading = false
        if let first = selection.min() {
            collectionView.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge)
        }
        onSelectionChange?()
    }

    func refreshCutAppearance() {
        for item in collectionView.visibleItems() {
            guard let thumbItem = item as? ThumbnailItem,
                let indexPath = collectionView.indexPath(for: thumbItem),
                indexPath.item < nodes.count
            else { continue }
            let node = nodes[indexPath.item]
            thumbItem.setDimmed(node.entry.isHidden || isCutPath?(node.entry.path) == true)
        }
    }

    func beginInlineRename(
        for node: FileNode,
        folderPath: String,
        operations: FileOperations,
        onEnd: @escaping @MainActor (_ renamedTo: String?) -> Void
    ) -> InlineRenameSession? {
        guard let index = nodes.firstIndex(where: { $0 === node }) else { return nil }
        let indexPath = IndexPath(item: index, section: 0)
        collectionView.scrollToItems(at: [indexPath], scrollPosition: .nearestHorizontalEdge)
        collectionView.layoutSubtreeIfNeeded()
        guard let item = collectionView.item(at: indexPath) as? ThumbnailItem else { return nil }
        let labelContainer = item.labelAnchorView
        let containerFrame = collectionView.convert(labelContainer.bounds, from: labelContainer)
        let editorWidth = max(containerFrame.width + 12, 100)
        let editorFrame = NSRect(
            x: max(containerFrame.midX - editorWidth / 2, 4),
            y: containerFrame.minY,
            width: editorWidth,
            height: max(22, min(containerFrame.height, 26)))
        return InlineRenameSession(
            entry: node.entry,
            folderPath: folderPath,
            hostView: collectionView,
            anchorView: labelContainer,
            frame: editorFrame,
            font: ThumbnailItemView.nameFont,
            alignment: .center,
            operations: operations,
            onEnd: onEnd)
    }

    /// Forgets the items and stops their thumbnail requests (the window leaves the folder).
    func clear() {
        loadViewIfNeeded()
        for item in collectionView.visibleItems() { (item as? ThumbnailItem)?.cancelLoad() }
        nodes = []
        isReloading = true
        collectionView.reloadData()
        isReloading = false
    }

    /// While the slider moves, thumbnails are scaled; `final` fetches sharp ones at the new size.
    func setThumbnailSize(_ size: Double, final: Bool) {
        loadViewIfNeeded()
        thumbnailSize = CGFloat(size)
        updateItemSize()
        for item in collectionView.visibleItems() {
            (item as? ThumbnailItem)?.setThumbnailSize(thumbnailSize, scale: backingScale, reload: final)
        }
    }

    private var backingScale: CGFloat { view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    /// Selects and reveals the first item whose name starts with `text`, as Finder's icon
    /// view does.
    private func typeSelect(_ text: String) {
        guard let index = nodes.firstIndex(where: { Self.name($0.displayName, startsWith: text) }) else { return }
        let path = IndexPath(item: index, section: 0)
        collectionView.selectionIndexPaths = [path]
        collectionView.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge)
        onSelectionChange?()
    }

    /// Ignores case, accents and width, like the list's type-select.
    nonisolated static func name(_ name: String, startsWith text: String) -> Bool {
        name.range(
            of: text, options: [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: .current) != nil
    }

    private func updateItemSize() {
        let width = max(thumbnailSize + 28, 92)
        flowLayout.itemSize = NSSize(width: width, height: thumbnailSize + 12 + ThumbnailItemView.labelHeight)
    }

    // MARK: Data source and delegate

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        nodes.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath)
        -> NSCollectionViewItem
    {
        let item = collectionView.makeItem(withIdentifier: ThumbnailItem.identifier, for: indexPath)
        let node = nodes[indexPath.item]
        let isCut = isCutPath?(node.entry.path) == true
        (item as? ThumbnailItem)?.configure(node, size: thumbnailSize, scale: backingScale, isCut: isCut)
        (item as? ThumbnailItem)?.isDropTarget = node === dropTargetNode
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if !isReloading { onSelectionChange?() }
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        if !isReloading { onSelectionChange?() }
    }

    // MARK: Drag and drop

    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent)
        -> Bool
    {
        canDragItems?() ?? true
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath)
        -> (any NSPasteboardWriting)?
    {
        // An item that is no longer at its path (just renamed or removed, and the folder not
        // read again yet) is left out: the drag would carry a file that is not there.
        guard indexPath.item < nodes.count, FileDrop.itemExists(nodes[indexPath.item].url) else { return nil }
        return nodes[indexPath.item].url as NSURL
    }

    func collectionView(
        _ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
        forItemsAt indexPaths: Set<IndexPath>
    ) {
        draggedURLs = indexPaths.sorted().compactMap { $0.item < nodes.count ? nodes[$0.item].url : nil }
    }

    func collectionView(
        _ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
        dragOperation operation: NSDragOperation
    ) {
        let urls = draggedURLs
        draggedURLs = []
        onDragEnded?(urls, operation)
    }

    /// The folder a drag points at: the one whose thumbnail is under the pointer, or nil for
    /// the folder shown.
    func dropFolder(under info: any NSDraggingInfo) -> FileNode? {
        let point = collectionView.convert(info.draggingLocation, from: nil)
        guard let index = collectionView.indexPathForItem(at: point)?.item, index < nodes.count,
            nodes[index].entry.isFolder
        else { return nil }
        return nodes[index]
    }

    /// The folder whose thumbnail is drawn as the place a drop would go, if any.
    private(set) weak var dropTargetNode: FileNode?
    /// The files of the drag that began in this grid, kept until it ends.
    private var draggedURLs: [URL] = []

    private func dragMoved(_ info: any NSDraggingInfo) -> NSDragOperation {
        let folder = dropFolder(under: info)
        let operation = onValidateDrop?(info, folder) ?? []
        showDropTarget(operation == [] ? nil : folder, wholeFolder: operation != [] && folder == nil)
        return operation
    }

    private func dragReleased(_ info: any NSDraggingInfo) -> Bool {
        let folder = dropFolder(under: info)
        showDropTarget(nil, wholeFolder: false)
        return onAcceptDrop?(info, folder) ?? false
    }

    private func showDropTarget(_ node: FileNode?, wholeFolder: Bool) {
        if node !== dropTargetNode {
            dropTargetNode = node
            for case let item as ThumbnailItem in collectionView.visibleItems() {
                guard let index = collectionView.indexPath(for: item)?.item, index < nodes.count else { continue }
                item.isDropTarget = nodes[index] === node
            }
        }
        onWholeFolderDropTarget?(wholeFolder)
    }

    /// An item scrolled away no longer needs its thumbnail.
    func collectionView(
        _ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
        forRepresentedObjectAt indexPath: IndexPath
    ) {
        (item as? ThumbnailItem)?.cancelLoad()
    }
}

final class FileCollectionView: NSCollectionView {
    var onDoubleClick: ((Int) -> Void)?
    /// Type-select: called with the text typed so far.
    var onTypeSelect: ((String) -> Void)?
    var onMenuForItem: ((_ index: Int?) -> NSMenu?)?
    var onReturnKey: (() -> Bool)?
    var onSpaceKey: (() -> Bool)?
    var onEscapeKey: (() -> Bool)?
    /// A drag of files is over the grid: what releasing it here would do.
    var onDragOver: ((any NSDraggingInfo) -> NSDragOperation)?
    /// The drag left the grid, or ended.
    var onDragLeft: (() -> Void)?
    /// The drag was released over the grid. Returns whether the drop was taken.
    var onDrop: ((any NSDraggingInfo) -> Bool)?

    private var typed = ""
    private var lastTypedAt: TimeInterval = 0
    /// A pause this long starts a new search.
    private static let typeSelectPause: TimeInterval = 1

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 2 else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let indexPath = indexPathForItem(at: point) { onDoubleClick?(indexPath.item) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if let indexPath = indexPathForItem(at: point) {
            return onMenuForItem?(indexPath.item)
        }
        return onMenuForItem?(nil)
    }

    // A drop here goes on a folder's thumbnail or into the folder shown as a whole. The grid's
    // own drop handling knows "on an item" and "between two items" only, so the drag is
    // followed here instead.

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

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        true
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDrop?(sender) ?? false
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {}

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if (event.keyCode == 36 || event.keyCode == 76), mods.isEmpty {
            typed = ""
            if onReturnKey?() == true { return }
        } else if event.keyCode == 53, mods.isEmpty {
            typed = ""
            if onEscapeKey?() == true { return }
        }

        if event.timestamp - lastTypedAt > Self.typeSelectPause { typed = "" }

        if event.charactersIgnoringModifiers == " ", mods.isEmpty, typed.isEmpty {
            if onSpaceKey?() == true { return }
        }

        // A dead key (^ or ¨ on a French keyboard, ⌥E on an American one) types nothing yet:
        // the accented letter comes with the next key, and the search goes on with it.
        if event.characters?.isEmpty == true, event.modifierFlags.intersection([.command, .control]).isEmpty {
            lastTypedAt = event.timestamp
            return
        }
        guard let characters = event.characters,
            Self.isTypeSelect(characters, modifiers: event.modifierFlags, continuing: !typed.isEmpty)
        else {
            typed = ""
            super.keyDown(with: event)
            return
        }
        typed += characters
        lastTypedAt = event.timestamp
        onTypeSelect?(typed)
    }

    /// Printable text without ⌘ or ⌃ (⌥ types characters such as [ | ~ on a French keyboard).
    /// A space only continues a search (it starts none).
    nonisolated static func isTypeSelect(_ characters: String, modifiers: NSEvent.ModifierFlags, continuing: Bool)
        -> Bool
    {
        guard !characters.isEmpty, modifiers.intersection([.command, .control]).isEmpty else { return false }
        if characters == " " { return continuing }
        return characters.unicodeScalars.allSatisfy { scalar in
            // Arrows and other function keys arrive as private-use characters.
            !CharacterSet.controlCharacters.contains(scalar) && !CharacterSet.whitespacesAndNewlines.contains(scalar)
                && !(0xF700...0xF8FF).contains(scalar.value)
        }
    }
}

final class ThumbnailItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("ThumbnailItem")

    private let itemView = ThumbnailItemView()
    private var entry: FileEntry?
    private var loadTask: Task<Void, Never>?

    var labelAnchorView: NSView { itemView.labelContainer }

    /// Drawn like a selected item while a drag would drop into this folder.
    var isDropTarget = false {
        didSet { itemView.isDropTarget = isDropTarget }
    }

    override func loadView() {
        view = itemView
    }

    func configure(_ node: FileNode, size: CGFloat, scale: CGFloat, isCut: Bool = false) {
        loadTask?.cancel()
        loadTask = nil
        entry = node.entry
        itemView.title = node.displayName
        itemView.thumbnailSize = size
        itemView.alphaValue = (node.entry.isHidden || isCut) ? 0.5 : 1
        if let cached = ThumbnailCache.shared.cachedThumbnail(for: node.entry, pointSize: size, scale: scale) {
            itemView.image = cached
        } else {
            itemView.image = node.icon
            loadThumbnail(scale: scale)
        }
    }

    func setDimmed(_ dimmed: Bool) {
        itemView.alphaValue = dimmed ? 0.5 : 1
    }

    func setThumbnailSize(_ size: CGFloat, scale: CGFloat, reload: Bool) {
        itemView.thumbnailSize = size
        if reload { loadThumbnail(scale: scale) }
    }

    override var isSelected: Bool {
        didSet { itemView.isSelected = isSelected }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelLoad()
        isDropTarget = false
        itemView.image = nil
        itemView.labelContainer.isHidden = false
    }

    /// Stops the thumbnail request and forgets the item, which is no longer shown.
    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        entry = nil
    }

    private func loadThumbnail(scale: CGFloat) {
        loadTask?.cancel()
        guard let entry else { return }
        let size = itemView.thumbnailSize
        loadTask = Task { [weak self] in
            let image = await ThumbnailCache.shared.thumbnail(for: entry, pointSize: size, scale: scale)
            guard let self, !Task.isCancelled, self.entry == entry, let image else { return }
            self.itemView.image = image
        }
    }
}

/// Thumbnail above, name below, highlighted like Finder's icon view when selected.
///
/// The name wraps onto two lines as in Finder; what does not fit on the second line is cut
/// from its middle, so the end of the name (its extension) stays visible.
final class ThumbnailItemView: NSView {
    static let labelHeight: CGFloat = 34
    static let nameFont = NSFont.systemFont(ofSize: 12)
    /// What a label adds around its text, with a point for rounding.
    private static let labelPadding: CGFloat = {
        let sample = makeLine(.byTruncatingMiddle)
        sample.stringValue = "x"
        let text = NSAttributedString(string: "x", attributes: [.font: nameFont]).size().width
        return ceil((sample.cell?.cellSize.width ?? text + 8) - text) + 1
    }()

    var image: NSImage? {
        didSet { imageView.image = image }
    }
    var title = "" {
        didSet {
            guard title != oldValue else { return }
            setAccessibilityLabel(title)
            needsLayout = true
        }
    }
    var thumbnailSize: CGFloat = 128 {
        didSet { needsLayout = true }
    }
    var isSelected = false {
        didSet { if isSelected != oldValue { highlightChanged() } }
    }
    var isDropTarget = false {
        didSet { if isDropTarget != oldValue { highlightChanged() } }
    }
    private var isHighlighted: Bool { isSelected || isDropTarget }

    private func highlightChanged() {
        for line in lines { line.textColor = isHighlighted ? .alternateSelectedControlTextColor : .labelColor }
        needsDisplay = true
    }

    private let imageView = NSImageView()
    let labelContainer = FlippedContainerView()
    private let lines = [makeLine(.byTruncatingTail), makeLine(.byTruncatingMiddle)]
    private var imageFrame = NSRect.zero

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 156, height: 174))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        // An image view takes drags of files for itself, and refuses them: left as it is, a
        // drag over a thumbnail would never reach the grid.
        imageView.unregisterDraggedTypes()
        addSubview(imageView)
        addSubview(labelContainer)
        for line in lines { labelContainer.addSubview(line) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func makeLine(_ lineBreakMode: NSLineBreakMode) -> NSTextField {
        let line = NSTextField(labelWithString: "")
        line.alignment = .center
        line.font = nameFont
        line.lineBreakMode = lineBreakMode
        line.setAccessibilityElement(false)
        return line
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let side = min(thumbnailSize, bounds.width)
        imageFrame = NSRect(x: (bounds.width - side) / 2, y: 4, width: side, height: side)
        imageView.frame = imageFrame
        let maxWidth = max(bounds.width - 6, 1)
        let labelTop = imageFrame.maxY + 6
        labelContainer.frame = NSRect(x: 3, y: labelTop, width: maxWidth, height: max(bounds.height - labelTop, Self.labelHeight))
        let (first, second) = Self.nameLines(title, font: Self.nameFont, width: maxWidth - Self.labelPadding)
        var y: CGFloat = 0
        for (line, text) in zip(lines, [first, second ?? ""]) {
            if line.stringValue != text { line.stringValue = text }
            line.isHidden = text.isEmpty
            let fitting = line.cell?.cellSize ?? NSSize(width: maxWidth, height: 16)
            let width = min(maxWidth, ceil(fitting.width))
            let height = ceil(fitting.height)
            line.frame = NSRect(x: (maxWidth - width) / 2, y: y, width: width, height: height)
            y += height
        }
        if isHighlighted { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHighlighted else { return }
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: imageFrame.insetBy(dx: -4, dy: -4), xRadius: 6, yRadius: 6).fill()
        guard !labelContainer.isHidden else { return }
        NSColor.selectedContentBackgroundColor.setFill()
        for line in lines where !line.isHidden {
            let rect = convert(line.frame, from: labelContainer)
            NSBezierPath(roundedRect: rect.insetBy(dx: -4, dy: -1), xRadius: 4, yRadius: 4).fill()
        }
    }

    /// Where `name` wraps at `width`: at a word break if the first line has one, otherwise
    /// inside the word. Nil second line when the name fits on one.
    nonisolated static func nameLines(_ name: String, font: NSFont, width: CGFloat) -> (String, String?) {
        let text = name as NSString
        guard text.length > 0, width > 0 else { return (name, nil) }
        let attributed = NSAttributedString(string: name, attributes: [.font: font])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        var count = CTTypesetterSuggestLineBreak(typesetter, 0, Double(width))
        guard count < text.length else { return (name, nil) }
        let composed = text.rangeOfComposedCharacterSequence(at: count)
        count = composed.location > 0 ? composed.location : composed.upperBound
        guard count < text.length else { return (name, nil) }
        let first = text.substring(to: count)
        let trimmed = trimTrailingWhitespace(first)
        return (trimmed.isEmpty ? first : trimmed, text.substring(from: count))
    }

    private nonisolated static func trimTrailingWhitespace(_ value: String) -> String {
        var end = value.endIndex
        while end > value.startIndex {
            let prev = value.index(before: end)
            if value[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return String(value[..<end])
    }
}

final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}
