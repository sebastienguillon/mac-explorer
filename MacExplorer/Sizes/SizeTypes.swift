import Foundation
import Synchronization

/// Tells background work to stop, from any thread. Walkers and the subfolder scanner check it
/// after every directory read, so a cancel takes effect within one read even in a huge folder.
nonisolated final class CancelFlag: Sendable {
    private let flag = Atomic<Bool>(false)

    init() {}

    var isSet: Bool { flag.load(ordering: .relaxed) }

    func set() { flag.store(true, ordering: .relaxed) }
}

/// What a folder's size leaves out, so the total is known to be a lower bound and the cell can
/// say why (a tooltip, never a mark on the number).
nonisolated struct Exclusions: Codable, Sendable, Equatable {
    /// Protected or guarded places skipped by the privacy policy: normalised, unique, sorted
    /// byte for byte.
    var skippedRoots: [String] = []
    /// Folders below the root that could not be opened (EACCES, EPERM).
    var unreadableFolders = 0
    /// Cloud placeholders (`SF_DATALESS`), never entered: entering one would download it.
    var placeholderFolders = 0
    /// Entries the kernel could not describe, listings cut short, the depth cap, names too long.
    var entryErrors = 0

    init() {}

    var isEmpty: Bool {
        skippedRoots.isEmpty && unreadableFolders == 0 && placeholderFolders == 0 && entryErrors == 0
    }

    mutating func merge(_ other: Exclusions) {
        for root in other.skippedRoots { addSkippedRoot(root) }
        unreadableFolders += other.unreadableFolders
        placeholderFolders += other.placeholderFolders
        entryErrors += other.entryErrors
    }

    mutating func addSkippedRoot(_ path: String) {
        // Sorted insertion keeps the list unique and in byte order without sorting it again.
        let index = skippedRoots.firstIndex { !$0.utf8.lexicographicallyPrecedes(path.utf8) } ?? skippedRoots.endIndex
        if index < skippedRoots.endIndex, skippedRoots[index] == path { return }
        skippedRoots.insert(path, at: index)
    }

    // Lenient: a field this build cannot read is left at its default, never a lost row.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        skippedRoots = (try? container.decodeIfPresent([String].self, forKey: .skippedRoots)) ?? []
        unreadableFolders = (try? container.decodeIfPresent(Int.self, forKey: .unreadableFolders)) ?? 0
        placeholderFolders = (try? container.decodeIfPresent(Int.self, forKey: .placeholderFolders)) ?? 0
        entryErrors = (try? container.decodeIfPresent(Int.self, forKey: .entryErrors)) ?? 0
    }
}

/// A folder's logical size, like Finder's: the data and resource forks of every file in its
/// subtree at their uncompressed, unsparse size, every hard link counted (so a folder is the
/// sum of its rows, and cached subtotals compose exactly), symbolic links at their own length.
nonisolated struct FolderSize: Codable, Sendable, Equatable {
    /// Σ of both fork lengths over the subtree (`BulkDirectoryReader.Entry.totalSize`, what
    /// `ATTR_FILE_TOTALSIZE` should give; see the reader for why it is not asked for).
    var logical: Int64 = 0
    /// Non-directory entries in the subtree.
    var files = 0
    /// Directories in the subtree, the root excluded.
    var folders = 0
    var exclusions = Exclusions()

    init(logical: Int64 = 0, files: Int = 0, folders: Int = 0, exclusions: Exclusions = Exclusions()) {
        self.logical = logical
        self.files = files
        self.folders = folders
        self.exclusions = exclusions
    }

    /// Adds a subfolder's total (its own row or a cached one).
    mutating func add(_ other: FolderSize) {
        logical += other.logical
        files += other.files
        folders += other.folders
        if !other.exclusions.isEmpty { exclusions.merge(other.exclusions) }
    }
}

/// Why a size is not shown ("--" with a tooltip).
nonisolated enum SizeUnavailable: Sendable, Equatable {
    /// A prompting or guarded place the user has not opened in this session, and nothing cached.
    case notGranted(ProtectedLocations.Root)
    /// Other apps' data or a Full Disk Access place: never walked.
    case protectedData(ProtectedLocations.Root)
    /// The row itself cannot be read (EACCES, EPERM…).
    case unreadable(Int32)
    /// A walk on a network volume passed its cap (120 s or 500,000 entries).
    case tooLarge
}

/// What a size row shows.
nonisolated enum SizeState: Sendable, Equatable {
    /// Nothing known and nothing running: "--".
    case unknown
    /// The first walk is running and nothing is cached: "--".
    case computing
    /// A value. `stale` while it is dirty, being computed again or waiting for the history of
    /// changes to be replayed: shown the same way (Finder keeps the previous value too).
    case ready(FolderSize, stale: Bool)
    case unavailable(SizeUnavailable)
}

