import Darwin
import Foundation

/// Outcome of a single iterative folder size walk.
nonisolated enum WalkOutcome: Sendable, Equatable {
    /// Walk completed; `rootFileID` is the actual `st_ino` of the walked root directory.
    case completed(size: FolderSize, rootFileID: UInt64)
    case cancelled
    case unavailable(SizeUnavailable)
    case gone
}

/// Fast, iterative, privacy-aware directory size walker using `getattrlistbulk(2)`.
/// Runs under `WalkIOPolicy` so cloud placeholders are never downloaded and automounter triggers
/// are never mounted. Never follows symbolic links or crosses mount boundaries.
nonisolated enum BulkWalker {
    static let maxDepth = 256
    static let defaultNetworkMaxEntries = 500_000
    static let defaultNetworkMaxSeconds: Double = 120

    struct Limits: Sendable {
        var maxEntries: Int?
        var maxSeconds: Double?

        static let local = Limits(maxEntries: nil, maxSeconds: nil)
        static let network = Limits(maxEntries: defaultNetworkMaxEntries, maxSeconds: defaultNetworkMaxSeconds)
    }

    static func walk(
        root rawRoot: String,
        policy: PrivacyPolicy,
        cancel: CancelFlag,
        limits: Limits = .local,
        trace: (any Sendable)? = nil
    ) -> WalkOutcome {
        if cancel.isSet { return .cancelled }
        let root = FolderPath.normalised(rawRoot)

        // Check privacy policy on the root itself before opening anything.
        if case .skip(let protected) = policy.decision(forFolder: root) {
            switch protected.kind {
            case .prompting, .guarded: return .unavailable(.notGranted(protected))
            case .appData, .silent: return .unavailable(.protectedData(protected))
            }
        }

        return WalkIOPolicy.run {
            let rootFD = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard rootFD >= 0 else {
                let code = errno
                if code == ENOENT || code == ENOTDIR { return .gone }
                return .unavailable(.unreadable(code))
            }
            defer { close(rootFD) }

            var rootInfo = stat()
            guard fstat(rootFD, &rootInfo) == 0 else {
                return .unavailable(.unreadable(errno))
            }
            let rootDevice = rootInfo.st_dev
            let rootFileID = UInt64(rootInfo.st_ino)
            #if DEBUG
                (trace as? WalkTrace)?.record(root)
            #endif

            let reader = BulkDirectoryReader(finderInfo: false, fileSizes: true)
            var total = FolderSize()
            var stack: [(path: String, depth: Int)] = []
            var seenEntries = 0
            let deadline = limits.maxSeconds.map { ContinuousClock.now + .seconds($0) }

            func hitLimit() -> Bool {
                if let maxEntries = limits.maxEntries, seenEntries > maxEntries { return true }
                if let deadline, ContinuousClock.now >= deadline { return true }
                return false
            }

            // Scan root directory first (using its already-open fd).
            func scanDirectory(fd: Int32, path: String, depth: Int) -> WalkOutcome? {
                var exceededLimit = false
                let status = reader.forEachEntry(in: fd, shouldContinue: { !cancel.isSet && !exceededLimit }) { entry in
                    seenEntries += 1
                    if hitLimit() {
                        exceededLimit = true
                        return
                    }
                    if entry.error != 0 {
                        total.exclusions.entryErrors += 1
                        return
                    }
                    if entry.isDirectory {
                        if entry.isMountPoint || entry.device != rootDevice { return }
                        if entry.flags & UInt32(SF_DATALESS) != 0 {
                            total.exclusions.placeholderFolders += 1
                            return
                        }
                        total.folders += 1
                        let childPath = FolderPath.child(path, entry.name)
                        if case .skip(let protected) = policy.decision(forFolder: childPath) {
                            total.exclusions.addSkippedRoot(protected.path)
                            return
                        }
                        if depth >= maxDepth {
                            total.exclusions.entryErrors += 1
                            return
                        }
                        stack.append((childPath, depth + 1))
                    } else {
                        total.files += 1
                        let (sum, overflow) = total.logical.addingReportingOverflow(entry.totalSize)
                        total.logical = overflow ? Int64.max : sum
                    }
                }
                if exceededLimit { return .unavailable(.tooLarge) }
                if cancel.isSet || status == ECANCELED { return .cancelled }
                if status != 0 { total.exclusions.entryErrors += 1 }
                return nil
            }

            if let early = scanDirectory(fd: rootFD, path: root, depth: 0) {
                return early
            }

            while let next = stack.popLast() {
                if cancel.isSet { return .cancelled }
                if hitLimit() { return .unavailable(.tooLarge) }

                let fd = open(next.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                if fd < 0 {
                    let code = errno
                    if code == ENOENT || code == ENOTDIR { continue }
                    if code == EACCES || code == EPERM {
                        total.exclusions.unreadableFolders += 1
                    } else {
                        total.exclusions.entryErrors += 1
                    }
                    continue
                }
                var info = stat()
                let valid = fstat(fd, &info) == 0 && info.st_dev == rootDevice
                if !valid {
                    close(fd)
                    continue
                }
                #if DEBUG
                    (trace as? WalkTrace)?.record(next.path)
                #endif
                let early = scanDirectory(fd: fd, path: next.path, depth: next.depth)
                close(fd)
                if let early { return early }
            }

            return .completed(size: total, rootFileID: rootFileID)
        }
    }
}
