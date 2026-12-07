import AppKit

/// The left sidebar: Favourites and Locations, like Finder's (no Tags).
///
/// For now the favourites are a fixed list; editing them and importing Finder's come later.
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelect: ((URL) -> Void)?

    final class Section {
        let title: String
        var items: [Item]

        init(title: String, items: [Item]) {
            self.title = title
            self.items = items
        }
    }

    final class Item {
        let title: String
        let url: URL
        let icon: NSImage?

        init(title: String, url: URL, icon: NSImage?) {
            self.title = title
            self.url = url
            self.icon = icon
        }

        var path: String { FolderIdentity.fileSystemPath(url) }
    }

    let outlineView = NSOutlineView()
    private var sections: [Section] = []
    private var highlightedPath: String?
    private var isUpdatingSelection = false

    private static let headerIdentifier = NSUserInterfaceItemIdentifier("HeaderCell")
    private static let itemIdentifier = NSUserInterfaceItemIdentifier("DataCell")

    override func loadView() {
        outlineView.style = .sourceList
        // As in Finder, a click shows the place and the keyboard stays with the files.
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

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 220, height: 600))
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        view = scrollView

        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            workspace.addObserver(self, selector: #selector(volumesChanged(_:)), name: name, object: nil)
        }
        reload()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // The single column always spans the sidebar, so names are only cut when it is narrow.
        outlineView.sizeLastColumnToFit()
    }

    /// Selects the item for the window's folder, if the sidebar has one (without navigating).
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

    @objc private func volumesChanged(_ notification: Notification) {
        reload()
    }

    private func reload() {
        sections = [
            Section(title: String(localized: "Favorites"), items: Self.favourites()),
            Section(title: String(localized: "Locations"), items: Self.locations()),
        ]
        outlineView.reloadData()
        outlineView.expandItem(nil, expandChildren: true)
        if let highlightedPath { highlight(path: highlightedPath) }
    }

    private static func favourites() -> [Item] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            Item(
                title: String(localized: "Applications"), url: URL(fileURLWithPath: "/Applications", isDirectory: true),
                icon: icon("SidebarApplicationsFolder", fallback: "square.grid.3x3")),
            Item(title: NSUserName(), url: home, icon: icon("SidebarHomeFolder", fallback: "house")),
            Item(
                title: String(localized: "Desktop"), url: home.appendingPathComponent("Desktop", isDirectory: true),
                icon: icon("SidebarDesktopFolder", fallback: "menubar.dock.rectangle")),
            Item(
                title: String(localized: "Documents"), url: home.appendingPathComponent("Documents", isDirectory: true),
                icon: icon("SidebarDocumentsFolder", fallback: "doc")),
            Item(
                title: String(localized: "Downloads"), url: home.appendingPathComponent("Downloads", isDirectory: true),
                icon: icon("SidebarDownloadsFolder", fallback: "arrow.down.circle")),
        ]
    }

    private static func locations() -> [Item] {
        let keys: [URLResourceKey] = [
            .volumeLocalizedNameKey, .volumeIsRootFileSystemKey, .volumeIsInternalKey,
            .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsBrowsableKey, .volumeIsLocalKey,
        ]
        let volumes =
            FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var items: [(isRoot: Bool, item: Item)] = []
        for url in volumes {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.volumeIsBrowsable ?? true else { continue }
            let isRoot = values?.volumeIsRootFileSystem ?? false
            let image: NSImage?
            if values?.volumeIsLocal == false {
                image = icon("SidebarNetwork", fallback: "network")
            } else if isRoot || values?.volumeIsInternal == true {
                image = icon("SidebarInternalDisk", fallback: "internaldrive")
            } else if values?.volumeIsRemovable == true {
                image = icon("SidebarRemovableDisk", fallback: "externaldrive")
            } else {
                image = icon("SidebarExternalDisk", fallback: "externaldrive")
            }
            let title = values?.volumeLocalizedName ?? url.lastPathComponent
            items.append((isRoot, Item(title: title, url: url, icon: image)))
        }
        return items.sorted { a, b in
            if a.isRoot != b.isRoot { return a.isRoot }
            return a.item.title.localizedStandardCompare(b.item.title) == .orderedAscending
        }.map(\.item)
    }

    private static var iconCache: [String: NSImage] = [:]

    /// Finder's own sidebar glyphs, drawn as templates so they take the accent colour.
    private static func icon(_ name: String, fallback symbol: String) -> NSImage? {
        if let cached = iconCache[name] { return cached }
        let path = "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/\(name).icns"
        let image = NSImage(contentsOfFile: path) ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        image?.isTemplate = true
        if let image { iconCache[name] = image }
        return image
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

    // MARK: Delegate

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { item is Section }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is Item }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let section = item as? Section {
            let cell =
                outlineView.makeView(withIdentifier: Self.headerIdentifier, owner: nil) as? NSTableCellView
                ?? Self.makeCell(identifier: Self.headerIdentifier, withImage: false)
            cell.textField?.stringValue = section.title
            return cell
        }
        guard let entry = item as? Item else { return nil }
        let cell =
            outlineView.makeView(withIdentifier: Self.itemIdentifier, owner: nil) as? NSTableCellView
            ?? Self.makeCell(identifier: Self.itemIdentifier, withImage: true)
        cell.textField?.stringValue = entry.title
        cell.imageView?.image = entry.icon
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelection, let item = outlineView.item(atRow: outlineView.selectedRow) as? Item else { return }
        onSelect?(item.url)
    }

    private static func makeCell(identifier: NSUserInterfaceItemIdentifier, withImage: Bool) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        cell.textField = label
        if withImage {
            let image = NSImageView()
            image.imageScaling = .scaleProportionallyUpOrDown
            image.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(image)
            cell.imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 18),
                image.heightAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            ])
        } else {
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2).isActive = true
        }
        NSLayoutConstraint.activate([
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}
