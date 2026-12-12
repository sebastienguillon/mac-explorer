import AppKit
import Foundation

/// Active observation handle for a folder's computed size. Cancels cleanly on deinit.
@MainActor final class SizeObservation {
    private weak var service: FolderSizeService?
    let path: String
    private let id: Int
    private var cancelled = false

    var priority: SizePriority {
        didSet {
            guard priority != oldValue, !cancelled else { return }
            service?.updatePriority(of: id, at: path, to: priority)
        }
    }

    var isActive: Bool {
        didSet {
            guard isActive != oldValue, !cancelled else { return }
            service?.updateActive(of: id, at: path, to: isActive)
        }
    }

    var state: SizeState {
        service?.state(of: path) ?? .unknown
    }

    init(service: FolderSizeService, path: String, id: Int, priority: SizePriority, isActive: Bool) {
        self.service = service
        self.path = path
        self.id = id
        self.priority = priority
        self.isActive = isActive
    }

    deinit {
        let service = self.service
        let path = self.path
        let id = self.id
        if !cancelled {
            Task { @MainActor in service?.removeObserver(id, at: path) }
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        service?.removeObserver(id, at: path)
    }

    func cancelNow() {
        cancel()
    }
}

/// Lean, session-only, in-memory folder size service.
///
/// Replaces multi-thousand-line persistent SQLite/FSEvents/DiskArbitration machinery with a
/// predictable bounded cache, strict `fileID` invalidation on replacement, background volume
/// capacity reads (never blocking `@MainActor` on network shares), and privacy-aware walks.
@MainActor final class FolderSizeService {
    private struct CachedEntry {
        let size: FolderSize
        let fileID: UInt64?
        let isVolumeRoot: Bool
        let contextPath: String
    }

    private struct Observer {
        var priority: SizePriority
        var isActive: Bool
        let onChange: @MainActor (SizeState) -> Void
    }

    private final class Row {
        let path: String
        var request: SizeRequest
        var state: SizeState = .unknown
        var observers: [Int: Observer] = [:]
        var activeGeneration: Int?
        var activeCancel: CancelFlag?

        init(path: String, request: SizeRequest) {
            self.path = path
            self.request = request
        }

        var isActive: Bool { observers.values.contains(where: \.isActive) }
        var highestPriority: SizePriority {
            observers.values.filter(\.isActive).map(\.priority).max() ?? .refresh
        }
    }

    private static let cacheLimit = 4096
    private static let maxLocalWorkers = 4
    private static let maxNetworkWorkers = 1

    let locations: ProtectedLocations
    let grants: PrivacyGrants
    #if DEBUG
        var trace: WalkTrace?
    #endif

    private var cache: [String: CachedEntry] = [:]
    private var rows: [String: Row] = [:]
    private var runningLocal = 0
    private var runningNetwork = 0
    private var nextObserverID = 0
    private var nextGeneration = 0
    private var batchDepth = 0
    private var needsScheduling = false
    private var grantsToken: Int?
    private var unmountObserver: NSObjectProtocol?

    private let workerQueue = DispatchQueue(
        label: "com.sebastienguillon.MacExplorer.sizes", qos: .utility, attributes: .concurrent)

    init(locations: ProtectedLocations = .current, grants: PrivacyGrants = .shared) {
        self.locations = locations
        self.grants = grants
        grantsToken = grants.onChange { [weak self] in
            self?.privacyGrantsChanged()
        }
        unmountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            let mount = FolderPath.normalised(FolderIdentity.fileSystemPath(url))
            MainActor.assumeIsolated { self?.volumeUnmounted(at: mount) }
        }
    }

    isolated deinit {
        if let grantsToken { grants.removeHandler(grantsToken) }
        if let unmountObserver { NSWorkspace.shared.notificationCenter.removeObserver(unmountObserver) }
        for row in rows.values { row.activeCancel?.set() }
    }

    // MARK: Public API

    func observe(
        _ request: SizeRequest, priority: SizePriority, isActive: Bool = true,
        onChange: @escaping @MainActor (SizeState) -> Void
    ) -> SizeObservation {
        let path = FolderPath.normalised(request.path)
        nextObserverID += 1
        let id = nextObserverID

        let row: Row
        var identityChanged = false
        if let existing = rows[path] {
            row = existing
            // Detect replacement, volume mount/unmount at path, or privacy context change.
            if existing.request.fileID != request.fileID
                || existing.request.isVolumeRoot != request.isVolumeRoot
                || existing.request.context.path != request.context.path
            {
                identityChanged = true
                existing.activeCancel?.set()
                existing.activeCancel = nil
                existing.activeGeneration = nil
                cache.removeValue(forKey: path)
            }
            row.request = request
        } else {
            row = Row(path: path, request: request)
            rows[path] = row
            identityChanged = true
        }

        row.observers[id] = Observer(priority: priority, isActive: isActive, onChange: onChange)
        if identityChanged || row.state == .unknown {
            evaluate(row)
        }
        schedule()
        return SizeObservation(service: self, path: path, id: id, priority: priority, isActive: isActive)
    }

