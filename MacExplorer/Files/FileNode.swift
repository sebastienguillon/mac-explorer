import AppKit

/// An item shown in a file view. Nodes are reused when a folder reloads, so selections
/// survive refreshes.
///
/// Built for folders that expand in place (planned after the alpha): a node knows its parent,
/// and a folder node can hold its loaded children.
final class FileNode {
    private(set) var entry: FileEntry
    weak var parent: FileNode?
    /// Loaded children. nil means not loaded; only the window's folder loads them for now.
    var children: [FileNode]?

    /// Icons drawn recently. A drawn icon keeps its rendered images (about 10 KB), so one
    /// kept per node would grow with every row scrolled past in a large folder.
    private static let icons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 1000
        return cache
    }()

    init(entry: FileEntry, parent: FileNode?) {
        self.entry = entry
        self.parent = parent
    }

    var url: URL { entry.url }
    var name: String { entry.name }
    var displayName: String { entry.displayName }

    func update(_ newEntry: FileEntry) {
        guard newEntry != entry else { return }
        entry = newEntry
    }

    /// The Finder icon, the item's own when it has a custom one. It renders lazily at the
    /// size it is drawn.
    var icon: NSImage {
        let path = FolderIdentity.fileSystemPath(url)
        // A change of date or kind can come with a new icon.
        let stamp = entry.modified?.timeIntervalSinceReferenceDate ?? 0
        let key = "\(path)|\(stamp)|\(entry.kind)" as NSString
        if let cached = Self.icons.object(forKey: key) { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        Self.icons.setObject(icon, forKey: key)
        return icon
    }
}
