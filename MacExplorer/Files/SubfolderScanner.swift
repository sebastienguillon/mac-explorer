import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// A subfolder Apply to Subfolders gives the source's view options to.
nonisolated struct SubfolderTarget: Sendable, Equatable {
    /// Relative to the volume's root, like `FolderKey.path`.
    let path: String
    /// The folder's inode, read from the open folder itself (`fstat`); nil on volumes without
    /// persistent IDs, where rows are keyed by path.
    let inode: UInt64?
    let parentInode: UInt64?
    /// The name on disk, byte for byte.
    let name: String
}

nonisolated struct SubfolderScan: Sendable {
    var targets: [SubfolderTarget] = []
    /// Protected places left out with their contents, each once, sorted by path.
    var skipped: [ProtectedLocations.Root] = []
    /// Folders that could not be opened (no permission, name too long).
    var unreadable = 0
}

/// How many subfolders a scan has found so far, read by the progress sheet.
nonisolated final class ProgressCounter: Sendable {
    private let count = Atomic<Int>(0)

    init() {}

    var value: Int { count.load(ordering: .relaxed) }

    func add(_ amount: Int) { count.add(amount, ordering: .relaxed) }
}

/// Finds the subfolders Apply to Subfolders changes: every folder below the source, at every
/// depth, except what the user does not see as a folder of this tree or what must not be
/// opened behind the user's back.
///
/// Skipped, with their contents:
/// - other volumes (mount points, automounter triggers, another device), symbolic links (and
///   aliases, which are files), cloud placeholders (`SF_DATALESS`), `.Trash` and `.Trashes`;
/// - packages: they are files to the user;
/// - hidden folders, unless hidden files are shown;
/// - privacy-protected places the user has not opened in this session, and `~/Library` and
///   `/private/var/folders` unless the source is inside them (`PrivacyPolicy`). Nothing inside
///   them is ever opened, so the scan never makes macOS ask for access;
/// - folders that cannot be opened (counted as unreadable).
///
/// Four workers list folders in parallel from a shared stack of paths. Each opens one folder at
/// a time (`O_NOFOLLOW_ANY`, so no link anywhere in the path is followed), lists it with
/// `getattrlistbulk`, pushes its subfolders and closes it. Every thread runs under
/// `WalkIOPolicy`, so nothing it opens is downloaded from the cloud.
nonisolated enum SubfolderScanner {
    static let workerCount = 4

    /// Nil when cancelled. `found` counts the targets as they are found.
    ///
    /// Registered with `registry` while it runs, so an unmount stops it and waits for its
    /// folders to close before the eject goes on (the size walks' guard, §4.7).
    static func scan(
        source: FolderIdentity, includeHidden: Bool, policy: PrivacyPolicy, cancel: CancelFlag,
        found: ProgressCounter, registry: WalkRegistry = .shared
    ) -> SubfolderScan? {
        let token = registry.enter(path: source.path, cancel: cancel)
        defer { registry.leave(token) }
        // Stopped before it began (its volume is being unmounted): nothing is opened.
        if cancel.isSet { return nil }
        var rootInfo = stat()
        let statted = WalkIOPolicy.run {
            let rootFD = open(source.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard rootFD >= 0 else { return false }
            defer { close(rootFD) }
            return fstat(rootFD, &rootInfo) == 0
        }
        guard statted else { return SubfolderScan(unreadable: 1) }

        let shared = Shared(
            root: Pending(absolutePath: source.path, relativePath: source.key.path, parentInode: nil, isSource: true))
        let context = Context(
            source: source, device: rootInfo.st_dev, includeHidden: includeHidden, policy: policy, cancel: cancel,
            found: found)
        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            WalkIOPolicy.run { work(shared, context) }
        }
        if cancel.isSet { return nil }
        return shared.result()
    }

    /// The absolute and the stored (volume-relative) path of `name` in the folder at `parent`,
    /// stored as `parentKey`. Root-aware: in "/" a folder is "/Users" and "Users", never "//Users"
    /// or "/Users". The stored path is the parent's key and the name, never cut from the absolute
    /// path: that one starts with the source's `path`, which spells its names decomposed, and a
    /// key is spelled as on disk (a composed "é" written by Windows, Linux or Python stays so).
    static func childPaths(of name: String, inAbsolute parent: String, key parentKey: String) -> (
        absolute: String, relative: String
    ) {
        (FolderPath.child(parent, name), parentKey.isEmpty ? name : parentKey + "/" + name)
    }

    /// The stored path of the open folder `fd`, as `FolderIdentity` spells it (`realpath`, and so
    /// the windows' keys): on FAT and exFAT a listing spells a composed name decomposed, while the
    /// folder's own path keeps it composed [measured, fatfix round 3, `spike/nfc`]. Elsewhere the
    /// listing's bytes are the stored ones.
    private static func storedPath(of fd: Int32, source: FolderIdentity) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) != -1 else { return nil }
        return source.relativePath(ofAbsolute: buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
    }

    // MARK: Workers

    private struct Pending: Sendable {
        let absolutePath: String
        let relativePath: String
        let parentInode: UInt64?
        /// The source itself is listed but is not a target.
        var isSource = false
    }

    private struct Context: Sendable {
        let source: FolderIdentity
        let device: dev_t
        let includeHidden: Bool
        let policy: PrivacyPolicy
        let cancel: CancelFlag
        let found: ProgressCounter
    }

    /// The work stack and the results, behind one lock.
    private final class Shared: @unchecked Sendable {
        let condition = NSCondition()
        var stack: [Pending]
        /// Workers listing a folder now: the scan ends when the stack is empty and none is.
        var busy = 0
        var targets: [SubfolderTarget] = []
        var skipped: [String: ProtectedLocations.Root] = [:]
        var unreadable = 0
        /// Whether a name extension is a package's, per lowercased extension.
        var packageExtensions: [String: Bool] = [:]

        init(root: Pending) {
            stack = [root]
        }

        func result() -> SubfolderScan {
            SubfolderScan(
                targets: targets, skipped: skipped.values.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) },
                unreadable: unreadable)
        }
    }

    private static func work(_ shared: Shared, _ context: Context) {
        let reader = BulkDirectoryReader(finderInfo: true)
        while true {
            shared.condition.lock()
            while shared.stack.isEmpty, shared.busy > 0, !context.cancel.isSet { shared.condition.wait() }
            if context.cancel.isSet || shared.stack.isEmpty {
                shared.condition.broadcast()
                shared.condition.unlock()
                return
            }
            let folder = shared.stack.removeLast()
            shared.busy += 1
            shared.condition.unlock()

            let outcome = list(folder, reader, shared, context)

            shared.condition.lock()
            shared.busy -= 1
            switch outcome {
            case .listed(let target, let children, let skipped, let unreadable):
                if let target { shared.targets.append(target) }
                shared.stack.append(contentsOf: children)
                for root in skipped where shared.skipped[root.path] == nil { shared.skipped[root.path] = root }
                shared.unreadable += unreadable
            case .unreadable:
                shared.unreadable += 1
            case .vanished:
                break
            }
            shared.condition.broadcast()
            shared.condition.unlock()
            if case .listed(let target?, _, _, _) = outcome, target.path != context.source.key.path {
                context.found.add(1)
            }
        }
    }

    private enum Outcome {
        case listed(SubfolderTarget?, children: [Pending], skipped: [ProtectedLocations.Root], unreadable: Int)
        case unreadable
        case vanished
    }

    /// Opens `folder` (it becomes a target once it is open: its inode is read from the open
    /// folder, which gives the canonical one for firmlinks) and lists its subfolders.
    private static func list(_ folder: Pending, _ reader: BulkDirectoryReader, _ shared: Shared, _ context: Context)
        -> Outcome
    {
        let fd = open(folder.absolutePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .vanished : .unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unreadable }
        let persistent = context.source.supportsPersistentIDs
        // Rows on volumes keyed by path are found by these bytes.
        let relative = persistent ? folder.relativePath : storedPath(of: fd, source: context.source) ?? folder.relativePath
        let target =
            folder.isSource
            ? nil
            : SubfolderTarget(
                path: relative, inode: persistent ? UInt64(info.st_ino) : nil,
                parentInode: persistent ? folder.parentInode : nil, name: FolderPath.lastComponent(of: relative))

        var children: [Pending] = []
        var skipped: [ProtectedLocations.Root] = []
        var unreadable = 0
        let status = reader.forEachEntry(in: fd, shouldContinue: { !context.cancel.isSet }) { entry in
            guard entry.error == 0, entry.isDirectory else { return }  // links and aliases are not directories
            if entry.isMountPoint || entry.device != context.device { return }
            if entry.flags & UInt32(SF_DATALESS) != 0 { return }
            let name = entry.name
            if name == ".Trash" || name == ".Trashes" { return }
            if entry.finderFlags & BulkDirectoryReader.hasBundleFlag != 0 || isPackage(name, shared) { return }
            if !context.includeHidden, name.hasPrefix(".") || entry.flags & UInt32(UF_HIDDEN) != 0 { return }
            let paths = childPaths(of: name, inAbsolute: folder.absolutePath, key: relative)
            if case .skip(let root) = context.policy.decision(forFolder: paths.absolute) {
                skipped.append(root)
                return
            }
            children.append(
                Pending(absolutePath: paths.absolute, relativePath: paths.relative, parentInode: UInt64(info.st_ino)))
        }
        if status != 0, status != ECANCELED { unreadable += 1 }
        return .listed(target, children: children, skipped: skipped, unreadable: unreadable)
    }

    /// A folder whose extension makes it a package (an app, a bundle, a document package). The
    /// answer is cached per extension: asking Launch Services costs microseconds per call.
    private static func isPackage(_ name: String, _ shared: Shared) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        guard !ext.isEmpty else { return false }
        shared.condition.lock()
        let known = shared.packageExtensions[ext]
        shared.condition.unlock()
        if let known { return known }
        let isPackage = UTType(filenameExtension: ext, conformingTo: .directory)?.conforms(to: .package) ?? false
        shared.condition.lock()
        shared.packageExtensions[ext] = isPackage
        shared.condition.unlock()
        return isPackage
    }
}