    func performBatch(_ body: () -> Void) {
        batchDepth += 1
        body()
        batchDepth -= 1
        if batchDepth == 0, needsScheduling {
            needsScheduling = false
            schedule()
        }
    }

    func state(of path: String) -> SizeState {
        rows[FolderPath.normalised(path)]?.state ?? .unknown
    }

    var hasPendingWork: Bool {
        runningLocal > 0 || runningNetwork > 0
            || rows.values.contains { $0.isActive && ($0.state == .unknown || $0.state == .computing) }
    }

    /// Invalidates cached sizes for `path` and any ancestor folders above it so visible rows refresh.
    func invalidate(at rawPath: String) {
        let path = Self.canonicalised(rawPath)
        let affected = [path] + FolderPath.ancestors(of: path)
        performBatch {
            for target in affected {
                cache.removeValue(forKey: target)
                guard let row = rows[target] else { continue }
                row.activeCancel?.set()
                row.activeCancel = nil
                row.activeGeneration = nil
                if case .ready(let oldSize, _) = row.state {
                    setState(.ready(oldSize, stale: true), for: row)
                } else {
                    setState(.unknown, for: row)
                }
            }
            schedule()
        }
    }

    /// Invalidates cached sizes at or below `rawDirectory` (and ancestors above it).
    func invalidateSubtree(at rawDirectory: String) {
        let dir = Self.canonicalised(rawDirectory)
        let ancestors = FolderPath.ancestors(of: dir)
        performBatch {
            for key in Array(cache.keys) where FolderPath.isAtOrInside(key, dir) || ancestors.contains(key) {
                cache.removeValue(forKey: key)
            }
            for (path, row) in rows where FolderPath.isAtOrInside(path, dir) || ancestors.contains(path) {
                row.activeCancel?.set()
                row.activeCancel = nil
                row.activeGeneration = nil
                if case .ready(let oldSize, _) = row.state {
                    setState(.ready(oldSize, stale: true), for: row)
                } else {
                    setState(.unknown, for: row)
                }
            }
            schedule()
        }
    }

    private static func canonicalised(_ rawPath: String) -> String {
        let url = URL(fileURLWithPath: rawPath)
        if let canonical = FolderIdentity.canonicalPath(of: url) {
            return FolderPath.normalised(canonical)
        }
        // Item may have just been deleted: canonicalise its parent if possible.
        let parent = url.deletingLastPathComponent()
        if let canonicalParent = FolderIdentity.canonicalPath(of: parent) {
            return FolderPath.normalised(FolderPath.child(canonicalParent, url.lastPathComponent))
        }
        return FolderPath.normalised(rawPath)
    }

    func flush() {
        for row in rows.values { row.activeCancel?.set() }
    }

    // MARK: Observer Management

    fileprivate func updatePriority(of id: Int, at path: String, to priority: SizePriority) {
        guard let row = rows[path], row.observers[id] != nil else { return }
        row.observers[id]?.priority = priority
        schedule()
    }

    fileprivate func updateActive(of id: Int, at path: String, to isActive: Bool) {
        guard let row = rows[path], row.observers[id] != nil else { return }
        row.observers[id]?.isActive = isActive
        schedule()
    }

    fileprivate func removeObserver(_ id: Int, at path: String) {
        guard let row = rows[path] else { return }
        row.observers.removeValue(forKey: id)
        if row.observers.isEmpty {
            row.activeCancel?.set()
            rows.removeValue(forKey: path)
        }
    }

    // MARK: Evaluation & Scheduling

    private func evaluate(_ row: Row) {
        if let cached = cache[row.path],
            cached.isVolumeRoot == row.request.isVolumeRoot,
            cached.fileID == row.request.fileID,
            cached.contextPath == row.request.context.path
        {
            setState(.ready(cached.size, stale: false), for: row)
            return
        }
        cache.removeValue(forKey: row.path)

        if !row.request.isVolumeRoot {
            let policy = policy(for: row.request)
            if case .skip(let root) = policy.decision(forFolder: row.path) {
                let reason: SizeUnavailable =
                    (root.kind == .prompting || root.kind == .guarded) ? .notGranted(root) : .protectedData(root)
                setState(.unavailable(reason), for: row)
                return
            }
        }
        setState(.unknown, for: row)
    }

    private func schedule() {
        if batchDepth > 0 {
            needsScheduling = true
            return
        }

        let candidates = rows.values
            .filter { row in
                guard row.isActive, row.activeGeneration == nil else { return false }
                switch row.state {
                case .unknown: return true
                case .ready(_, let stale): return stale
                case .computing, .unavailable: return false
                }
            }
            .sorted { a, b in
                if a.highestPriority != b.highestPriority { return a.highestPriority > b.highestPriority }
                return a.path < b.path
            }

        for row in candidates {
            if row.request.isNetwork {
                guard runningNetwork < Self.maxNetworkWorkers else { continue }
                startWalk(for: row)
            } else {
                guard runningLocal < Self.maxLocalWorkers else { continue }
                startWalk(for: row)
            }
        }
    }

