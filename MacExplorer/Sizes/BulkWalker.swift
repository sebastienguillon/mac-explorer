import Darwin
import Foundation
import Synchronization

/// A cached subtree total a walk may use instead of entering that folder, with the file ID it
/// was computed for (nil where the volume has none to check).
nonisolated struct Checkpoint: Sendable, Equatable {
    let size: FolderSize
    let fileID: UInt64?
    /// Changes up to this event ID are known to be reflected in `size` (nil: not tracked). A
    /// total composed from it is known no further: the service saves it with this ID, so a
    /// change found later in the part it did not read still makes it dirty (§4.6).
    let checkedThrough: UInt64?
    /// When the walk that found it started, in seconds since 2001 (nil: unknown). A folder
    /// renamed or moved since then (a rename sets its change time) may hold changes FSEvents
    /// reported under the path it had meanwhile: the walk goes in instead (§4.6 rule 4).
    let computed: Double?

    init(size: FolderSize, fileID: UInt64?, checkedThrough: UInt64? = nil, computed: Double? = nil) {
        self.size = size
        self.fileID = fileID
        self.checkedThrough = checkedThrough
        self.computed = computed
    }
}

/// A subtree total a walk found on its way, to be cached: big subtrees (checkpoints), and the
/// root's finished children when a walk is stopped.
nonisolated struct CheckpointRow: Sendable, Equatable {
    let path: String
    let fileID: UInt64?
    let size: FolderSize
    /// The oldest `checkedThrough` of the cached totals used inside this subtree (nil: none
    /// was used, or none was tracked): how far its changes are known, if older than the walk.
    let composedThrough: UInt64?

    init(path: String, fileID: UInt64?, size: FolderSize, composedThrough: UInt64? = nil) {
        self.path = path
        self.fileID = fileID
        self.size = size
        self.composedThrough = composedThrough
    }
}

/// Everything one walk needs, made on the main actor and handed to a background thread.
nonisolated struct WalkJob: Sendable {
    /// Normalised absolute path of the folder to size.
    var root: String
    /// Decides, before anything is opened, whether a folder may be entered (§4.4).
    var policy: PrivacyPolicy
    /// Folders that refused this process with EPERM earlier in the session: counted as
    /// unreadable without asking again.
    var negative: Set<String> = []
    /// Clean cached totals at or below the root (the root excluded), by path, each with how
    /// far its changes are known.
    var composable: [String: Checkpoint] = [:]
    /// A finished subfolder with at least this many files becomes a checkpoint.
    var checkpointFiles = 1000
    /// Network volumes: the walk gives up past these caps (`tooLarge`).
    var isNetwork = false
    var networkMaxEntries = 500_000
    var networkMaxDuration: Duration = .seconds(120)
    /// Deeper folders are not entered (counted as entry errors): one descriptor per level.
    var maxDepth = 256
    var cancel = CancelFlag()
    var trace: WalkTrace?

    init(root: String, policy: PrivacyPolicy) {
        self.root = FolderPath.normalised(root)
        self.policy = policy
    }
}

nonisolated enum WalkOutcome: Sendable, Equatable {
    case completed(FolderSize, checkpoints: [CheckpointRow], negatives: [String], composed: [String], milliseconds: Int)
    /// Stopped: what was finished is kept, so a restart composes from it.
    case cancelled(checkpoints: [CheckpointRow], rootChildren: [CheckpointRow])
    /// The volume went away during the walk (a forced unmount): no partial result.
    case volumeGone
    /// The root no longer exists.
    case gone
    /// A network walk passed its cap.
    case tooLarge
    /// Out of descriptors: tried again later, never a partial total.
    case retryLater
    case rootUnreadable(Int32)
}

/// Sizes one folder. Blocking: run it on a Dispatch thread, never the main actor or the Swift
/// cooperative pool (it waits in system calls and sets the thread's I/O policy).
nonisolated protocol DirectoryWalker: Sendable {
    func walk(_ job: WalkJob) -> WalkOutcome
}

