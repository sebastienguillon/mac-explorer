import Darwin
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// A subfolder targeted by Apply to Subfolders.
nonisolated struct SubfolderTarget: Sendable, Equatable {
    /// Volume-relative path (matching `FolderKey.path`).
    let path: String
    /// Folder inode on persistent-ID volumes; nil on path-keyed volumes.
    let inode: UInt64?
    let parentInode: UInt64?
    /// Disk filename, byte for byte.
    let name: String
}

nonisolated struct SubfolderScan: Sendable {
    var targets: [SubfolderTarget] = []
    var skipped: [ProtectedLocations.Root] = []
    var unreadable = 0
}

/// Atomic progress counter read by the Apply to Subfolders progress sheet.
nonisolated final class ProgressCounter: Sendable {
    private let count = Atomic<Int>(0)

    init() {}

    var value: Int { count.load(ordering: .relaxed) }

    func add(_ amount: Int) { count.add(amount, ordering: .relaxed) }
}

/// Parallel directory scanner for Apply to Subfolders.
/// Skips mount points, symlinks, cloud placeholders (`SF_DATALESS`), `.Trash`/`.Trashes`,
/// packages, hidden folders (unless enabled), and TCC-protected roots outside user grants.
nonisolated enum SubfolderScanner {
    static let workerCount = 4

    static func scan(
        source: FolderIdentity, includeHidden: Bool, policy: PrivacyPolicy, cancel: CancelFlag,
        found: ProgressCounter
    ) -> SubfolderScan? {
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
            root: Pending(
                absolutePath: source.path, relativePath: source.key.path, parentInode: nil, isSource: true))
        let context = Context(
            source: source, device: rootInfo.st_dev, includeHidden: includeHidden, policy: policy, cancel: cancel,
            found: found)
        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            WalkIOPolicy.run { work(shared, context) }
        }
        if cancel.isSet { return nil }
        return shared.result()
    }

    static func childPaths(of name: String, inAbsolute parent: String, key parentKey: String) -> (
        absolute: String, relative: String
    ) {
        (FolderPath.child(parent, name), parentKey.isEmpty ? name : parentKey + "/" + name)
    }

    private struct Pending: Sendable {
        let absolutePath: String
        let relativePath: String
        let parentInode: UInt64?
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

    private final class Shared: @unchecked Sendable {
        let condition = NSCondition()
        var stack: [Pending]
        var busy = 0
        var targets: [SubfolderTarget] = []
        var skipped: [String: ProtectedLocations.Root] = [:]
        var unreadable = 0
        let packageExtensions = Mutex<[String: Bool]>([:])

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
                for root in skipped where shared.skipped[root.matchKey] == nil { shared.skipped[root.matchKey] = root }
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

    private static func list(_ folder: Pending, _ reader: BulkDirectoryReader, _ shared: Shared, _ context: Context)
        -> Outcome
    {
        let fd = open(folder.absolutePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .vanished : .unreadable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .unreadable }
        // Guard against mount-point TOCTOU swap between directory listing and open().
        guard info.st_dev == context.device else { return .vanished }

        let persistent = context.source.supportsPersistentIDs
        let target =
            folder.isSource
            ? nil
            : SubfolderTarget(
                path: folder.relativePath,
                inode: persistent ? UInt64(info.st_ino) : nil,
                parentInode: persistent ? folder.parentInode : nil,
                name: FolderPath.lastComponent(of: folder.relativePath))

        var children: [Pending] = []
        var skipped: [ProtectedLocations.Root] = []
        var unreadable = 0
        let status = reader.forEachEntry(in: fd, shouldContinue: { !context.cancel.isSet }) { entry in
            guard entry.error == 0, entry.isDirectory else { return }
            if entry.isMountPoint || entry.device != context.device { return }
            if entry.flags & UInt32(SF_DATALESS) != 0 { return }
            let name = entry.name
            if name == ".Trash" || name == ".Trashes" { return }
            if entry.finderFlags & BulkDirectoryReader.hasBundleFlag != 0 || isPackage(name, shared) { return }
            if !context.includeHidden, name.hasPrefix(".") || entry.flags & UInt32(UF_HIDDEN) != 0 { return }
            let paths = childPaths(of: name, inAbsolute: folder.absolutePath, key: folder.relativePath)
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

    private static func isPackage(_ name: String, _ shared: Shared) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        guard !ext.isEmpty, ext.count <= 32 else { return false }
        if let known = shared.packageExtensions.withLock({ $0[ext] }) { return known }
        let isPackage = UTType(filenameExtension: ext, conformingTo: .directory)?.conforms(to: .package) ?? false
        shared.packageExtensions.withLock { cache in
            if cache.count < 2048 { cache[ext] = isPackage }
        }
        return isPackage
    }
}
