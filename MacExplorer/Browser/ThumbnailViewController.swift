import AppKit
import CoreText

/// The thumbnails layout: a grid of Quick Look thumbnails with names below.
final class ThumbnailViewController: NSViewController, FilePresenter, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var onSelectionChange: (() -> Void)?
    var onOpen: (([FileNode]) -> Void)?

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
        updateItemSize()

        let scrollView = NSScrollView()
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        view = scrollView
    }

    var firstResponderView: NSView { collectionView }

    var selectedNodes: [FileNode] {
        collectionView.selectionIndexPaths.sorted().compactMap { $0.item < nodes.count ? nodes[$0.item] : nil }
    }

    func display(_ nodes: [FileNode], selecting names: Set<String>, scrollToTop: Bool) {
        loadViewIfNeeded()
        self.nodes = nodes
        isReloading = true
        collectionView.reloadData()
        let selection = Set(nodes.indices.filter { names.contains(nodes[$0].name) }.map { IndexPath(item: $0, section: 0) })
        collectionView.selectionIndexPaths = selection
        isReloading = false
        if scrollToTop { collectionView.scroll(.zero) }
        if scrollToTop, let first = selection.min() {
            collectionView.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge)
        }
        onSelectionChange?()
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
        (item as? ThumbnailItem)?.configure(nodes[indexPath.item], size: thumbnailSize, scale: backingScale)
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if !isReloading { onSelectionChange?() }
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        if !isReloading { onSelectionChange?() }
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

    override func keyDown(with event: NSEvent) {
        if event.timestamp - lastTypedAt > Self.typeSelectPause { typed = "" }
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

    override func loadView() {
        view = itemView
    }

    func configure(_ node: FileNode, size: CGFloat, scale: CGFloat) {
        entry = node.entry
        itemView.title = node.displayName
        itemView.thumbnailSize = size
        itemView.alphaValue = node.entry.isHidden ? 0.5 : 1
        if let cached = ThumbnailCache.shared.cachedThumbnail(for: node.entry, pointSize: size, scale: scale) {
            itemView.image = cached
        } else {
            itemView.image = node.icon
            loadThumbnail(scale: scale)
        }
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
        itemView.image = nil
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
            guard let self, !Task.isCancelled, self.entry?.url == entry.url, let image else { return }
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
    private static let nameFont = NSFont.systemFont(ofSize: 12)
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
        didSet {
            for line in lines { line.textColor = isSelected ? .alternateSelectedControlTextColor : .labelColor }
            needsDisplay = true
        }
    }

    private let imageView = NSImageView()
    private let lines = [makeLine(.byTruncatingTail), makeLine(.byTruncatingMiddle)]
    private var imageFrame = NSRect.zero

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 156, height: 174))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imageView)
        for line in lines { addSubview(line) }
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
        let maxWidth = bounds.width - 6
        let (first, second) = Self.nameLines(title, font: Self.nameFont, width: maxWidth - Self.labelPadding)
        var y = imageFrame.maxY + 6
        for (line, text) in zip(lines, [first, second ?? ""]) {
            if line.stringValue != text { line.stringValue = text }
            line.isHidden = text.isEmpty
            let fitting = line.cell?.cellSize ?? NSSize(width: maxWidth, height: 16)
            let width = min(maxWidth, ceil(fitting.width))
            let height = ceil(fitting.height)
            line.frame = NSRect(x: (bounds.width - width) / 2, y: y, width: width, height: height)
            y += height
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected else { return }
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: imageFrame.insetBy(dx: -4, dy: -4), xRadius: 6, yRadius: 6).fill()
        NSColor.selectedContentBackgroundColor.setFill()
        for line in lines where !line.isHidden {
            NSBezierPath(roundedRect: line.frame.insetBy(dx: -4, dy: -1), xRadius: 4, yRadius: 4).fill()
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
        count = max(1, text.rangeOfComposedCharacterSequence(at: count).location)
        let first = text.substring(to: count)
        let trimmed = first.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return (trimmed.isEmpty ? first : trimmed, text.substring(from: count))
    }
}
