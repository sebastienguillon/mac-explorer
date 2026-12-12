import Foundation
import Synchronization

/// Atomic cancellation flag checked by directory walkers and subfolder scans.
nonisolated final class CancelFlag: Sendable {
    private let flag = Atomic<Bool>(false)

    init() {}

    var isSet: Bool { flag.load(ordering: .relaxed) }

    func set() { flag.store(true, ordering: .relaxed) }
}

/// Items excluded from a folder's computed size so tooltips explain partial totals clearly.
nonisolated struct Exclusions: Codable, Sendable, Equatable {
    var skippedRoots: [String] = []
    var unreadableFolders = 0
    var placeholderFolders = 0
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
        let index = skippedRoots.firstIndex { !$0.utf8.lexicographicallyPrecedes(path.utf8) } ?? skippedRoots.endIndex
        if index < skippedRoots.endIndex, skippedRoots[index] == path { return }
        skippedRoots.insert(path, at: index)
    }
}

/// Logical size of a folder subtree (data + resource forks, matching Finder's logical size).
nonisolated struct FolderSize: Codable, Sendable, Equatable {
    var logical: Int64 = 0
    var files = 0
    var folders = 0
    var exclusions = Exclusions()

    init(logical: Int64 = 0, files: Int = 0, folders: Int = 0, exclusions: Exclusions = Exclusions()) {
        self.logical = logical
        self.files = files
        self.folders = folders
        self.exclusions = exclusions
    }

    mutating func add(_ other: FolderSize) {
        let (sum, overflow) = logical.addingReportingOverflow(other.logical)
        logical = overflow ? Int64.max : sum
        files += other.files
        folders += other.folders
        if !other.exclusions.isEmpty { exclusions.merge(other.exclusions) }
    }
}

nonisolated enum SizeUnavailable: Sendable, Equatable {
    case notGranted(ProtectedLocations.Root)
    case protectedData(ProtectedLocations.Root)
    case unreadable(Int32)
    case tooLarge
}

nonisolated enum SizeState: Sendable, Equatable {
    case unknown
    case computing
    case ready(FolderSize, stale: Bool)
    case unavailable(SizeUnavailable)
}

nonisolated enum SizePriority: Int, Comparable, Sendable {
    case refresh, folder, nearby, visible

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

nonisolated struct SizeRequest: Sendable {
    let path: String
    let context: FolderIdentity
    let fileID: UInt64?
    let isVolumeRoot: Bool
    let isNetwork: Bool

    init(path: String, context: FolderIdentity, fileID: UInt64?, isVolumeRoot: Bool = false, isNetwork: Bool = false) {
        self.path = path
        self.context = context
        self.fileID = fileID
        self.isVolumeRoot = isVolumeRoot
        self.isNetwork = isNetwork
    }

    init(entry: FileEntry, context: FolderIdentity, isNetwork: Bool) {
        self.init(
            path: entry.path, context: context, fileID: entry.fileID, isVolumeRoot: entry.isVolume, isNetwork: isNetwork)
    }
}

#if DEBUG
    /// Optional walk tracer for tests verifying which directories a walk enters.
    nonisolated final class WalkTrace: Sendable {
        private let opened = Mutex<[String]>([])

        init() {}

        func record(_ path: String) {
            opened.withLock { $0.append(path) }
        }

        var paths: [String] { opened.withLock { $0 } }

        func paths(under prefix: String) -> [String] {
            let prefix = FolderPath.normalised(prefix)
            return paths.filter { FolderPath.isAtOrInside(FolderPath.normalised($0), prefix) }
        }
    }
#endif