    private func startWalk(for row: Row) {
        nextGeneration += 1
        let generation = nextGeneration
        let cancel = CancelFlag()
        row.activeGeneration = generation
        row.activeCancel = cancel
        if row.state == .unknown {
            setState(.computing, for: row)
        }

        let isNetwork = row.request.isNetwork
        if isNetwork { runningNetwork += 1 } else { runningLocal += 1 }

        let request = row.request
        let path = row.path
        let policy = self.policy(for: request)
        #if DEBUG
            let trace: (any Sendable)? = self.trace
        #else
            let trace: (any Sendable)? = nil
        #endif

        workerQueue.async { [weak self] in
            let outcome: WalkOutcome
            if request.isVolumeRoot {
                outcome = Self.volumeUsedSize(at: path, fileID: request.fileID)
            } else {
                let limits: BulkWalker.Limits = isNetwork ? .network : .local
                outcome = BulkWalker.walk(root: path, policy: policy, cancel: cancel, limits: limits, trace: trace)
            }
            Task { @MainActor [weak self] in
                self?.finishWalk(path: path, generation: generation, isNetwork: isNetwork, request: request, outcome: outcome)
            }
        }
    }

    private func finishWalk(
        path: String, generation: Int, isNetwork: Bool, request: SizeRequest, outcome: WalkOutcome
    ) {
        if isNetwork { runningNetwork = max(0, runningNetwork - 1) } else { runningLocal = max(0, runningLocal - 1) }
        defer { schedule() }

        guard let row = rows[path], row.activeGeneration == generation else { return }
        row.activeGeneration = nil
        row.activeCancel = nil

        switch outcome {
        case .completed(let size, let walkedFileID):
            // Reject stale walk if the folder at `path` was replaced before or during the walk.
            if let expected = row.request.fileID, walkedFileID != 0, expected != walkedFileID {
                setState(.unknown, for: row)
                return
            }
            let effectiveFileID = walkedFileID != 0 ? walkedFileID : row.request.fileID
            storeInCache(
                path: path,
                entry: CachedEntry(
                    size: size, fileID: effectiveFileID, isVolumeRoot: request.isVolumeRoot,
                    contextPath: request.context.path))
            setState(.ready(size, stale: false), for: row)
        case .unavailable(let reason):
            setState(.unavailable(reason), for: row)
        case .gone:
            setState(.unknown, for: row)
        case .cancelled:
            if row.state == .computing { setState(.unknown, for: row) }
        }
    }

    /// Reads mounted volume used space off the main thread so network volumes never stall UI.
    private nonisolated static func volumeUsedSize(at path: String, fileID: UInt64?) -> WalkOutcome {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
            let total = values.volumeTotalCapacity,
            let available = values.volumeAvailableCapacity
        else {
            return .unavailable(.unreadable(EIO))
        }
        let used = max(0, Int64(total) - Int64(available))
        return .completed(size: FolderSize(logical: used), rootFileID: fileID ?? 0)
    }

    private func privacyGrantsChanged() {
        performBatch {
            for row in rows.values {
                switch row.state {
                case .unavailable(.notGranted(let root)):
                    if policy(for: row.request).decision(forFolder: root.path) == .enter {
                        cache.removeValue(forKey: row.path)
                        setState(.unknown, for: row)
                    }
                case .ready(let size, _):
                    if !size.exclusions.skippedRoots.isEmpty,
                        policy(for: row.request).entersAny(size.exclusions.skippedRoots)
                    {
                        cache.removeValue(forKey: row.path)
                        setState(.ready(size, stale: true), for: row)
                    }
                default:
                    break
                }
            }
            schedule()
        }
    }

    private func volumeUnmounted(at mount: String) {
        performBatch {
            for key in Array(cache.keys) where FolderPath.isAtOrInside(key, mount) {
                cache.removeValue(forKey: key)
            }
            for (path, row) in rows where FolderPath.isAtOrInside(path, mount) {
                row.activeCancel?.set()
                row.activeCancel = nil
                row.activeGeneration = nil
                setState(.unknown, for: row)
            }
        }
    }

    private func policy(for request: SizeRequest) -> PrivacyPolicy {
        PrivacyPolicy(locations: locations, context: request.context.path, grantedRoots: grants.grantedRoots)
    }

    private func storeInCache(path: String, entry: CachedEntry) {
        if cache.count >= Self.cacheLimit, cache[path] == nil {
            cache.removeAll(keepingCapacity: true)
        }
        cache[path] = entry
    }

    private func setState(_ newState: SizeState, for row: Row) {
        guard row.state != newState else { return }
        row.state = newState
        for observer in row.observers.values {
            observer.onChange(newState)
        }
    }
}
