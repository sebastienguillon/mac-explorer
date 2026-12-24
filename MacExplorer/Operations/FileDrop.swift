import AppKit

/// The files a drag carries, with what the rules need to know about them. Worked out once when
/// the drag first comes over the app: a drag asks where it may drop at every move of the mouse.
nonisolated struct DraggedFiles {
    /// The items to copy or move. A drag from an expanded list can name a folder and items
    /// inside it: the folder takes them along, so only the folder is kept. An item named twice
    /// is kept once.
    let urls: [URL]
    /// What the items resolve to, as canonical paths in lower case: to tell a folder that is
    /// one of them or inside one, whatever the case of its name, as the copy and move code does.
    private let keys: Set<String>
    /// The canonical paths of the folders the items are in.
    let parents: Set<String>
    /// The volumes the items are on.
    let volumes: Set<dev_t>
    /// One of the items is required where it is by macOS (the home folder, a volume…): it can
    /// be copied, never moved.
    let includesProtectedItem: Bool

    init(urls dragged: [URL], volumeOf: (URL) -> dev_t? = FileDrop.volume(ofItem:)) {
        // Where each item is, spelled as the disk spells it. A symbolic link is an item of its
        // own, wherever it points: it is placed by its folder and its name, not by what it
        // resolves to, and so is not "inside" the folder it leads into.
        var folders: [URL: String] = [:]
        var places: [String] = []
        for url in dragged {
            let folder = url.deletingLastPathComponent()
            if folders[folder] == nil { folders[folder] = FileDrop.canonicalPath(folder) }
            let isLink = FileDrop.isSymbolicLink(url)
            places.append(isLink ? FolderPath.child(folders[folder] ?? "/", url.lastPathComponent) : FileDrop.canonicalPath(url))
        }
        urls = FileDrop.outermost(places).map { dragged[$0] }
        keys = Set(urls.map { FolderPath.normalised(FileDrop.canonicalPath($0)).lowercased() })
        parents = Set(urls.filter { $0.path != "/" }.compactMap { folders[$0.deletingLastPathComponent()] })
        volumes = Set(urls.compactMap(volumeOf))
        includesProtectedItem = urls.contains(where: FileOperations.isProtectedItem)
    }

    /// True if the folder at `path` is one of the items or is inside one.
    func holds(folderAt path: String) -> Bool {
        let key = FolderPath.normalised(path).lowercased()
        return keys.contains(key) || FolderPath.ancestors(of: key).contains(where: keys.contains)
    }
}

