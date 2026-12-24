import AppKit

/// The left sidebar: Favorites and Locations (with native Eject buttons for removable/ejectable
/// volumes). Preserves section expand/collapse state across volume updates and uses standard SF
/// Symbols instead of private CoreTypes bundle paths.
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelect: ((URL) -> Void)?
    /// Where files dragged onto a favorite or a location are dropped.
    weak var dropTarget: (any FileDropTarget)?

    final class Section {
        let id: String
        let title: String
        var items: [Item]

        init(id: String, title: String, items: [Item]) {
            self.id = id
            self.title = title
            self.items = items
        }
    }

    final class Item {
        let title: String
        let url: URL
        let icon: NSImage?
        let isEjectable: Bool

        init(title: String, url: URL, icon: NSImage?, isEjectable: Bool = false) {
            self.title = title
            self.url = url
            self.icon = icon
            self.isEjectable = isEjectable
        }

        var path: String { FolderIdentity.fileSystemPath(url) }
    }

    let outlineView = NSOutlineView()
    private var sections: [Section] = []
    private var collapsedSectionIDs: Set<String> = []
    private var highlightedPath: String?
    private var isUpdatingSelection = false
    private var volumeObservers: [NSObjectProtocol] = []

    private static let headerIdentifier = NSUserInterfaceItemIdentifier("HeaderCell")
    private static let itemIdentifier = NSUserInterfaceItemIdentifier("DataCell")

    isolated deinit {
        for observer in volumeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    override func loadView() {
        outlineView.style = .sourceList
        outlineView.refusesFirstResponder = true
        outlineView.headerView = nil
        outlineView.floatsGroupRows = false
        outlineView.rowSizeStyle = .default
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outlineView.outlineTableColumn = column
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.registerForDraggedTypes([.fileURL])

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 220, height: 600))
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        view = scrollView

        let workspace = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ]
        for name in names {
            let observer = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            }
            volumeObservers.append(observer)
        }
        reload()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        outlineView.sizeLastColumnToFit()
    }

    func highlight(path: String) {
        loadViewIfNeeded()
        highlightedPath = path
        isUpdatingSelection = true
        defer { isUpdatingSelection = false }
        for row in 0..<outlineView.numberOfRows {
            if let item = outlineView.item(atRow: row) as? Item, item.path == path {
                outlineView.selectRowIndexes([row], byExtendingSelection: false)
                return
            }
        }
        outlineView.deselectAll(nil)
    }

    private func reload() {
        // Remember user-collapsed sections before reloading data.
        for section in sections {
            if !outlineView.isItemExpanded(section) {
                collapsedSectionIDs.insert(section.id)
            } else {
                collapsedSectionIDs.remove(section.id)
            }
        }

        let favs = Self.favourites()
        Task.detached(priority: .userInitiated) {
            let descriptors = Self.locations()
            await MainActor.run { [weak self] in
                guard let self else { return }
                let locs = descriptors.map {
                    Item(title: $0.title, url: $0.url, icon: Self.symbol($0.symbolName), isEjectable: $0.isEjectable)
                }
                self.sections = [
                    Section(id: "favorites", title: String(localized: "Favorites"), items: favs),
                    Section(id: "locations", title: String(localized: "Locations"), items: locs),
                ]
                self.outlineView.reloadData()
                for section in self.sections where !self.collapsedSectionIDs.contains(section.id) {
                    self.outlineView.expandItem(section)
                }
                if let highlightedPath = self.highlightedPath {
                    self.highlight(path: highlightedPath)
                }
            }
        }
    }

    private static func favourites() -> [Item] {
        let home = AppDelegate.homeURL ?? FileManager.default.homeDirectoryForCurrentUser
        return [
            Item(
                title: String(localized: "Applications"),
                url: URL(fileURLWithPath: "/Applications", isDirectory: true),
                icon: symbol("square.grid.2x2")),
            Item(title: NSUserName(), url: home, icon: symbol("house")),
            Item(
                title: String(localized: "Desktop"),
                url: home.appendingPathComponent("Desktop", isDirectory: true),
                icon: symbol("menubar.dock.rectangle")),
            Item(
                title: String(localized: "Documents"),
                url: home.appendingPathComponent("Documents", isDirectory: true),
                icon: symbol("doc")),
            Item(
                title: String(localized: "Downloads"),
                url: home.appendingPathComponent("Downloads", isDirectory: true),
                icon: symbol("arrow.down.circle")),
        ]
    }

    private nonisolated struct VolumeDescriptor: Sendable {
        let title: String
        let url: URL
        let symbolName: String
        let isEjectable: Bool
    }

    private nonisolated static func locations() -> [VolumeDescriptor] {
        let keys: [URLResourceKey] = [
            .volumeLocalizedNameKey, .volumeIsRootFileSystemKey, .volumeIsInternalKey,
            .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsBrowsableKey, .volumeIsLocalKey,
        ]
        let volumes =
            FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var items: [(isRoot: Bool, descriptor: VolumeDescriptor)] = []
        for url in volumes {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.volumeIsBrowsable ?? true else { continue }
            let isRoot = values?.volumeIsRootFileSystem ?? false
            let isLocal = values?.volumeIsLocal ?? true
            let isEjectable = !isRoot && ((values?.volumeIsEjectable ?? false) || (values?.volumeIsRemovable ?? false) || !isLocal)
            let symbolName: String
            if !isLocal {
                symbolName = "network"
            } else if isRoot || values?.volumeIsInternal == true {
                symbolName = "internaldrive"
            } else {
                symbolName = "externaldrive"
            }
            let title = values?.volumeLocalizedName ?? url.lastPathComponent
            items.append((isRoot, VolumeDescriptor(title: title, url: url, symbolName: symbolName, isEjectable: isEjectable)))
        }
        return items.sorted { a, b in
            if a.isRoot != b.isRoot { return a.isRoot }
            return a.descriptor.title.localizedStandardCompare(b.descriptor.title) == .orderedAscending
        }.map(\.descriptor)
    }

    private static func symbol(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    @objc private func ejectClicked(_ sender: NSButton) {
        let row = outlineView.row(for: sender)
        guard row >= 0, let item = outlineView.item(atRow: row) as? Item else { return }
        let url = item.url
        Task.detached(priority: .userInitiated) {
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: url)
            } catch {
                await MainActor.run {
                    let alert = NSAlert(error: error)
                    alert.runModal()
                }
            }
        }
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        switch item {
        case nil: sections.count
        case let section as Section: section.items.count
        default: 0
        }
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let section = item as? Section { return section.items[index] }
        return sections[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { item is Section }

    // MARK: Dropping files on a favorite or a location

    /// The favorite or location whose row is under the pointer.
    func dropItem(under info: any NSDraggingInfo) -> Item? {
        let row = outlineView.row(at: outlineView.convert(info.draggingLocation, from: nil))
        return row >= 0 ? outlineView.item(atRow: row) as? Item : nil
    }

    func outlineView(
        _ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        // AppKit proposes a place between two rows as often as a row; files only go on a row.
        guard let target = dropItem(under: info), let dropTarget else { return [] }
        outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return dropTarget.dragOperation(for: info, onto: target.url)
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int)
        -> Bool
    {
        guard let target = item as? Item, let dropTarget else { return false }
        return dropTarget.acceptDrop(info, onto: target.url)
    }

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item is Section }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is Item }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        if let section = notification.userInfo?["NSObject"] as? Section {
            collapsedSectionIDs.insert(section.id)
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        if let section = notification.userInfo?["NSObject"] as? Section {
            collapsedSectionIDs.remove(section.id)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let section = item as? Section {
            let cell =
                outlineView.makeView(withIdentifier: Self.headerIdentifier, owner: nil) as? NSTableCellView
                ?? Self.makeHeaderCell(identifier: Self.headerIdentifier)
            cell.textField?.stringValue = section.title
            return cell
        }
        guard let entry = item as? Item else { return nil }
        let cell =
            outlineView.makeView(withIdentifier: Self.itemIdentifier, owner: nil) as? SidebarItemCell
            ?? SidebarItemCell(identifier: Self.itemIdentifier)
        cell.textField?.stringValue = entry.title
        cell.imageView?.image = entry.icon
        cell.ejectButton.isHidden = !entry.isEjectable
        cell.ejectButton.target = self
        cell.ejectButton.action = #selector(ejectClicked(_:))
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelection, let item = outlineView.item(atRow: outlineView.selectedRow) as? Item else { return }
        onSelect?(item.url)
    }

    private static func makeHeaderCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}

private final class SidebarItemCell: NSTableCellView {
    let ejectButton = NSButton()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        let image = NSImageView()
        image.imageScaling = .scaleProportionallyUpOrDown
        // An image view takes drags of files for itself, and refuses them: left as it is, a
        // drag over the icon would never reach the sidebar.
        image.unregisterDraggedTypes()
        image.translatesAutoresizingMaskIntoConstraints = false
        addSubview(image)
        imageView = image

        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label

        ejectButton.isBordered = false
        ejectButton.image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: String(localized: "Eject"))
        ejectButton.image?.isTemplate = true
        ejectButton.contentTintColor = .secondaryLabelColor
        ejectButton.toolTip = String(localized: "Eject")
        ejectButton.translatesAutoresizingMaskIntoConstraints = false
        ejectButton.isHidden = true
        addSubview(ejectButton)

        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 18),
            image.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ejectButton.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 4),
            ejectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            ejectButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            ejectButton.widthAnchor.constraint(equalToConstant: 16),
            ejectButton.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}