/// Which work runs first. `grace` is a walk nobody observes any more, kept running a little
/// in case the user comes back (§4.7).
nonisolated enum SizePriority: Int, Comparable, Sendable {
    case grace, refresh, folder, nearby, visible

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// A folder (or package) whose size is wanted.
nonisolated struct SizeRequest: Sendable {
    /// `FileEntry.path`: absolute, canonical, root-aware ("/Users", never "//Users").
    let path: String
    /// The folder shown (its listing succeeded): the privacy policy's context.
    let context: FolderIdentity
    /// `FileEntry.fileID`, to check a cached row still belongs to this folder.
    let fileID: UInt64?
    /// `FileEntry.isVolume`: a mount point shows the volume's used capacity and is never walked.
    let isVolumeRoot: Bool
    /// The context's volume is not local (the network rules of Q6 apply).
    let isNetwork: Bool

    init(path: String, context: FolderIdentity, fileID: UInt64?, isVolumeRoot: Bool = false, isNetwork: Bool = false) {
        self.path = path
        self.context = context
        self.fileID = fileID
        self.isVolumeRoot = isVolumeRoot
        self.isNetwork = isNetwork
    }

    /// A row of `context`'s listing.
    init(entry: FileEntry, context: FolderIdentity, isNetwork: Bool) {
        self.init(
            path: entry.path, context: context, fileID: entry.fileID, isVolumeRoot: entry.isVolume, isNetwork: isNetwork)
    }
}

/// The changes FSEvents delivered under a walk while it ran (§4.6 "Taint"): a row the walk saves
/// at or above one of them, or below a place where anything may have changed unseen, may or may
/// not count it, so it is saved dirty.
///
/// Kept as two sets rather than a list of events: a build delivers the same folders again and
/// again, and every row the walk saves (its root and each checkpoint, thousands for a big tree)
/// is checked against them. A lookup per level of the row's path instead of a pass over every
/// event [review: 2,000 checkpoints × 10,000 events took 1.1 s on the main thread at -O].
nonisolated struct WalkTaint: Sendable {
    /// Each changed folder and every folder above it, up to "/".
    private var reached: Set<String> = []
    /// Folders below which anything may have changed unseen (`mustScanSubDirs`).
    private var below: Set<String> = []

    init() {}

    var isEmpty: Bool { reached.isEmpty }

    /// A change in `path` (normalised); `recursive`: anything below it may have changed too.
    mutating func add(_ path: String, recursive: Bool) {
        if recursive { below.insert(path) }
        // The folders above a path already reached were reached with it.
        var next: String? = path
        while let current = next, reached.insert(current).inserted {
            next = FolderPath.parent(of: current)
        }
    }

    /// Whether a row at `path` may or may not count a change: a change at or below it, or a
    /// place at or above it where anything may have changed.
    func taints(_ path: String) -> Bool {
        if reached.contains(path) { return true }
        guard !below.isEmpty else { return false }
        return below.contains(path) || FolderPath.ancestors(of: path).contains(where: below.contains)
    }
}

/// A file-system timestamp as seconds since 2001, the reference of the cached rows' `computed`
/// (`Date.timeIntervalSinceReferenceDate`): both come from the same system clock.
nonisolated enum ChangeTime {
    static func seconds(_ time: timespec) -> Double {
        Double(time.tv_sec) - Date.timeIntervalBetween1970AndReferenceDate + Double(time.tv_nsec) / 1_000_000_000
    }
}

/// Every directory the walker opens, in order (scripted runs and tests check what a walk went
/// into, and above all what it did not).
nonisolated final class WalkTrace: Sendable {
    private let opened = Mutex<[String]>([])

    init() {}

    func record(_ path: String) {
        opened.withLock { $0.append(path) }
    }

    var paths: [String] { opened.withLock { $0 } }

    /// The opened directories at or below `prefix`.
    func paths(under prefix: String) -> [String] {
        let prefix = FolderPath.normalised(prefix)
        return paths.filter { FolderPath.isAtOrInside(FolderPath.normalised($0), prefix) }
    }
}

/// Elapsed time on one monotonic clock; a manual clock in tests. A protocol rather than
/// `any Clock<Duration>`, whose instants cannot be subtracted [measured:
/// `critique-feasibility-integration/iso/clock.swift`].
nonisolated protocol SizeClock: Sendable {
    /// Time since the clock started.
    var now: Duration { get }
    func sleep(for duration: Duration) async throws
}

nonisolated struct SystemSizeClock: SizeClock {
    private let start = ContinuousClock.now

    init() {}

    var now: Duration { ContinuousClock.now - start }

    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}