/// The folder-size walker: `getattrlistbulk` listings (one call returns many entries with their
/// sizes, no `stat` per file), iterative, with one open descriptor per level of the folder
/// being listed and never one per folder waiting to be listed.
///
/// Iterative rather than recursive: a recursive walk overflows a Dispatch worker's 512 KiB
/// stack at about 135 levels in Debug builds [measured, D22]. The frames live on the heap.
///
/// What it never does: follow a symbolic link (links are counted at their own length; every
/// open refuses links), cross into another volume (mount points and automounter triggers are
/// left out, and so is anything on another device), download a cloud placeholder (skipped,
/// and the thread runs under `WalkIOPolicy`), or open a folder the privacy policy keeps it out
/// of (decided on the path before `openat`).
nonisolated struct BulkWalker: DirectoryWalker {
    #if DEBUG
        /// Test seams: an `openat` stand-in, descriptor counts, and a call after every listing
        /// system call (to cancel or slow a walk at a chosen point).
        nonisolated final class Hooks: Sendable {
            /// Replaces `openat` for subfolders: (parent descriptor, name, flags, depth) → descriptor.
            let openAt: (@Sendable (Int32, String, Int32, Int) -> Int32)?
            /// After every `getattrlistbulk` call, with the path being listed.
            let didRead: (@Sendable (String) -> Void)?
            private let descriptors = Mutex<(open: Int, peak: Int)>((0, 0))
            private let reads = Atomic<Int>(0)

            init(
                openAt: (@Sendable (Int32, String, Int32, Int) -> Int32)? = nil,
                didRead: (@Sendable (String) -> Void)? = nil
            ) {
                self.openAt = openAt
                self.didRead = didRead
            }

            var openDescriptors: Int { descriptors.withLock { $0.open } }
            var peakDescriptors: Int { descriptors.withLock { $0.peak } }
            var readCalls: Int { reads.load(ordering: .relaxed) }

            func opened() {
                descriptors.withLock { value in
                    value.open += 1
                    value.peak = max(value.peak, value.open)
                }
            }

            func closed() { descriptors.withLock { $0.open -= 1 } }

            func read(_ path: String) {
                reads.add(1, ordering: .relaxed)
                didRead?(path)
            }
        }

        var hooks: Hooks?
    #endif

    init() {}

    func walk(_ job: WalkJob) -> WalkOutcome {
        WalkIOPolicy.run { run(job) }
    }

    // MARK: The walk

    private struct Subfolder {
        let name: String
        let fileID: UInt64
        let flags: UInt32
    }

    private struct Frame {
        let fd: Int32
        let path: String
        let depth: Int
        /// From the parent's listing (nil for the root, whose row has its own).
        let fileID: UInt64?
        let flags: UInt32
        /// Nil until the folder is listed.
        var pending: [Subfolder]?
        var total = FolderSize()
        /// The oldest `checkedThrough` of the cached totals used in this subtree.
        var composedThrough: UInt64?
    }

    private static func older(_ a: UInt64?, _ b: UInt64?) -> UInt64? {
        guard let a else { return b }
        guard let b else { return a }
        return min(a, b)
    }

    private enum Stop { case cancelled, tooLarge }

    private func run(_ job: WalkJob) -> WalkOutcome {
        let started = ContinuousClock.now
        // Stopped before it began (its volume is being unmounted, or nobody waits for it any
        // more): it never opens anything, so it cannot keep the volume busy (§4.7).
        if job.cancel.isSet { return .cancelled(checkpoints: [], rootChildren: []) }
        // O_NOFOLLOW_ANY: the root path's policy was decided on its string; no link anywhere in
        // it may lead somewhere else (D24).
        let rootFD = open(job.root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if rootFD < 0 { return Self.rootFailure(errno) }
        opened()
        var info = stat()
        guard fstat(rootFD, &info) == 0 else {
            let error = errno
            close(rootFD)
            closed()
            return .rootUnreadable(error)
        }
        let device = info.st_dev
        job.trace?.record(job.root)

        var stack = [Frame(fd: rootFD, path: job.root, depth: 0, fileID: nil, flags: 0)]
        var checkpoints: [CheckpointRow] = []
        var rootChildren: [CheckpointRow] = []
        var negatives: [String] = []
        var composed: [String] = []
        var entries = 0
        let reader = BulkDirectoryReader(fileSizes: true)

        /// Closes what is still open (the policies are restored by `WalkIOPolicy`).
        func finish(_ outcome: WalkOutcome) -> WalkOutcome {
            for frame in stack {
                close(frame.fd)
                closed()
            }
            stack.removeAll()
            return outcome
        }

        while let top = stack.indices.last {
            if job.cancel.isSet { return finish(.cancelled(checkpoints: checkpoints, rootChildren: rootChildren)) }

            if stack[top].pending == nil {
                // List the folder: count its files, keep its subfolders for later.
                var pending: [Subfolder] = []
                var total = stack[top].total
                var stop: Stop?
                let path = stack[top].path
                let status = reader.forEachEntry(
                    in: stack[top].fd,
                    shouldContinue: {
                        // After every system call, so a cancel or a cap is seen even inside
                        // one huge folder (a sparse bundle's bands).
                        didRead(path)
                        if job.cancel.isSet {
                            stop = .cancelled
                        } else if job.isNetwork,
                            entries > job.networkMaxEntries || ContinuousClock.now - started > job.networkMaxDuration
                        {
                            stop = .tooLarge
                        }
                        return stop == nil
                    }
                ) { entry in
                    entries += 1
                    if entry.error != 0 {
                        total.exclusions.entryErrors += 1
                        return
                    }
                    if entry.isDirectory {
                        // Another volume: not counted, and not an exclusion. The device check
                        // is a second guard; the mount status alone catches what it misses.
                        if entry.isMountPoint || entry.device != device { return }
                        if entry.flags & UInt32(SF_DATALESS) != 0 {
                            total.exclusions.placeholderFolders += 1
                            return
                        }
                        pending.append(Subfolder(name: entry.name, fileID: entry.fileID, flags: entry.flags))
                    } else {
                        // Files, symbolic links (their own length), everything else.
                        total.files += 1
                        total.logical += entry.totalSize
                    }
                }
                stack[top].total = total
                stack[top].pending = pending
                switch stop {
                case .cancelled: return finish(.cancelled(checkpoints: checkpoints, rootChildren: rootChildren))
                case .tooLarge: return finish(.tooLarge)
                case nil: break
                }
                if status != 0, status != ECANCELED {
                    if Self.isVolumeGone(status) { return finish(.volumeGone) }
                    // A listing cut short: what was read counts, the total is partial.
                    stack[top].total.exclusions.entryErrors += 1
                }
                continue
            }

            if let subfolder = stack[top].pending?.popLast() {
                let child = FolderPath.child(stack[top].path, subfolder.name)
                stack[top].total.folders += 1
                // Decided on the path, before anything inside it is touched (§4.4).
                if case .skip(let root) = job.policy.decision(forFolder: child) {
                    stack[top].total.exclusions.addSkippedRoot(root.path)
                    continue
                }
                if job.negative.contains(child) {
                    stack[top].total.exclusions.unreadableFolders += 1
                    continue
                }
                // A clean cached total: no need to go in. Firmlinks are never matched, because
                // the listing gives the System side's file ID [measured].
                let isFirmlink = subfolder.flags & UInt32(SF_FIRMLINK) != 0
                if !isFirmlink, let cached = job.composable[child],
                    cached.fileID == nil || cached.fileID == subfolder.fileID,
                    !changedSince(cached, parent: stack[top].fd, subfolder.name, isNetwork: job.isNetwork)
                {
                    stack[top].total.add(cached.size)
                    stack[top].composedThrough = Self.older(stack[top].composedThrough, cached.checkedThrough)
                    composed.append(child)
                    continue
                }
                let depth = stack[top].depth + 1
                if depth > job.maxDepth {
                    stack[top].total.exclusions.entryErrors += 1
                    continue
                }
                let fd = openChild(stack[top].fd, subfolder.name, depth)
                if fd < 0 {
                    let error = errno
                    switch error {
                    case EACCES, EPERM:
                        stack[top].total.exclusions.unreadableFolders += 1
                        // EPERM where the table knows nothing: remembered for the session.
                        if error == EPERM { negatives.append(child) }
                    case ENOENT:
                        // Gone since the listing.
                        stack[top].total.folders -= 1
                    case EMFILE, ENFILE:
                        return finish(.retryLater)
                    case _ where Self.isVolumeGone(error):
                        return finish(.volumeGone)
                    default:
                        // ENAMETOOLONG, or replaced by a link or a file since the listing.
                        stack[top].total.exclusions.entryErrors += 1
                    }
                    continue
                }
                opened()
                job.trace?.record(child)
                stack.append(
                    Frame(fd: fd, path: child, depth: depth, fileID: subfolder.fileID, flags: subfolder.flags))
                continue
            }

            // The folder is done: add it to its parent.
            let frame = stack.removeLast()
            close(frame.fd)
            closed()
            guard let parent = stack.indices.last else {
                let milliseconds = Int((ContinuousClock.now - started) / .milliseconds(1))
                return .completed(
                    frame.total, checkpoints: checkpoints, negatives: negatives, composed: composed,
                    milliseconds: milliseconds)
            }
            stack[parent].total.add(frame.total)
            stack[parent].composedThrough = Self.older(stack[parent].composedThrough, frame.composedThrough)
            let isFirmlink = frame.flags & UInt32(SF_FIRMLINK) != 0
            if !isFirmlink {
                let row = CheckpointRow(
                    path: frame.path, fileID: frame.fileID, size: frame.total, composedThrough: frame.composedThrough)
                if frame.total.files >= job.checkpointFiles { checkpoints.append(row) }
                if parent == 0 { rootChildren.append(row) }
            }
        }
        // Not reached: the root's frame returns above.
        return finish(.gone)
    }

    /// Whether the subfolder `name` of the folder open at `parent` changed since `cached` was
    /// computed: its change time is later. A rename or a move sets it [measured: same inode,
    /// later change time], and what changed in the folder while it was at another path was
    /// reported by FSEvents under that path, never reaching its cached rows: a folder moved away,
    /// changed and moved back under its old name keeps its file ID, and its old total would be
    /// composed as a current one. A change in place sets it too; its event would make the row
    /// dirty anyway, so going in costs nothing more. A stat that fails says nothing: the walk
    /// goes in (and finds out). Not on a network volume, whose server's clock may run ahead of
    /// this Mac's (nothing would ever be composed there); no event history keeps those rows.
    private func changedSince(_ cached: Checkpoint, parent: Int32, _ name: String, isNetwork: Bool) -> Bool {
        guard let computed = cached.computed, !isNetwork else { return false }
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return true }
        return ChangeTime.seconds(info.st_ctimespec) > computed
    }

    /// `openat` with `O_NOFOLLOW`: the name is one component of a folder already open, so the
    /// last component is the only one a link could be.
    private func openChild(_ parent: Int32, _ name: String, _ depth: Int) -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        #if DEBUG
            if let openAt = hooks?.openAt { return openAt(parent, name, flags, depth) }
        #endif
        return openat(parent, name, flags)
    }

    private func opened() {
        #if DEBUG
            hooks?.opened()
        #endif
    }

    private func closed() {
        #if DEBUG
            hooks?.closed()
        #endif
    }

    private func didRead(_ path: String) {
        #if DEBUG
            hooks?.read(path)
        #endif
    }

    private static func isVolumeGone(_ error: Int32) -> Bool {
        error == EIO || error == ENXIO || error == EBADF || error == ENODEV
    }

    private static func rootFailure(_ error: Int32) -> WalkOutcome {
        switch error {
        case ENOENT: .gone
        case EMFILE, ENFILE: .retryLater
        case _ where isVolumeGone(error): .volumeGone
        default: .rootUnreadable(error)
        }
    }
}