/// What dropping files on a folder does, by Finder's rules.
nonisolated enum FileDrop {
    /// What a drag of this app's items offers a destination inside the app.
    static let offeredInApp: NSDragOperation = [.copy, .move, .generic]
    /// What it offers other apps: a copy, a move, and `.delete` for the Trash in the Dock.
    /// With this offer Finder moves a dragged file within a volume (seen 2026-12-24, macOS 27.2).
    ///
    /// `.link` and `.generic` would add an alias by ⌥⌘ and a forced move by ⌘ in another app.
    /// They have not been tried with Finder: the only two drags made with them went to a
    /// folder that already held a file of that name, which proves nothing either way.
    static let offeredToOtherApps: NSDragOperation = [.copy, .move, .delete]

    @MainActor static func files(on pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    /// What dropping `files` on `folder` does: `.copy`, a move (`.move`, or `.generic` when
    /// that is all the drag allows), or `[]` when they can't be dropped there.
    ///
    /// - Copy if the drag allows nothing else: ⌥ is held, or the source only offers copies.
    /// - Move if it allows nothing else: ⌘ is held.
    /// - Otherwise move within a volume, if the source offers a move, and copy if not.
    ///
    /// Refused: a folder onto itself or into a folder it contains, a move of items already in
    /// `folder`, and a move of an item macOS requires where it is.
    static func operation(
        for files: DraggedFiles, onto folder: URL, allowed: NSDragOperation,
        volumeOf: (URL) -> dev_t? = FileDrop.volume(ofFolder:)
    ) -> NSDragOperation {
        guard !files.urls.isEmpty, isDirectory(folder) else { return [] }
        let destination = canonicalPath(folder)
        if files.holds(folderAt: destination) { return [] }

        let canCopy = allowed.contains(.copy)
        let canMove = allowed.contains(.move) || allowed.contains(.generic)
        let copies: Bool
        switch (canCopy, canMove) {
        case (false, false): return []
        case (true, false): copies = true
        case (false, true): copies = false
        case (true, true):
            // A move by default only where the source offers one as such, and within a volume.
            copies = !allowed.contains(.move) || (volumeOf(folder).map { !files.volumes.isSubset(of: [$0]) } ?? false)
        }
        if copies { return .copy }
        if files.includesProtectedItem || files.parents == [destination] { return [] }
        return allowed.contains(.move) ? .move : .generic
    }

    /// The path the copy and move code compares: the canonical one, or the path as given for
    /// an item that is no longer there.
    static func canonicalPath(_ url: URL) -> String {
        FolderIdentity.canonicalPath(of: url) ?? url.path
    }

    /// The positions in `paths` of the items that are inside no other one, each item once.
    static func outermost(_ paths: [String]) -> [Int] {
        // Sorted with "/" before every other character, what a folder contains follows it at once.
        let sortKeys = paths.map { path in path.utf8.map { $0 == UInt8(ascii: "/") ? 0 : $0 } }
        let order = paths.indices.sorted { sortKeys[$0].lexicographicallyPrecedes(sortKeys[$1]) }
        var kept: [Int] = []
        var last: String?
        for index in order {
            let path = paths[index]
            // Byte for byte and by whole names, as paths are compared on disk.
            if let last, FolderPath.isAtOrInside(path, last) { continue }
            kept.append(index)
            last = path
        }
        return kept.sorted()
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// True if something is at `url`: a symbolic link counts, wherever it points.
    static func itemExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// The volume a dragged item is on. A symbolic link is on the volume that holds the link.
    static func volume(ofItem url: URL) -> dev_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_dev : nil
    }

    /// The volume a folder's contents are on.
    static func volume(ofFolder url: URL) -> dev_t? {
        var info = stat()
        return stat(url.path, &info) == 0 ? info.st_dev : nil
    }
}

/// Somewhere dragged files can be dropped. The views ask it while a drag hovers over a folder
/// and tell it when the drag is released there.
@MainActor protocol FileDropTarget: AnyObject {
    func dragOperation(for info: any NSDraggingInfo, onto folder: URL) -> NSDragOperation
    func acceptDrop(_ info: any NSDraggingInfo, onto folder: URL) -> Bool
    /// Items dragged from this app were released on the Trash in the Dock.
    func draggedToTrash(_ urls: [URL])
}

/// A window's drops: applies the rules, then hands the files to the window's file operations.
@MainActor final class FileDropCoordinator: FileDropTarget {
    var operations: FileOperations?
    /// The window that shows the drop's questions and progress.
    var sheetWindow: () -> NSWindow? = { nil }
    private var dragged: (sequence: Int, files: DraggedFiles)?

    private func files(of info: any NSDraggingInfo) -> DraggedFiles {
        if let dragged, dragged.sequence == info.draggingSequenceNumber { return dragged.files }
        let files = DraggedFiles(urls: FileDrop.files(on: info.draggingPasteboard))
        dragged = (info.draggingSequenceNumber, files)
        return files
    }

    func dragOperation(for info: any NSDraggingInfo, onto folder: URL) -> NSDragOperation {
        // One copy or move at a time: nothing can be dropped while one is under way.
        guard let operations, !operations.isTransferring else { return [] }
        return FileDrop.operation(for: files(of: info), onto: folder, allowed: info.draggingSourceOperationMask)
    }

    func acceptDrop(_ info: any NSDraggingInfo, onto folder: URL) -> Bool {
        // What is dropped is read from the drag itself: what was kept only served the hovering.
        dragged = nil
        guard let operations, !operations.isTransferring else { return false }
        let files = DraggedFiles(urls: FileDrop.files(on: info.draggingPasteboard))
        let operation = FileDrop.operation(for: files, onto: folder, allowed: info.draggingSourceOperationMask)
        guard operation != [] else { return false }
        // Started at once, so the answer given to the drag is true: taken, or refused.
        return operations.beginDrop(files.urls, into: folder, moving: operation != .copy, window: sheetWindow()) != nil
    }

    func draggedToTrash(_ urls: [URL]) {
        // The Trash leaves the work to the app the items came from. Only what is still in
        // place is sent there, in case macOS ever does it itself.
        let present = urls.filter(FileDrop.itemExists)
        guard let operations, !present.isEmpty else { return }
        let window = sheetWindow()
        Task { await operations.moveToTrash(present, window: window) }
    }
}
