import Darwin
import Foundation
import os

/// Folder sizes for the list ("Calculate all sizes"): computed in the background, cached,
/// kept current from file-system events, and never at the cost of a privacy prompt.
///
/// It sizes only what is observed: a list row observes its folder while it is shown. Two
/// windows showing the same folder share one walk. What it never does:
/// - enter a privacy-protected place, or `~/Library`, the user has not opened in this session
///   (`PrivacyPolicy`, decided on the path before anything is opened);
/// - watch more than what is on screen and being walked (one FSEvents stream per volume over
///   the observed rows), or recompute anything for a window nobody can see;
/// - recompute a folder that keeps changing more than once every few minutes (per-row backoff);
/// - write a setting: sizes are values, never choices.
///
/// The rows' totals are kept in two caches (§4.5): a file for big trees on volumes with event
/// history, and the session's memory for the rest. A cached total is trusted only after the
/// history of events since it was last watched has been replayed (`checked_id`), and a total a
/// walk composed from cached ones is known only as far as they are: it is saved with the oldest
/// of their checked IDs, so a change in them found later still makes it dirty.
@MainActor final class FolderSizeService {
    nonisolated struct Limits: Sendable {
        /// Concurrent walks: on the startup disk, per other local volume, per network server
        /// [measured: 1 → 20.2 s, 2 → 12.0, 4 → 9.5, 8 → 8.6 for 34 subtrees].
        var bootWalks = 4
        var localWalks = 2
        var networkWalks = 1
        /// How long a walk nobody observes any more keeps running (Back, Forward, reloads).
        var grace: Duration = .seconds(10)
        /// A dirty row is recomputed once quiet this long (5 s after walks over 1 s), or 30 s
        /// after it first became dirty.
        var quiet: Duration = .seconds(2)
        var quietAfterLongWalk: Duration = .seconds(5)
        var longWalkMilliseconds = 1000
        var maximumWait: Duration = .seconds(30)
        /// Backoff of rows that keep changing: 10 s, doubling, at most 10 min.
        var backoffStart: Duration = .seconds(10)
        var backoffCap: Duration = .seconds(600)
        /// A walk over 10 s with nothing cached to compose from runs at most once a minute
        /// (or every 3 × its length) per folder.
        var coldWalkMilliseconds = 10_000
        var coldWalkInterval: Duration = .seconds(60)
        /// Changes of what is watched are gathered this long before the stream is made again.
        var coverDebounce: Duration = .seconds(1)
        /// Further behind than this (about 30 s of replay), rows are computed again instead.
        var replayCap: UInt64 = 500_000_000
        var retryDelays: [Duration] = [.seconds(5), .seconds(10), .seconds(20), .seconds(60)]
        var checkpointFiles = 1000
        /// Rows cheaper than this (both) stay in memory: they recompute in no time.
        var persistMilliseconds = 100
        var persistFiles = 1000
        var cacheCap = 50_000
        var evictAbove = 55_000
        var lastUsedBatch: Duration = .seconds(10)
        /// Network rows (memory only) expire after 10 min: FSEvents does not see other
        /// computers' changes.
        var networkRowLifetime: TimeInterval = 600
        var networkMaxEntries = 500_000
        var networkMaxDuration: Duration = .seconds(120)
        var maxDepth = 256
        /// A volume whose unmount was approved is held (nothing starts there) while it is
        /// checked every half second; still mounted after this, its unmount failed or was
        /// refused, and its walks start again.
        var ejectHold: Duration = .seconds(5)
        var ejectCheckInterval: Duration = .milliseconds(500)
        /// A cache over its cap at launch is evicted this long after the service starts, not
        /// before the first window shows.
        var startEvictionDelay: Duration = .seconds(10)
        /// Rows a stream stops watching are recorded as watched until this long before: a folder
        /// above them moved just before the stream was replaced may not have been reported yet
        /// (the stream's latency is 1 s), and is then looked for when they come back
        /// (`probeMovesAbove`).
        var watchedMargin: TimeInterval = 10

        static let `default` = Limits()
    }

    /// The file cache (or an in-memory one when it cannot be used).
    let cache: any SizeCacheStore
    /// The session's rows that must not or need not be written down.
    let volatileCache: any SizeCacheStore
    let locations: ProtectedLocations
    let limits: Limits
    /// Scripted runs and tests: every directory walks open.
    var trace: WalkTrace?
    /// The device mounted at a volume's root path now, nil when none answers (it is gone). Off
    /// the main thread: a server that stopped answering must not hang the app. Tests replace it.
    var mountedDevice: @Sendable (String) -> dev_t? = { path in
        var info = stat()
        return stat(path, &info) == 0 ? info.st_dev : nil
    }
    /// (Step-2 review round 2) The file system of a volume's root, as `statfs` names it ("apfs",
    /// "hfs", …): whether a rename sets the moved folder's change time (`probeMovesAbove`).
    /// Tests replace it.
    var fileSystemType: (String) -> String? = { path in
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        return withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
    /// Low Power Mode or a serious thermal state: only visible rows start.
    var isEnergyConstrained: () -> Bool = {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    private let feed: any ChangeFeed
    private let walker: any DirectoryWalker
    private let ejectGuard: (any VolumeEjectGuarding)?
    private let grants: PrivacyGrants
    private let clock: any SizeClock
    private let rowChecks: RowCheckQueue
    /// Walks block in system calls and set their thread's I/O policy: Dispatch threads, never
    /// Swift's cooperative pool.
    private let walkQueue = DispatchQueue(label: "mx.sizes", attributes: .concurrent)

    private var rows: [String: Row] = [:]
    private var jobs: [Int: Job] = [:]
    private var volumes: [String: VolumeState] = [:]
    /// Folders that refused this process with EPERM (the table did not know them): this
    /// session only.
    private var negatives: Set<String> = []
    private var nextObserverID = 0
    private var nextJobID = 0
    private var scheduledWake: Duration?
    private var pendingBumps: [String: Set<String>] = [:]
    private var bumpDue: Duration?
    private var pendingCapacityReads = 0
    /// A cache found over its cap at launch is evicted then (`tick`).
    private var evictionDue: Duration?
    /// Inside `performBatch`: scheduling waits for its end.
    private var batchDepth = 0
    private var needsScheduling = false

    init(
        cache: any SizeCacheStore, volatileCache: any SizeCacheStore, feed: any ChangeFeed,
        walker: any DirectoryWalker = BulkWalker(),
        ejectGuard: (any VolumeEjectGuarding)? = DiskArbitrationEjectGuard(),
        locations: ProtectedLocations = .current, grants: PrivacyGrants = .shared,
        clock: any SizeClock = SystemSizeClock(), limits: Limits = .default, rowChecks: RowCheckQueue = RowCheckQueue()
    ) {
        self.cache = cache
        self.volatileCache = volatileCache
        self.feed = feed
        self.walker = walker
        self.ejectGuard = ejectGuard
        self.locations = locations
        self.grants = grants
        self.clock = clock
        self.limits = limits
        self.rowChecks = rowChecks
        feed.onEvents = { [weak self] volume, events in self?.receive(volume, events) }
        grants.onChange { [weak self] in self?.grantsChanged() }
        ejectGuard?.setVolumeGoneHandler { [weak self] path in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.volumeGoing(path) }
            }
        }
        // Not here: the service is made as the app launches, before its first window.
        if cache.rowCount > limits.cacheCap {
            let due = clock.now + limits.startEvictionDelay
            evictionDue = due
            wake(at: due)
        }
    }

    // MARK: Observing

    /// Keeps `request.path`'s size current while the observation lives. `onChange` gets every
    /// new state. Any folder path: expanding folders in place later just observes more paths.
    ///
    /// `isActive` false: the observer's window cannot be seen now, so nothing starts for it until
    /// it can (a list made in a hidden window must not start walks the moment it is filled).
    func observe(
        _ request: SizeRequest, priority: SizePriority, isActive: Bool = true,
        onChange: @escaping @MainActor (SizeState) -> Void
    ) -> SizeObservation {
        let path = FolderPath.normalised(request.path)
        nextObserverID += 1
        let id = nextObserverID
        let row: Row
        let isNew: Bool
        if let existing = rows[path] {
            row = existing
            isNew = false
        } else {
            row = Row(path: path, request: request)
            rows[path] = row
            isNew = true
        }
        row.request = request
        row.observers[id] = Observer(priority: priority, isActive: isActive, onChange: onChange)
        if let job = row.jobID.flatMap({ jobs[$0] }) {
            // Back within the grace period: the walk goes on for this observer.
            job.graceUntil = nil
            if !job.isRecompute { job.priority = row.priority }
        }
        // A row left at "--" when its volume's state was dropped (the volume went away, perhaps
        // to come back) is decided again for its new observer.
        if isNew || (row.jobID == nil && row.state == .unknown && volumes[row.volume] == nil) { evaluate(row) }
        coverChanged(row.volume, at: path)
        schedule()
        planWake(for: row)
        return SizeObservation(service: self, path: path, id: id, priority: priority, isActive: isActive)
    }

    /// Runs `body`, in which many observations start or end together (a listing's rows shown,
    /// left or changed), and decides what to start once at the end. Each observation alone would
    /// look at every waiting walk: a folder of 10,000 subfolders would cost 10,000² steps on the
    /// main thread, when it is opened and again when it is left.
    func performBatch(_ body: () -> Void) {
        batchDepth += 1
        body()
        batchDepth -= 1
        guard batchDepth == 0, needsScheduling else { return }
        needsScheduling = false
        schedule()
    }

    func state(of path: String) -> SizeState {
        rows[FolderPath.normalised(path)]?.state ?? .unknown
    }

    /// Scripts: an observed row is dirty (its quiet period included), being computed, queued,
    /// or waiting for the history of events to be replayed.
    var hasPendingWork: Bool {
        if pendingCapacityReads > 0 { return true }
        var pendingVolumes: Set<String> = []
        for volume in volumes.values where volume.coverDue != nil || !volume.replaying.isEmpty {
            pendingVolumes.insert(volume.key)
        }
        for row in rows.values where row.isActive {
            if row.jobID != nil || row.awaitingReplay || (row.dirty && row.walkable) { return true }
            if pendingVolumes.contains(row.volume) && row.walkable { return true }
        }
        return false
    }

    /// Scripts and tests: walks running now (cancelled ones included until they end).
    var runningWalkCount: Int { jobs.values.filter(\.isRunning).count }

    /// Scripts (`sizes wait` after `touch`): whether an event at `directory` with an ID above
    /// `id` has been mapped.
    func hasProcessedEvent(at directory: String, after id: UInt64) -> Bool {
        let directory = FolderPath.normalised(directory)
        return volumes.values.contains { ($0.recentEvents[directory] ?? 0) > id }
    }

    /// At quit: how far each watched folder was watched, and the pending last-used dates. A
    /// folder whose history is still being replayed records nothing: how far the replay got is
    /// unknown, so the next session replays it again from its own checked IDs.
    func flush() {
        flushBumps()
        // (Step-2 review round 3) A folder above watched rows found moved just now drops them
        // before they are recorded as watched (rule 6a).
        feed.deliverPendingMoves()
        for volume in volumes.values {
            guard let last = volume.lastProcessed else { continue }
            for (path, watch) in volume.watched where watch.historyDone {
                setChecked(volume, path, through: last, watchedFrom: watch.from)
            }
        }
    }

    // MARK: Observations (called by SizeObservation)

    fileprivate func observationChanged(path: String, id: Int, priority: SizePriority, isActive: Bool) {
        guard let row = rows[path], row.observers[id] != nil else { return }
        row.observers[id]?.priority = priority
        row.observers[id]?.isActive = isActive
        if let job = row.jobID.flatMap({ jobs[$0] }), !job.isRecompute, job.graceUntil == nil {
            job.priority = row.priority
        }
        // A window seen again: what came due for this row while it was hidden is scheduled now
        // (only this row: a window's rows change one by one, and each must stay cheap).
        if row.jobID == nil, row.isActive, !row.awaitingReplay, row.walkable, let due = due(row), due <= clock.now {
            enqueue(row, priority: .refresh, isRecompute: true)
        }
        schedule()
        planWake(for: row)
    }

    fileprivate func observationEnded(path: String, id: Int, immediately: Bool) {
        guard let row = rows[path], row.observers.removeValue(forKey: id) != nil else { return }
        if row.observers.isEmpty {
            if let job = row.jobID.flatMap({ jobs[$0] }) {
                if !job.isRunning {
                    jobs[job.id] = nil
                    row.jobID = nil
                } else if immediately {
                    job.cancel.set()
                } else {
                    // Kept a little: the user may come back (Back, a reload during a build).
                    job.graceUntil = clock.now + limits.grace
                    job.priority = .grace
                }
            }
            if row.jobID == nil { rows[path] = nil }
            coverChanged(row.volume, at: path)
        } else if let job = row.jobID.flatMap({ jobs[$0] }), !job.isRecompute {
            job.priority = row.priority
        }
        schedule()
        planWake(for: row)
    }

    // MARK: Deciding what a row shows

    /// A row's first state: its privacy decision, then the cache, else a walk.
    private func evaluate(_ row: Row) {
        let request = row.request
        if request.isVolumeRoot { return readCapacity(row) }
        let volume = volumeState(for: request)
        let policy = policy(for: request)
        // The row itself: decided on its path before anything is read (§4.4).
        if case .skip(let root) = policy.decision(forFolder: row.path) {
            row.walkable = false
            switch root.kind {
            case .prompting, .guarded:
                if let cached = lookup(row) {
                    set(row, .ready(cached.size, stale: true))
                } else {
                    set(row, .unavailable(.notGranted(root)))
                }
            case .appData, .silent:
                set(row, .unavailable(.protectedData(root)))
            }
            return
        }
        if negatives.contains(row.path) {
            row.walkable = false
            set(row, .unavailable(.unreadable(EPERM)))
            return
        }
        row.walkable = true
        guard let cached = lookup(row) else {
            set(row, row.isActive ? .computing : .unknown)
            enqueue(row, priority: row.priority, isRecompute: false)
            return
        }
        bump(volume: row.volume, path: row.path)
        row.walkMilliseconds = cached.walkMilliseconds
        var dirty = cached.dirty
        // A total that left out a place the user has opened since is out of date.
        if policy.entersAny(cached.size.exclusions.skippedRoots) {
            dirty = true
        }
        // Trusted once the changes since it was checked are known (the subtree's oldest checked
        // ID, so the replay also brings the checkpoints below it up to date).
        switch oldestChecked(volume.key, row.path).map({ volume.history(of: row.path, after: $0) }) ?? .known {
        case .known:
            break
        case .replaying:
            // The stream is replaying them now: trusted at its HistoryDone.
            row.awaitingReplay = true
        case .unknown:
            if volume.persistent {
                row.awaitingReplay = true
                volume.needsReplay.insert(row.path)
            } else {
                // No history to replay here: what changed while it was not watched is unknown.
                dirty = true
            }
        }
        // Due now: it changed while nobody looked.
        if dirty { makeDueNow(row, at: clock.now) }
        set(row, .ready(cached.size, stale: dirty || row.awaitingReplay))
    }

    /// A protected place was opened in a window (or refused it): the observed rows are decided
    /// again without waiting to be observed anew. A row shown "--" for want of the grant is
    /// sized, one shown from the cache is sized again, and a total that left the place out is
    /// due at once, as when it is first observed (`evaluate`). A row being walked keeps its walk.
    private func grantsChanged() {
        var volumesChanged: Set<String> = []
        for row in Array(rows.values) where !row.request.isVolumeRoot && !row.observers.isEmpty && row.jobID == nil {
            let policy = policy(for: row.request)
            if (policy.decision(forFolder: row.path) == .enter) != row.walkable {
                // A row no longer walked is not watched either: no replay will come for it.
                row.awaitingReplay = false
                evaluate(row)
                volumesChanged.insert(row.volume)
            } else if row.walkable, !row.dirty, case .ready(let size, _) = row.state,
                policy.entersAny(size.exclusions.skippedRoots)
            {
                makeDueNow(row, at: clock.now)
                set(row, .ready(size, stale: true))
            }
        }
        for volume in volumesChanged { coverChanged(volume) }
        schedule()
        planWake()
    }

    /// A cached row for `row`, checked: a different file ID means another folder now stands
    /// there (its subtree is dropped); a network row expires after 10 minutes.
    private func lookup(_ row: Row) -> CachedSize? {
        guard let cached = cachedRow(row.volume, row.path) else { return nil }
        if let expected = row.request.fileID, let fileID = cached.fileID, expected != fileID {
            if let volume = volumes[row.volume] { forget(volume, subtreeOf: row.path, includingRoot: true, redo: false) }
            return nil
        }
        if row.request.isNetwork, Date().timeIntervalSinceReferenceDate - cached.computed > limits.networkRowLifetime {
            if let volume = volumes[row.volume] { forget(volume, subtreeOf: row.path, includingRoot: true, redo: false) }
            return nil
        }
        return cached
    }

    private func cachedRow(_ volume: String, _ path: String) -> CachedSize? {
        volatileCache.row(volume: volume, path: path) ?? cache.row(volume: volume, path: path)
    }

    /// A volume root shows the volume's used capacity: never walked, never cached.
    private func readCapacity(_ row: Row) {
        pendingCapacityReads += 1
        set(row, .computing)
        let url = URL(fileURLWithPath: row.path, isDirectory: true)
        let path = row.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
            var used: Int64?
            if let total = values?.volumeTotalCapacity, let available = values?.volumeAvailableCapacity {
                used = Int64(total) - Int64(available)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingCapacityReads -= 1
                    guard let row = self.rows[path] else { return }
                    self.set(row, used.map { .ready(FolderSize(logical: $0), stale: false) } ?? .unknown)
                }
            }
        }
    }

    private func policy(for request: SizeRequest) -> PrivacyPolicy {
        PrivacyPolicy(locations: locations, context: request.context.path, grantedRoots: grants.grantedRoots)
    }

    private func set(_ row: Row, _ state: SizeState) {
        guard row.state != state else { return }
        row.state = state
        for observer in row.observers.values { observer.onChange(state) }
    }

    // MARK: Volumes

    /// The volume's state, made the first time one of its folders is observed: its event
    /// database is compared with the one its cached rows were computed under (a different one,
    /// or none, drops them), and its cached paths are loaded into the index.
    private func volumeState(for request: SizeRequest) -> VolumeState {
        let key = request.context.key.volume
        if let volume = volumes[key] { return volume }
        var info = stat()
        let device: dev_t? = stat(request.context.volumeRootPath, &info) == 0 ? info.st_dev : nil
        let uuid = device.flatMap { feed.historyUUID(forDevice: $0) }
        // (Step-2 review round 2) Not FAT or exFAT either, even with an event history (a disk
        // mounted the usual way may keep one): such a disk is also written by computers that
        // keep none, and a rename there changes neither its inode nor its times [measured], so
        // nothing would tell a total written down here from a stale one when it comes back.
        let persistent = uuid != nil && !request.isNetwork && request.context.supportsPersistentIDs
        if let stored = cache.volumeUUID(key), stored != uuid || uuid == nil {
            cache.dropVolume(key)
        }
        if !persistent { cache.dropVolume(key) }
        cache.setVolumeUUID(key, persistent ? uuid : nil)
        // The same rule for the session's rows, which are older than this state when the volume
        // went away and came back. `dropStates` drops them and nothing saves rows for a volume
        // whose state was dropped (`isCurrent`), so none should be left; a row that was would be
        // indexed, offered to walks and composed under another event database, or none.
        if let stored = volatileCache.volumeUUID(key), stored != uuid || uuid == nil {
            volatileCache.dropVolume(key)
        }
        volatileCache.setVolumeUUID(key, uuid)
        let volume = VolumeState(
            key: key, rootPath: FolderPath.normalised(request.context.volumeRootPath),
            mountPath: request.context.volumeRootPath, device: device, persistent: persistent,
            isNetwork: request.isNetwork, locations: locations)
        volume.renameSetsChangeTime = fileSystemType(request.context.volumeRootPath) == "apfs"
        // Rows an earlier build wrote with a name from inside a protected place (§4.5 rule 2) are
        // deleted, not used: this build keeps them in memory only.
        var leaking = Set(cache.skippedRoots(volume: key).filter { $0.value.contains(where: isStrictlyInsideProtected) }.keys)
        for path in cache.paths(volume: key) {
            if leaking.contains(path) || isStrictlyInsideProtected(path) {
                leaking.insert(path)
            } else {
                volume.index(path, volatile: false)
            }
        }
        cache.delete(volume: key, paths: Array(leaking))
        for path in volatileCache.paths(volume: key) { volume.index(path, volatile: true) }
        volumes[key] = volume
        return volume
    }

    private func isCovered(_ path: String, in volume: VolumeState) -> Bool {
        volume.coverRoots.holds(path)
    }

    /// Through which event ID the changes in `path`'s subtree are known, for a cached total
    /// checked through `checked`: on through the last event mapped while the stream has watched
    /// it without a break since then, with its history replayed. Otherwise `checked` (the
    /// replay due when its folder is next watched brings the rest), or nil on a volume without
    /// history, where what changed while nobody watched can never be known.
    private func knownThrough(_ path: String, checked: UInt64, in volume: VolumeState) -> UInt64? {
        if volume.history(of: path, after: checked) == .known { return max(checked, volume.lastProcessed ?? checked) }
        return volume.persistent ? checked : nil
    }

    private func setChecked(_ volume: VolumeState, _ path: String, through last: UInt64, watchedFrom: UInt64) {
        let time = Date().timeIntervalSinceReferenceDate - limits.watchedMargin
        cache.setChecked(volume: volume.key, at: path, through: last, watchedFrom: watchedFrom, time: time)
        volatileCache.setChecked(volume: volume.key, at: path, through: last, watchedFrom: watchedFrom, time: time)
    }

    private func oldestChecked(_ volume: String, _ path: String) -> UInt64? {
        let values = [
            cache.oldestChecked(volume: volume, under: path), volatileCache.oldestChecked(volume: volume, under: path),
        ].compactMap { $0 }
        return values.min()
    }

    /// The volume's unmount was approved, or its disk disappeared: its walks stop (keeping what
    /// they finished) and nothing starts there, but what is known of it stays until it is really
    /// gone. DiskArbitration asks before it tries: the unmount may still fail (a file open on the
    /// volume, another app refusing), and the volume then stays, shown in its windows with its
    /// sizes. Forgetting it here left those rows at "--" for good.
    private func volumeGoing(_ mountPath: String) {
        let path = FolderPath.normalised(mountPath)
        for volume in volumes.values where volume.rootPath == path {
            volume.goingUntil = clock.now + limits.ejectHold
            for job in jobs.values where job.isRunning && job.volume == volume.key { job.cancel.set() }
            checkGoing(volume)
        }
    }

    /// Looks, off the main thread, at what is mounted at the held volume's root now.
    private func checkGoing(_ volume: VolumeState) {
        guard volume.goingUntil != nil, !volume.goingCheckRunning else { return }
        volume.goingCheckRunning = true
        volume.goingCheckDue = nil
        let root = volume.mountPath
        let probe = mountedDevice
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let device = probe(root)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.goingChecked(volume, device) }
            }
        }
    }

    /// Unmounted (nothing there, or another device): forgotten. Still mounted once the hold is
    /// over: the unmount failed or was refused, and the walks it stopped start again.
    private func goingChecked(_ volume: VolumeState, _ device: dev_t?) {
        volume.goingCheckRunning = false
        guard volumes[volume.key] === volume, let until = volume.goingUntil else { return }
        if device == nil || device != volume.device {
            dropStates(of: volume)
        } else if clock.now >= until {
            volume.goingUntil = nil
            WalkRegistry.shared.volumeSettled(volume.rootPath)
        } else {
            let due = clock.now + limits.ejectCheckInterval
            volume.goingCheckDue = due
            wake(at: due)
            return
        }
        schedule()
        planWake()
    }

    /// The volume is gone: what was known of it is forgotten. Walks still running on it are
    /// stopped, and save nothing when they end (`isCurrent`).
    private func dropStates(of volume: VolumeState) {
        // A volume mounted there next is walked as any other.
        WalkRegistry.shared.volumeSettled(volume.rootPath)
        feed.watch(volume: volume.key, paths: [], exclusions: [], since: nil)
        feed.watchMoves(volume: volume.key, folders: [])
        volatileCache.dropVolume(volume.key)
        volumes[volume.key] = nil
        for row in rows.values where row.volume == volume.key {
            if let job = row.jobID.flatMap({ jobs[$0] }) {
                job.cancel.set()
                // One still waiting for a slot would walk a volume that is gone, or another one
                // mounted in its place.
                if !job.isRunning {
                    jobs[job.id] = nil
                    row.jobID = nil
                }
            }
            row.dirty = false
            row.awaitingReplay = false
            set(row, .unknown)
        }
    }

    // MARK: Jobs

    private func enqueue(_ row: Row, priority: SizePriority, isRecompute: Bool) {
        guard row.jobID == nil else { return }
        nextJobID += 1
        let slot = Self.slot(for: row.request, limits: limits)
        let job = Job(
            id: nextJobID, path: row.path, volume: row.volume, slot: slot.name, limit: slot.limit, priority: priority,
            isNetwork: row.request.isNetwork, isRecompute: isRecompute)
        jobs[job.id] = job
        row.jobID = job.id
    }

    /// Walks run per volume class: 4 on the startup disk, 2 on another local volume, 1 per
    /// network server.
    private static func slot(for request: SizeRequest, limits: Limits) -> (name: String, limit: Int) {
        let volume = request.context.key.volume
        if request.isNetwork {
            let server = volume.hasPrefix("net:") ? URL(string: String(volume.dropFirst(4)))?.host : nil
            return ("server:" + (server ?? volume), limits.networkWalks)
        }
        if volume == "boot" { return ("boot", limits.bootWalks) }
        return ("volume:" + volume, limits.localWalks)
    }

    /// Starts what may start, by priority then age. A walk nobody observes gives its place to
    /// one somebody waits for.
    ///
    /// Called after every observation and walk, so one pass over the jobs: walks per slot and the
    /// grace walks that could give way are counted once, and nothing is sorted when every slot
    /// a job waits for is full without a grace walk to stop.
    private func schedule() {
        if batchDepth > 0 {
            needsScheduling = true
            return
        }
        var running: [String: Int] = [:]
        var victims: [String: [Job]] = [:]
        var waiting: [Job] = []
        for job in jobs.values {
            guard job.isRunning else {
                waiting.append(job)
                continue
            }
            running[job.slot, default: 0] += 1
            if job.graceUntil != nil, !job.cancel.isSet { victims[job.slot, default: []].append(job) }
        }
        guard !waiting.isEmpty else { return }
        if waiting.allSatisfy({ running[$0.slot, default: 0] >= $0.limit && victims[$0.slot] == nil }) { return }
        waiting.sort { $0.priority != $1.priority ? $0.priority > $1.priority : $0.id < $1.id }
        let constrained = isEnergyConstrained()
        let now = clock.now
        for job in waiting {
            guard let row = rows[job.path], row.jobID == job.id else {
                jobs[job.id] = nil
                continue
            }
            // Nothing starts for a window nobody can see, nor before the history is replayed, nor
            // on a volume being unmounted.
            guard row.isActive, !row.awaitingReplay, volumes[job.volume]?.goingUntil == nil else { continue }
            if let retry = row.retryAt, retry > now { continue }
            if (job.isNetwork || constrained) && row.priority < .visible { continue }
            if running[job.slot, default: 0] < job.limit {
                start(job, row)
                running[job.slot, default: 0] += 1
            } else if job.priority > .grace, let victim = victims[job.slot]?.popLast() {
                // It stops at its next directory read; this job starts when it ends.
                victim.cancel.set()
                if victims[job.slot]?.isEmpty == true { victims[job.slot] = nil }
            }
        }
    }

    private func start(_ job: Job, _ row: Row) {
        let request = row.request
        job.isRunning = true
        row.lastWalkStart = clock.now
        row.retryAt = nil
        if job.isRecompute {
            // Calm before it: no change in the quiet window before the walk (needed for the
            // backoff to reset, see `dirtied`).
            job.calmBefore = row.lastEvent.map { clock.now - $0 >= quietPeriod(row) } ?? true
            row.dirty = false
            row.firstDirty = nil
            row.lastEvent = nil
        }
        if row.state == .unknown { set(row, .computing) }
        let walkPolicy = policy(for: request)
        job.policy = walkPolicy
        job.startEventID = feed.currentEventID
        // What it saves is computed as of now: a folder renamed or moved later has a later
        // change time (`BulkWalker`, `RowCheckQueue`).
        job.startWallClock = Date().timeIntervalSinceReferenceDate
        // What it finds is saved only while this is still the volume's state (`isCurrent`).
        job.volumeState = volumes[row.volume]
        job.generation = job.volumeState?.generation ?? 0
        // (Step-2 review round 3) The folders above its root are watched for moves before it
        // reads anything (rule 6a), not after the stream's debounce.
        if let volume = job.volumeState { watchMoves(volume, above: [row.path], adding: true) }
        // The walk's root is watched from now on (its events taint the result). The stream is
        // made again before the walk starts, and before the cached totals are chosen (what it
        // already watched stays usable), where waiting for the debounce would lose events:
        // - on a volume without history, when the root is not watched yet (no replay from the
        //   walk's start will bring them);
        // - when the stream leaves out a place the walk needs: the root is inside it, or the
        //   walk may go in (opened since). Its events would never arrive, while the totals
        //   saved from this walk would be recorded as watched (R8).
        if let volume = volumes[row.volume],
            (!volume.persistent && !isCovered(row.path, in: volume)) || volume.leavesOut(row.path, entering: walkPolicy)
        {
            applyCover(volume)
            // A stream without replay starts now: the walk must not be older than it.
            if !volume.persistent { job.startEventID = feed.currentEventID }
        } else {
            coverChanged(row.volume, at: row.path)
        }
        var walk = WalkJob(root: row.path, policy: walkPolicy)
        walk.negative = negatives
        walk.composable = composableSnapshot(
            row.volume, under: row.path, policy: walkPolicy, isNetwork: request.isNetwork)
        job.composable = walk.composable
        walk.checkpointFiles = limits.checkpointFiles
        walk.isNetwork = request.isNetwork
        walk.networkMaxEntries = limits.networkMaxEntries
        walk.networkMaxDuration = limits.networkMaxDuration
        walk.maxDepth = limits.maxDepth
        walk.cancel = job.cancel
        walk.trace = trace
        let walker = walker
        let id = job.id
        // `async(qos:flags:execute:)` takes a `@Sendable` block: a `DispatchWorkItem`'s block is
        // not, so one made here would be main-actor isolated and trap on the walk's thread.
        walkQueue.async(qos: job.priority >= .nearby ? .utility : .background, flags: .enforceQoS) {
            [weak self, walk] in
            let token = WalkRegistry.shared.enter(path: walk.root, cancel: walk.cancel)
            let outcome = walker.walk(walk)
            WalkRegistry.shared.leave(token)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finished(id, outcome) }
            }
        }
    }

    /// Clean rows and checkpoints below `root` in both caches (the session's win).
    private func storedComposable(_ volume: String, under root: String) -> [String: Checkpoint] {
        cache.composable(volume: volume, under: root).merging(
            volatileCache.composable(volume: volume, under: root)) { _, session in session }
    }

    /// The cached totals a walk of `root` may use instead of entering them, each with how far
    /// its changes are known (`knownThrough`). A walk that uses one is saved as known no
    /// further (`finished`): a change in it that is replayed or arrives later (FSEvents'
    /// latency) still makes the walked folder dirty. Left out:
    /// - a total that left out a place this walk may enter (the user opened it since, D15):
    ///   the walk goes in, so the place is counted;
    /// - on a volume without history, a total not watched since it was computed;
    /// - on a network volume, a total older than a network row's lifetime: FSEvents never sees
    ///   other computers' changes there, so watching it says nothing of them (§4.5).
    private func composableSnapshot(
        _ key: String, under root: String, policy: PrivacyPolicy, isNetwork: Bool
    ) -> [String: Checkpoint] {
        let volume = volumes[key]
        let oldest = Date().timeIntervalSinceReferenceDate - limits.networkRowLifetime
        var usable: [String: Checkpoint] = [:]
        for (path, checkpoint) in storedComposable(key, under: root) {
            if policy.entersAny(checkpoint.size.exclusions.skippedRoots) { continue }
            if isNetwork, (checkpoint.computed ?? 0) < oldest { continue }
            guard let volume else {
                usable[path] = checkpoint
                continue
            }
            guard let known = knownThrough(path, checked: checkpoint.checkedThrough ?? 0, in: volume) else { continue }
            usable[path] = Checkpoint(
                size: checkpoint.size, fileID: checkpoint.fileID, checkedThrough: known, computed: checkpoint.computed)
        }
        return usable
    }

    /// Whether the volume's rows are still those the walk began with: not when they were
    /// dropped since (its event IDs wrapped, it went away, perhaps to come back). The walk then
    /// saves nothing (§4.6 Activation and rule 7, §4.7):
    /// - after a wrap, its start ID is from before it: no later event could exceed it, so rules
    ///   2–3 would never dirty what it saved, and it may have used totals dropped since;
    /// - after the volume went away, nothing says where its rows belong any more: they would go
    ///   to memory (and be deleted from the file, where they were still right), outlive the
    ///   volume's state, and be used when it comes back with another event database.
    private func isCurrent(_ job: Job) -> Bool {
        guard let volume = job.volumeState else { return false }
        return volumes[job.volume] === volume && volume.generation == job.generation
    }

    private func finished(_ id: Int, _ outcome: WalkOutcome) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        let row = rows[job.path].flatMap { $0.jobID == id ? $0 : nil }
        row?.jobID = nil
        let now = clock.now
        // Totals are as of the walk's start (see `start`).
        let wallClock = job.startWallClock
        // A walk that outlived its volume's rows ends as one stopped with nothing kept, completed
        // or not (it may have been done just as it was stopped): started again for an observed
        // row while the volume is there. The same holds for one that ran out of descriptors or
        // could not open its root: requeued as `.retryLater` does, it would walk a volume that
        // has no state any more (or another one mounted at the same path) with no checked IDs
        // for the totals it is offered; and a refusal from a volume that is gone says nothing of
        // the folder at that path now (it must not join the session's negatives).
        var outcome = outcome
        if !isCurrent(job) {
            switch outcome {
            case .completed, .cancelled, .retryLater, .rootUnreadable:
                outcome = .cancelled(checkpoints: [], rootChildren: [])
            case .volumeGone, .gone, .tooLarge: break
            }
        } else if volumes[job.volume]?.goingUntil != nil {
            // Its volume is being unmounted: a root that cannot be found or opened now says
            // nothing of the folder (it must not be forgotten, nor join the negatives). It is
            // started again if the volume stays.
            switch outcome {
            case .gone, .retryLater, .rootUnreadable:
                outcome = .cancelled(checkpoints: [], rootChildren: [])
            case .completed, .cancelled, .volumeGone, .tooLarge: break
            }
        }
        switch outcome {
        case .completed(let size, let checkpoints, let negatives, let composed, let milliseconds):
            self.negatives.formUnion(negatives)
            let rootDirty = job.taint.taints(job.path)
            // Known as far as the walk's start, or as the oldest cached total it used: a change
            // in a part it did not read, after that total was checked, must still dirty it
            // (rules 2–3 compare the saved ID with the event's).
            let rootKnown = composed.compactMap { job.composable[$0]?.checkedThrough }.reduce(job.startEventID, min)
            var saved = [
                CachedSize(
                    path: job.path, fileID: row?.request.fileID, size: size, eventID: rootKnown,
                    computed: wallClock, walkMilliseconds: milliseconds, role: .shown, dirty: rootDirty)
            ]
            saved += checkpoints.map { checkpoint(job, $0, computed: wallClock) }
            store(saved, volume: job.volume)
            for path in composed { bump(volume: job.volume, path: path) }
            if let row {
                row.walkMilliseconds = milliseconds
                row.retryAttempt = 0
                if job.isRecompute {
                    row.lastRecomputeEnd = now
                    row.lastRecomputeClean = job.taint.isEmpty && job.calmBefore
                    if !job.taint.isEmpty { row.minInterval = backoff(row.minInterval) }
                }
                if rootDirty || row.dirty {
                    row.dirty = true
                    row.firstDirty = row.firstDirty ?? job.lastTaint ?? now
                    row.lastEvent = max(row.lastEvent ?? .zero, job.lastTaint ?? now)
                }
                // A place this total left out was opened while the walk ran (`grantsChanged`
                // leaves running walks alone): out of date, due at once, as `evaluate` does.
                let policy = policy(for: row.request)
                if policy.entersAny(size.exclusions.skippedRoots) { makeDueNow(row, at: now) }
                if rootKnown < job.startEventID { awaitHistory(row, after: rootKnown) }
                set(row, .ready(size, stale: row.dirty || row.awaitingReplay))
            }
        case .cancelled(let checkpoints, let rootChildren):
            // What was finished is kept: a restart composes from it.
            var byPath: [String: CheckpointRow] = [:]
            for checkpoint in rootChildren + checkpoints { byPath[checkpoint.path] = checkpoint }
            store(byPath.values.map { checkpoint(job, $0, computed: wallClock) }, volume: job.volume)
            if let row {
                if row.state == .computing { set(row, .unknown) }
                // Observed again since it was stopped: start again (composing from what was kept),
                // unless it was stopped because its volume is going away.
                if !row.observers.isEmpty, volumes[job.volume] != nil {
                    enqueue(row, priority: job.isRecompute ? .refresh : row.priority, isRecompute: job.isRecompute)
                }
            }
        case .volumeGone:
            // The state the walk began under only: a walk of an earlier mount says nothing of
            // the volume that came back since.
            if let volume = job.volumeState, volumes[job.volume] === volume { dropStates(of: volume) }
        case .gone:
            if let volume = volumes[job.volume] { forget(volume, subtreeOf: job.path, includingRoot: true, redo: false) }
            if let row { set(row, .unknown) }
        case .tooLarge:
            if let row { set(row, .unavailable(.tooLarge)) }
        case .retryLater:
            // Out of descriptors: never a partial total. Tried again after 5, 10, 20, 60 s.
            if let row {
                let delay = limits.retryDelays[min(row.retryAttempt, limits.retryDelays.count - 1)]
                row.retryAttempt += 1
                row.retryAt = now + delay
                if !row.observers.isEmpty { enqueue(row, priority: job.priority, isRecompute: job.isRecompute) }
            }
        case .rootUnreadable(let error):
            if error == EPERM { negatives.insert(job.path) }
            if let row {
                row.walkable = false
                set(row, .unavailable(.unreadable(error)))
            }
        }
        if let row, row.observers.isEmpty, row.jobID == nil { rows[row.path] = nil }
        coverChanged(job.volume, at: job.path)
        evictIfNeeded()
        schedule()
        planWake(for: row, volume: job.volume)
    }

    /// A subtree total found by a walk, saved as known as far as the walk's start or as the
    /// oldest cached total used inside it.
    private func checkpoint(_ job: Job, _ found: CheckpointRow, computed: Double) -> CachedSize {
        CachedSize(
            path: found.path, fileID: found.fileID, size: found.size,
            eventID: min(job.startEventID, found.composedThrough ?? job.startEventID), computed: computed,
            role: .checkpoint, dirty: job.taint.taints(found.path))
    }

    /// A walk used cached totals whose changes are known only up to `known`, before its start:
    /// until the stream has delivered what came after (a replay from `known` or earlier), its
    /// total is not trusted. Events the stream delivered while the walk ran tainted it; those
    /// still to come dirty the saved row (its ID is `known`).
    private func awaitHistory(_ row: Row, after known: UInt64) {
        guard let volume = volumes[row.volume], volume.persistent, volume.streamWorks, !row.observers.isEmpty else {
            return
        }
        switch volume.history(of: row.path, after: known) {
        case .known:
            break
        case .replaying:
            row.awaitingReplay = true
        case .unknown:
            row.awaitingReplay = true
            volume.needsReplay.insert(row.path)
        }
    }

    private func backoff(_ interval: Duration) -> Duration {
        min(max(limits.backoffStart, interval * 2), limits.backoffCap)
    }

    // MARK: Caching

    /// Saves rows in the file or in memory (§4.5): the file only for volumes with event history
    /// that are not on a network, never for a path strictly inside a protected place, nor for a
    /// total that names a skipped place strictly inside one (names from inside protected places
    /// must not land in a file any process can read), and only rows worth it (100 ms or 1,000
    /// files; checkpoints always, but not the small finished children of a stopped walk).
    ///
    /// A checkpoint found where a row was shown stays that shown row, with the new values (as
    /// `SizeCacheStore.save` does within one cache). Deciding where it goes by the checkpoint
    /// rules would move a slow small row (a finished child of a stopped walk) from the file to
    /// memory, and lose it at quit.
    ///
    /// Nothing is saved for a volume without a state (it went away): where its rows belong is
    /// unknown, and the walks that found them save nothing anyway (`isCurrent`).
    private func store(_ saved: [CachedSize], volume key: String) {
        guard !saved.isEmpty, let volume = volumes[key] else { return }
        var persistent: [CachedSize] = []
        var session: [CachedSize] = []
        for var row in saved {
            if row.role == .checkpoint, volume.contains(row.path), let shown = cachedRow(key, row.path),
                shown.role == .shown
            {
                row.role = .shown
                row.walkMilliseconds = shown.walkMilliseconds
                row.lastUsed = shown.lastUsed
            }
            if persists(row, on: volume) { persistent.append(row) } else { session.append(row) }
        }
        cache.save(volume: key, rows: persistent)
        volatileCache.delete(volume: key, paths: persistent.map(\.path))
        volatileCache.save(volume: key, rows: session)
        cache.delete(volume: key, paths: session.map(\.path))
        for row in persistent { volume.index(row.path, volatile: false) }
        for row in session { volume.index(row.path, volatile: true) }
    }

    private func persists(_ row: CachedSize, on volume: VolumeState) -> Bool {
        guard volume.persistent, !isStrictlyInsideProtected(row.path),
            !row.size.exclusions.skippedRoots.contains(where: isStrictlyInsideProtected)
        else { return false }
        switch row.role {
        case .shown: return row.walkMilliseconds >= limits.persistMilliseconds || row.size.files >= limits.persistFiles
        case .checkpoint: return row.size.files >= limits.checkpointFiles
        }
    }

    /// Inside a prompting, app-data or Full Disk Access place: below one, or a place of its own
    /// inside another one (a cloud provider's folder in `~/Library/CloudStorage`, a Photos
    /// library on the Desktop). A place's own name is shown by its parent's listing anyway, so
    /// it counts only when that parent is not protected itself. Guarded places do not count:
    /// `~/Library/Caches` is written down like any folder.
    ///
    /// Such a name never goes to the file (§4.5 rule 2), and never becomes a path the event
    /// stream leaves out (`exclusions`), which FSEvents looks up as it starts the stream.
    private func isStrictlyInsideProtected(_ path: String) -> Bool {
        var current = FolderPath.normalised(path)
        var strictly = false
        // The most specific place first, then the places holding it.
        while let root = locations.root(containing: current) {
            if root.kind != .guarded, strictly || current.lowercased() != root.path.lowercased() { return true }
            guard let parent = FolderPath.parent(of: root.path) else { return false }
            current = parent
            strictly = true
        }
        return false
    }

    private func bump(volume: String, path: String) {
        pendingBumps[volume, default: []].insert(path)
        if bumpDue == nil { bumpDue = clock.now + limits.lastUsedBatch }
    }

    private func flushBumps() {
        bumpDue = nil
        for (volume, paths) in pendingBumps {
            cache.bumpLastUsed(volume: volume, paths: Array(paths))
        }
        pendingBumps = [:]
    }

    private func evictIfNeeded() {
        guard cache.rowCount > limits.evictAbove else { return }
        evictToCap()
    }

    /// Down to the cap, never a row someone observes; the volumes' indexes follow.
    private func evictToCap() {
        guard cache.rowCount > limits.cacheCap else { return }
        let observed = Set(rows.values.filter { !$0.observers.isEmpty }.map(\.path))
        cache.evict(keepingAtMost: limits.cacheCap, keep: observed)
        for volume in volumes.values {
            volume.resetIndex()
            for path in cache.paths(volume: volume.key) { volume.index(path, volatile: false) }
            for path in volatileCache.paths(volume: volume.key) { volume.index(path, volatile: true) }
        }
    }

    /// Deletes cached rows at `root` (if `includingRoot`) and below it. Observed rows among them
    /// are computed again when `redo`.
    private func forget(_ volume: VolumeState, subtreeOf root: String, includingRoot: Bool, redo: Bool) {
        cache.deleteSubtree(volume: volume.key, root: root, includingRoot: includingRoot)
        volatileCache.deleteSubtree(volume: volume.key, root: root, includingRoot: includingRoot)
        volume.unindex(subtreeOf: root, includingRoot: includingRoot)
        guard redo else { return }
        for row in rows.values where row.volume == volume.key && FolderPath.isAtOrInside(row.path, root) {
            if row.path == root && !includingRoot { continue }
            dirtied(row, at: clock.now)
        }
    }

    /// (Step-2 review round 3) Rule 4a: deletes the cached rows at and below `root` computed and
    /// checked before event `id` (a row computed after a move, from what is there now, or
    /// checked through it, already reflects it). Observed rows among them are computed again.
    private func forget(_ volume: VolumeState, subtreeOf root: String, before id: UInt64) {
        let deleted = Set(
            cache.deleteSubtree(volume: volume.key, root: root, before: id)
                + volatileCache.deleteSubtree(volume: volume.key, root: root, before: id))
        guard !deleted.isEmpty else { return }
        volume.unindex(deleted)
        for row in rows.values where row.volume == volume.key && deleted.contains(row.path) {
            dirtied(row, at: clock.now)
        }
    }

    /// Rows at and below `root` may describe another folder, or this one before changes made
    /// where nothing reported them here, and nothing says which: they are dropped (the observed
    /// ones computed again), and walks that may have read or composed something there save
    /// their rows dirty.
    private func invalidate(_ volume: VolumeState, subtreeOf root: String) {
        let now = clock.now
        for job in jobs.values where job.isRunning && job.volume == volume.key {
            guard FolderPath.isAtOrInside(job.path, root) || FolderPath.isAtOrInside(root, job.path) else { continue }
            job.taint.add(root, recursive: true)
            job.lastTaint = now
        }
        forget(volume, subtreeOf: root, includingRoot: true, redo: true)
    }

    /// (Step-2 review round 3) What a `RootChanged` at `root` drops (rule 6): the root itself,
    /// and, below the highest folder above it that the feed does not watch for moves, every
    /// observed path and walk. FSEvents names one watched path of those below a folder that
    /// moved (the last one given) [measured]; where that folder is watched, its own event names
    /// it (rule 6a), and the other paths keep their rows. Never across the volume's root, which
    /// cannot move.
    private func rootsSharingAMove(with root: String, in volume: VolumeState, walking: [Job]) -> [String] {
        guard let top = foldersAbove(root, in: volume).last(where: { !volume.movesWatched.contains($0) }) else {
            return [root]
        }
        let sharing = (desiredCover(volume.key, probes: false) + walking.map(\.path)).filter {
            FolderPath.isAtOrInside($0, top)
        }
        return Self.minimalCover(sharing + [root])
    }

    /// The folders above `path` that could move, deepest first: up to the volume's root,
    /// excluded.
    private func foldersAbove(_ path: String, in volume: VolumeState) -> [String] {
        var folders: [String] = []
        for folder in FolderPath.ancestors(of: path) {
            guard folder != volume.rootPath, FolderPath.isAtOrInside(folder, volume.rootPath) else { break }
            folders.append(folder)
        }
        return folders
    }

    /// (Step-2 review round 3) The feed watches the folders above `roots` for moves (rule 6a):
    /// exactly those (`adding`: those too). Not on a network volume, where opening a folder may
    /// stall on a slow server; rule 6 drops more there instead. A folder the feed could not
    /// open is asked for again the next time.
    private func watchMoves(_ volume: VolumeState, above roots: some Sequence<String>, adding: Bool = false) {
        guard !volume.isNetwork else { return }
        var folders: Set<String> = adding ? volume.movesRequested : []
        for root in roots { folders.formUnion(foldersAbove(root, in: volume)) }
        guard folders != volume.movesRequested || volume.movesWatched != folders else { return }
        volume.movesRequested = folders
        volume.movesWatched = feed.watchMoves(volume: volume.key, folders: folders)
    }

    // MARK: File-system events

    /// Maps one delivery (§4.6), with string operations only on the main actor. The checks of
    /// renamed children go to `RowCheckQueue`.
    private func receive(_ key: String, _ events: [ChangeEvent]) {
        guard let volume = volumes[key] else { return }
        let now = clock.now
        var dirty: Set<String> = []
        var checks: [String: UInt64?] = [:]
        var replayEnded = false
        // Whether children are checked inside each protected place, decided once per delivery.
        var checksAllowed: [String: Bool] = [:]
        // Walks in flight: their result may leave out a change made after they started, or one
        // made before in a cached total they use that was known only up to an older event
        // (`Job.mayLeaveOut`).
        let walking = jobs.values.filter { $0.isRunning && $0.volume == key }
        for event in events {
            let path = FolderPath.normalised(event.path)
            if event.flags.contains(.historyDone) {
                replayEnded = true
                continue
            }
            if event.flags.contains(.ancestorMoved) {
                // 6a. (Step-2 review round 3) A folder above the watched paths was renamed, moved
                //     or removed (the feed's own watch of those folders): the rows at and below it
                //     may describe another folder now, or this one after changes made at another
                //     path, which no stream reported here. It carries no event ID: walks at,
                //     below or above it save their rows dirty. The feed opens that folder and
                //     those below it again at their paths, which may hold nothing now: until it
                //     says which it watches (asked again with the cover), none counts as watched
                //     (rule 6).
                volume.movesWatched = volume.movesWatched.filter { !FolderPath.isAtOrInside($0, path) }
                invalidate(volume, subtreeOf: path)
                coverChanged(key)
                continue
            }
            // (Step-2 review round 3) How far the stream has delivered, which rows are recorded
            // as checked through: not by a replaced stream's late events, while the current one
            // may still deliver lower IDs (its live events after its replay, a latency behind).
            if event.id > (volume.lastProcessed ?? 0), !event.flags.contains(.replacedStream) {
                volume.lastProcessed = event.id
            }
            volume.noteEvent(at: path, id: event.id)
            if event.flags.contains(.eventIdsWrapped) {
                dropRows(of: volume, restartingAt: event.id)
                continue
            }
            let recursive = event.flags.contains(.mustScanSubDirs)
            // A folder renamed, moved or removed: what a walk read or composed at or below it
            // may be another folder's, or this one's before it changed elsewhere.
            let moved = event.flags.contains(.folderMoved)
            for job in walking where job.mayLeaveOut(path, id: event.id, recursive: recursive || moved) {
                job.taint.add(path, recursive: recursive || moved)
                job.lastTaint = now
            }
            if event.flags.contains(.rootChanged) {
                // 6. It carries no event ID to compare with a walk's: in doubt, a walk at, below
                //    or above that root saves dirty rows. (Step-2 review round 3) It names one
                //    watched path of those below a folder that moved, sometimes none [measured]:
                //    which folder moved is told by the watch of the folders above (6a). Below a
                //    folder that watch does not cover (a network volume, a folder that could not
                //    be opened), every watched path and walk is dropped too.
                for root in rootsSharingAMove(with: path, in: volume, walking: walking) {
                    invalidate(volume, subtreeOf: root)
                }
                coverChanged(key)
                continue
            }
            if event.flags.contains(.mount) || event.flags.contains(.unmount) { continue }
            // 1. Other apps' data and Full Disk Access places: nothing of them is cached unless
            //    the user browsed inside this session (an index lookup, never a scan of every
            //    cached path for each event).
            let root = locations.root(containing: path)
            if let root {
                volume.notePlaceEvent(root.path)
                if root.kind == .appData || root.kind == .silent, volume.browsedProtected[root.path] == nil { continue }
            }
            // 4a. (Step-2 review round 2) A folder renamed, moved or removed: its rows and those
            //     below it describe another folder now, or the same one after a stay elsewhere
            //     whose changes were reported under the other path. FSEvents names it at both
            //     paths, live and in its history, whatever happened to it afterwards, on every
            //     volume (a rename on FAT changes neither the inode nor the times [measured]).
            //     (Step-2 review round 3) Only rows computed and checked before the move: a
            //     replay starts at the oldest checked ID of the rows it vouches for, and names
            //     again a move a newer row already reflects (rules 2–3 compare IDs the same way).
            if moved, cache.hasRows(volume: key, atOrUnder: path) || volatileCache.hasRows(volume: key, atOrUnder: path) {
                forget(volume, subtreeOf: path, before: event.id)
            }
            // 2. and 3. The row at the event's folder, and every cached row above it, unless that
            //    row's total left out a place holding the change (it cannot change with it).
            for candidate in [path] + FolderPath.ancestors(of: path) where volume.contains(candidate) {
                guard let row = cachedRow(key, candidate) else { continue }
                let leftOut = row.size.exclusions.skippedRoots.contains { FolderPath.isAtOrInside(path, $0) }
                if candidate != path, leftOut { continue }
                if row.eventID < event.id && row.checkedID < event.id { dirty.insert(candidate) }
            }
            // 5. Something below may have changed unseen: what was cached there is dropped.
            if recursive {
                forget(volume, subtreeOf: path, includingRoot: false, redo: true)
                continue
            }
            // 4. A child renamed, moved or replaced leaves its row behind.
            guard volume.persistent, let children = volume.children[path], !children.isEmpty else { continue }
            var allowed = true
            if let root {
                allowed = checksAllowed[root.path] ?? childChecksAllowed(at: path, root: root)
                checksAllowed[root.path] = allowed
            }
            if allowed {
                for child in children {
                    if let row = cachedRow(key, child) { checks.updateValue(row.fileID, forKey: child) }
                }
            }
        }
        markDirty(volume, Array(dirty), at: now)
        // After the delivery's own events: a row the replay reached is shown stale, never clean
        // for a moment.
        if replayEnded { historyDone(volume) }
        if !checks.isEmpty {
            rowChecks.check(checks.map { (path: $0.key, fileID: $0.value) }) {
                [weak self] replaced in
                self?.childrenReplaced(key, replaced)
            }
        }
        schedule()
        planWake()
    }

    /// The child check costs nothing in correctness when skipped (a replaced folder's row fails
    /// its file-ID check when used), so it runs only where the policy would enter: never inside
    /// a protected or guarded place the user is not in and has not opened, and never on a
    /// network or memory-only volume, where a slow server would stall it.
    private func childChecksAllowed(at path: String, root: ProtectedLocations.Root?) -> Bool {
        guard let root else { return true }
        if root.kind == .prompting || root.kind == .guarded, grants.grantedRoots.contains(root.path) { return true }
        return rows.values.contains { row in
            !row.observers.isEmpty
                && FolderPath.isAtOrInside(FolderPath.normalised(row.request.context.path), root.path)
        }
    }

    private func childrenReplaced(_ key: String, _ paths: [String]) {
        guard let volume = volumes[key] else { return }
        for path in paths { forget(volume, subtreeOf: path, includingRoot: true, redo: true) }
        schedule()
        planWake()
    }

    private func markDirty(_ volume: VolumeState, _ paths: [String], at now: Duration) {
        guard !paths.isEmpty else { return }
        cache.markDirty(volume: volume.key, paths: paths)
        volatileCache.markDirty(volume: volume.key, paths: paths)
        for path in paths {
            if let row = rows[path] { dirtied(row, at: now) }
        }
    }

    /// An observed row changed: it keeps its value, marked stale, and is recomputed once quiet.
    ///
    /// Backoff is decided on the first change after a recompute (§4.6):
    /// - within the row's quiet window after it: the row changes faster than it settles, the
    ///   interval doubles (10 s at least, 10 min at most);
    /// - after it, following a clean recompute (no change during the walk nor in the quiet
    ///   window before it): the busy period is over, the interval goes back to 0;
    /// - otherwise, within the current interval: still busy, it doubles again. A recompute held
    ///   back by the backoff lands anywhere between two changes, so a tree changing every 3 s
    ///   would otherwise look calm every other time and never settle;
    /// - later than the interval: calm again, back to 0.
    private func dirtied(_ row: Row, at now: Duration) {
        guard row.walkable else { return }
        if !row.dirty, row.jobID.flatMap({ jobs[$0]?.isRunning }) != true, let end = row.lastRecomputeEnd {
            let elapsed = now - end
            let quiet = quietPeriod(row)
            if elapsed <= quiet {
                row.minInterval = backoff(row.minInterval)
            } else if row.lastRecomputeClean || elapsed > row.minInterval {
                row.minInterval = .zero
            } else {
                row.minInterval = backoff(row.minInterval)
            }
            // Decided once per recompute.
            row.lastRecomputeClean = false
        }
        if !row.dirty {
            row.dirty = true
            row.firstDirty = now
        }
        row.lastEvent = now
        if case .ready(let size, _) = row.state { set(row, .ready(size, stale: true)) }
    }

    /// Dirty and due at `now`: its maximum wait counts as already over, so the next wake
    /// recomputes it (the backoff and the cold-walk throttle still apply, see `due`).
    private func makeDueNow(_ row: Row, at now: Duration) {
        row.dirty = true
        row.firstDirty = now - limits.maximumWait
        row.lastEvent = row.firstDirty
    }

    private func quietPeriod(_ row: Row) -> Duration {
        row.walkMilliseconds >= limits.longWalkMilliseconds ? limits.quietAfterLongWalk : limits.quiet
    }

    /// When a dirty row may be recomputed: quiet for its quiet period, or 30 s after it first
    /// changed; never sooner than its backoff after the last recompute, nor than the cold-walk
    /// throttle allows.
    private func due(_ row: Row) -> Duration? {
        guard row.dirty, let first = row.firstDirty, let last = row.lastEvent else { return nil }
        var due = min(last + quietPeriod(row), first + limits.maximumWait)
        if let end = row.lastRecomputeEnd { due = max(due, end + row.minInterval) }
        if row.walkMilliseconds > limits.coldWalkMilliseconds, let start = row.lastWalkStart,
            storedComposable(row.volume, under: row.path).isEmpty
        {
            due = max(due, start + max(limits.coldWalkInterval, .milliseconds(3 * row.walkMilliseconds)))
        }
        return due
    }

    /// The history replay is complete: the rows that waited for it are trusted (dirty if an
    /// event reached them) and recorded as checked through the last ID processed. Rows waiting
    /// for the next stream's replay (`needsReplay`: their gap is older than this one) still wait.
    private func historyDone(_ volume: VolumeState) {
        let replayed = volume.finishHistory()
        if let last = volume.lastProcessed {
            for (path, from) in replayed { setChecked(volume, path, through: last, watchedFrom: from) }
        }
        for row in rows.values where row.volume == volume.key && row.awaitingReplay {
            guard !volume.needsReplay.contains(row.path) else { continue }
            row.awaitingReplay = false
            if case .ready(let size, _) = row.state { set(row, .ready(size, stale: row.dirty)) }
        }
        // The probes' history is mapped (a move it named dropped the rows below, rule 4a): the
        // stream goes back to what is shown.
        if !volume.probes.isEmpty {
            volume.probes = [:]
            coverChanged(volume.key)
        }
    }

    /// The event IDs wrapped (§4.6 rule 7): nothing cached on the volume can be trusted, and the
    /// IDs start again from `id`.
    private func dropRows(of volume: VolumeState, restartingAt id: UInt64) {
        cache.dropVolume(volume.key)
        volatileCache.dropVolume(volume.key)
        volume.resetIndex()
        for row in rows.values where row.volume == volume.key { dirtied(row, at: clock.now) }
        // Walks in flight would save totals under start IDs from before the wrap, which no later
        // event could exceed: they save nothing (`isCurrent`, which also covers one that is done
        // just now) and start again (stopped walks of observed rows are requeued).
        volume.generation += 1
        for job in jobs.values where job.isRunning && job.volume == volume.key { job.cancel.set() }
        // How far the stream has delivered is counted in the new IDs: kept at the last one before
        // the wrap, it would record rows computed after it as checked through that ID (leaving,
        // HistoryDone, quit) and hide every later change from them. The current ID is the lower
        // one if this event still carries an old ID. Watches begun before the wrap keep their
        // old start IDs, which only makes them record and trust nothing that came after it.
        volume.lastProcessed = min(id, feed.currentEventID)
    }

    // MARK: What the stream watches

    /// What should be watched may have changed: the stream is made again after the debounce,
    /// if it watches something else by then or a returning row needs a replay.
    ///
    /// With `path`, only that path started or stopped being watched (a row observed or left, a
    /// walk started or ended), which is what happens hundreds of times while a listing loads.
    /// The cover (current while no change is pending) then stays the same exactly when the
    /// path is wanted and already covered, or no longer wanted and not one of its roots. That
    /// check costs a few dictionary lookups; working the cover out again costs a sort of every
    /// watched path.
    private func coverChanged(_ key: String, at path: String? = nil) {
        guard let volume = volumes[key], volume.coverDue == nil else { return }
        if volume.needsReplay.isEmpty {
            if let path {
                if isWanted(path, on: key) ? isCovered(path, in: volume) : !volume.coverRoots.contains(path) { return }
            } else if desiredCover(key) == volume.cover {
                return
            }
        }
        let due = clock.now + limits.coverDebounce
        volume.coverDue = due
        wake(at: due)
    }

    /// Whether the stream should watch `path`: an observed row the policy lets in, or a walk in
    /// flight.
    private func isWanted(_ path: String, on key: String) -> Bool {
        guard let row = rows[path], row.volume == key else { return false }
        if row.jobID.flatMap({ jobs[$0]?.isRunning }) == true { return true }
        return row.walkable && !row.request.isVolumeRoot && !row.observers.isEmpty
    }

    /// The observed rows (the policy lets in) and the walks in flight, minus paths inside others,
    /// in byte order; with `probes`, also the folders whose replay may name a move above rows
    /// coming back (`VolumeState.probes`).
    private func desiredCover(_ key: String, probes: Bool = true) -> [String] {
        var paths: Set<String> = []
        for row in rows.values where isWanted(row.path, on: key) { paths.insert(row.path) }
        for job in jobs.values where job.isRunning && job.volume == key { paths.insert(job.path) }
        if probes, let volume = volumes[key] { paths.formUnion(volume.probes.keys) }
        return Self.minimalCover(paths)
    }

    /// The paths that are not inside another one, in byte order, in O(n log n): with a "/"
    /// after each, a folder's subtree sorts right after it (every key starting with "a/" lies
    /// between "a/" and "a0", "0" following "/"), so one pass keeping the last root drops
    /// everything inside it. (Sorting the bare paths would not: "a b" and "a!b" fall between
    /// "a" and "a/c".)
    static func minimalCover(_ paths: some Collection<String>) -> [String] {
        if paths.contains("/") { return ["/"] }
        let keys = paths.map { $0 + "/" }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var cover: [String] = []
        var last: String?
        for key in keys {
            if let last, key.utf8.starts(with: last.utf8) { continue }
            last = key
            cover.append(String(key.dropLast()))
        }
        return cover.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// Makes the volume's stream again over what is watched now. Paths that leave it record how
    /// far they were watched; paths that come back replay what happened meanwhile (from the
    /// oldest `checked_id` below them), as do walks in flight (from their start).
    ///
    /// The stream is made only when it would watch something else, a row waits for a replay,
    /// or a place it leaves out may no longer be left out (a walk is about to need it, see
    /// `start`). A place merely becoming worth leaving out waits for the next change.
    private func applyCover(_ volume: VolumeState) {
        volume.coverDue = nil
        let observed = desiredCover(volume.key, probes: false)
        // (Step-2 review round 3) The folders above what is watched, for moves (rule 6a): from
        // now on, before their times are looked at below, so that a move is found by one or
        // the other.
        watchMoves(volume, above: observed)
        // What comes back into view after a gap: the folders above it that may have moved
        // meanwhile are watched too, for their replay (rule 4a).
        let returning = observed.filter { !isCovered($0, in: volume) }
        if volume.persistent { probeMovesAbove(returning, in: volume) }
        let desired = desiredCover(volume.key)
        let desiredRoots = FolderSet(desired)
        // Rows waiting for a replay count only if the new stream watches them: a row that left
        // meanwhile must not be recorded as checked by a replay that did not cover it.
        let waiting = volume.needsReplay.filter(desiredRoots.holds)
        let excluded = desired.isEmpty ? [] : exclusions(for: volume, cover: desired)
        let mustUnexclude = !volume.excluded.allSatisfy(excluded.contains)
        guard desired != volume.cover || !waiting.isEmpty || mustUnexclude else { return }
        // A replay the stream being replaced has not finished is cut short: the feed never
        // delivers a replaced stream's `historyDone` (what it replays meanwhile is mapped as
        // usual), and nothing it replayed was recorded as checked. What it was replaying and is
        // still watched (a root inside it included) replays again from its own checked IDs.
        let unfinished = volume.replaying
        let unfinishedRoots = FolderSet(unfinished)
        let entering = Set(
            desired.filter { root in !isCovered(root, in: volume) || unfinishedRoots.holds(root) }
        ).union(waiting).union(unfinished.filter(desiredRoots.holds))
        // What leaves the stream records how far it was watched without a break (rows checked
        // before that watch began keep their IDs); a replay cut short records nothing. No row
        // lies in a place the stream left out (`exclusions`), so none is raised past changes
        // the stream never delivered.
        if let last = volume.lastProcessed {
            for (path, watch) in volume.watched where watch.historyDone && !desiredRoots.holds(path) {
                setChecked(volume, path, through: last, watchedFrom: watch.from)
            }
        }
        // A volume without history has nothing to replay: its streams start now (its walks'
        // roots are watched before they start, see `start`).
        var since = volume.persistent ? volume.lastProcessed : nil
        let walkStarts =
            volume.persistent ? jobs.values.filter { $0.isRunning && $0.volume == volume.key }.map(\.startEventID) : []
        if volume.persistent {
            for path in entering {
                // A probe replays from the oldest checked ID of the rows coming back inside it,
                // not of all that is cached below it: an old row of another folder there would
                // only make the replay longer (rows checked before the replay's start are not
                // vouched for by it, and get a replay of their own when shown, `needsReplay`).
                let oldest: UInt64?
                if let probe = volume.probes[path] {
                    oldest = ([probe]
                        + returning.filter { FolderPath.isAtOrInside($0, path) }.compactMap { oldestChecked(volume.key, $0) })
                        .min()
                } else {
                    oldest = oldestChecked(volume.key, path)
                }
                if let oldest { since = min(since ?? oldest, oldest) }
            }
        }
        for start in walkStarts { since = min(since ?? start, start) }
        let current = feed.currentEventID
        if let start = since, current > start, current - start > limits.replayCap {
            // Too far behind: computing again costs less than replaying. A probe stands for the
            // rows coming back inside it, not for what else is cached there.
            for path in entering {
                if volume.probes[path] == nil {
                    forget(volume, subtreeOf: path, includingRoot: true, redo: true)
                } else {
                    for root in observed where FolderPath.isAtOrInside(root, path) {
                        forget(volume, subtreeOf: root, includingRoot: true, redo: true)
                    }
                }
            }
            since = ([volume.lastProcessed].compactMap { $0 } + walkStarts).min()
        }
        volume.needsReplay = []
        volume.cover = desired
        let watching = feed.watch(volume: volume.key, paths: desired, exclusions: excluded, since: since)
        volume.streamWorks = watching
        volume.excluded = watching ? excluded : []
        if !watching, !volume.probes.isEmpty {
            // No replay will say whether they moved: what came back below them is dropped.
            for root in observed where volume.probes.keys.contains(where: { FolderPath.isAtOrInside(root, $0) }) {
                invalidate(volume, subtreeOf: root)
            }
            volume.probes = [:]
        }
        let replays = since != nil && watching && !desired.isEmpty
        volume.rewatch(
            desired: desired, entering: entering, from: since ?? current, historyDone: !replays, watching: watching)
        if let since, replays {
            volume.lastProcessed = max(volume.lastProcessed ?? 0, since)
            let enteringRoots = FolderSet(entering)
            for row in rows.values where row.volume == volume.key && !row.awaitingReplay && row.walkable {
                guard enteringRoots.holds(row.path), case .ready(let size, _) = row.state else { continue }
                row.awaitingReplay = true
                set(row, .ready(size, stale: true))
            }
        } else {
            // Nothing to replay, or no stream: what waited for a replay that will not come is
            // computed again rather than trusted.
            volume.lastProcessed = max(volume.lastProcessed ?? 0, current)
            for row in rows.values where row.volume == volume.key && row.awaitingReplay {
                row.awaitingReplay = false
                if !watching { dirtied(row, at: clock.now) } else if case .ready(let size, _) = row.state {
                    set(row, .ready(size, stale: row.dirty))
                }
            }
        }
    }

    /// (Step-2 review round 2) The rows of folders the stream starts watching after a gap (a
    /// session, a time out of view) are vouched for by the replay of what happened at and below
    /// them. A folder above them moved away and back meanwhile, and changed at the other path,
    /// leaves nothing there: a stream's replay stops at its paths [measured: a stream over
    /// `proj/nm` replays nothing of `mv proj proj.bak; rm proj.bak/nm/pkgA/lib/f0; mv proj.bak
    /// proj`]. A stream over the folder that moved does replay its move, at its own path
    /// ("proj Renamed|IsDir"), and only what happened at and below it [measured, same]. (While
    /// the rows are watched, the watch of the folders above them tells of it, rule 6a: FSEvents'
    /// `RootChanged` names one of the watched paths below such a folder, sometimes none
    /// [measured, review round 3].)
    ///
    /// Such a folder is found by its times first: a move sets the change time of the folder
    /// and of the folder holding it on APFS [measured], whatever happens to them afterwards;
    /// on HFS+ only the latter [measured]. For each folder above a row coming back whose times
    /// are later than the oldest time its rows were last watched (`checkedAt`) (its own and
    /// its parent's on APFS, its parent's elsewhere), the stream also watches that folder until
    /// its replay is done (`VolumeState.probes`): its history names the move (rule 4a drops the
    /// rows), or says nothing, and the rows are trusted as usual. A change made in place there
    /// (a file added in a project folder and another in the folder holding it) therefore costs
    /// a replay of that folder, never a walk. The volume's root cannot move.
    ///
    /// The folders looked at lead to a row being shown or walked: the folder shown and those
    /// above it, which the user opened (nothing inside a place the user did not open).
    private func probeMovesAbove(_ roots: [String], in volume: VolumeState) {
        var changeTimes: [String: Double] = [:]
        func changed(_ path: String) -> Double {
            if let time = changeTimes[path] { return time }
            var info = stat()
            // A folder that cannot be looked at proves nothing: taken as changed.
            let time =
                fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
                ? ChangeTime.seconds(info.st_ctimespec) : .infinity
            changeTimes[path] = time
            return time
        }
        for root in roots {
            let watched = [
                cache.oldestCheckedAt(volume: volume.key, under: root),
                volatileCache.oldestCheckedAt(volume: volume.key, under: root),
            ].compactMap { $0 }.min()
            guard let watched, let checked = oldestChecked(volume.key, root) else { continue }
            for folder in foldersAbove(root, in: volume) {
                guard let parent = FolderPath.parent(of: folder) else { break }
                let moved =
                    volume.renameSetsChangeTime
                    ? changed(folder) > watched && changed(parent) > watched : changed(parent) > watched
                if moved { volume.probes[folder] = min(volume.probes[folder] ?? checked, checked) }
            }
        }
    }

    /// Up to 8 places under the cover the stream may leave out (such as `~/Library` under `~`,
    /// while it is not opened): events there are of no use to anything watched, cached or
    /// being walked. The mapping rules stay the authority; an exclusion only saves callbacks,
    /// and that holds only while no state depends on the place's events. A place is left out
    /// only when:
    /// 1. no observed row or walk in flight is in it;
    /// 2. no cached row is at or below it: its changes would never arrive, while recording its
    ///    watched folder as checked (leaving, HistoryDone, quit) would raise the row's checked
    ///    ID past them, and the stale total would be trusted, even in later sessions (R8);
    /// 3. every cached folder above it, up to the cover's root, left it out of its total
    ///    (rule 3's exception): a total that counted it changes with it;
    /// 4. no walk in flight above it may enter it (opened since): its events taint the walk.
    ///
    /// Rows get into a place only through a walk, and a walk that needs a place left out makes
    /// the stream again before it starts (`start`), so these hold for as long as the stream
    /// lives. A place that fails 2 (`~/Library` holding a cached `Caches` subtree) offers the
    /// places of the table inside it instead (its containers, Mail, …), which hold nothing.
    ///
    /// Which ones first, by what is likely to send the most:
    /// 1. by kind: `~/Library` (guarded, it holds every other kind), then other apps' data,
    ///    then Full Disk Access places, then the user's own folders. App data and Full Disk
    ///    Access places are never walked, so the cache never holds their size (§4.6 asks for
    ///    the size in the cache; ranked by it alone they would always come last);
    /// 2. the events delivered there so far this session;
    /// 3. the size of the place in the cache (a guarded or prompting place sized once);
    /// 4. byte order, for a stable choice.
    ///
    /// A place inside another one that is left out adds nothing.
    private func exclusions(for volume: VolumeState, cover: [String]) -> [String] {
        let key = volume.key
        let coverRoots = Set(cover)
        var candidates: Set<String> = []
        for path in cover {
            guard case .ready(let size, _) = rows[path]?.state else { continue }
            for skipped in size.exclusions.skippedRoots {
                candidates.insert(skipped)
                for inner in locations.roots(inside: skipped) { candidates.insert(inner.path) }
            }
        }
        // FSEvents looks each place up as the stream starts: a path inside a protected place
        // (a Photos library on the Desktop, a provider's folder in CloudStorage) would be read
        // there behind the user's back, whatever the user opened this session (D15, §4.4).
        // A place's own path is what its parent's listing shows anyway.
        candidates = candidates.filter { !isStrictlyInsideProtected($0) }
        guard !candidates.isEmpty else { return [] }
        let walking = jobs.values.filter { $0.isRunning && $0.volume == key }
        let inside = rows.values.filter { $0.volume == key && !$0.observers.isEmpty }.map(\.path) + walking.map(\.path)
        func mayLeaveOut(_ place: String) -> Bool {
            // 1.
            if inside.contains(where: { FolderPath.isAtOrInside($0, place) }) { return false }
            // 2.
            if cache.hasRows(volume: key, atOrUnder: place) || volatileCache.hasRows(volume: key, atOrUnder: place) {
                return false
            }
            // 3., up to the cover's root (nothing above it is watched).
            var underCover = false
            for folder in FolderPath.ancestors(of: place) {
                if volume.contains(folder), let row = cachedRow(key, folder),
                    !row.size.exclusions.skippedRoots.contains(where: { FolderPath.isAtOrInside(place, $0) })
                {
                    return false
                }
                if coverRoots.contains(folder) {
                    underCover = true
                    break
                }
            }
            guard underCover else { return false }
            // 4.
            return !walking.contains { job in
                FolderPath.isAtOrInside(place, job.path) && job.policy?.decision(forFolder: place) == .enter
            }
        }
        let allowed = candidates.filter(mayLeaveOut)
        let places = allowed.filter { place in
            !allowed.contains { $0 != place && FolderPath.isAtOrInside(place, $0) }
        }
        struct Ranked {
            let path: String
            let kind: Int
            let events: Int
            let entries: Int
        }
        let ranked = places.map { place in
            let kind =
                switch locations.root(containing: place)?.kind {
                case .guarded?: 0
                case .appData?: 1
                case .silent?: 2
                case .prompting?, nil: 3
                }
            let size = cachedRow(key, place)?.size
            return Ranked(
                path: place, kind: kind, events: volume.events(inside: place),
                entries: size.map { $0.files + $0.folders } ?? 0)
        }
        return ranked.sorted { a, b in
            if a.kind != b.kind { return a.kind < b.kind }
            if a.events != b.events { return a.events > b.events }
            if a.entries != b.entries { return a.entries > b.entries }
            return a.path.utf8.lexicographicallyPrecedes(b.path.utf8)
        }.prefix(8).map(\.path)
    }

    /// A set of folders that answers "is this path one of them or inside one" with a lookup per
    /// level of the path, instead of a comparison with every member.
    struct FolderSet {
        private let members: Set<String>

        init(_ paths: some Sequence<String>) {
            members = Set(paths)
        }

        func contains(_ path: String) -> Bool { members.contains(path) }

        func holds(_ path: String) -> Bool {
            members.contains(path) || FolderPath.ancestors(of: path).contains(where: members.contains)
        }
    }

    // MARK: Time

    /// Everything due by now: grace periods ending, stream changes, dirty rows to recompute,
    /// last-used dates to write. Then the next wake-up.
    func tick() {
        let now = clock.now
        if let wake = scheduledWake, wake <= now { scheduledWake = nil }
        for job in jobs.values where job.isRunning {
            if let until = job.graceUntil, until <= now { job.cancel.set() }
        }
        for volume in Array(volumes.values) {
            if let due = volume.coverDue, due <= now { applyCover(volume) }
            if let due = volume.goingCheckDue, due <= now { checkGoing(volume) }
        }
        if let due = evictionDue, due <= now {
            evictionDue = nil
            evictToCap()
        }
        for row in rows.values where row.jobID == nil && row.isActive && !row.awaitingReplay && row.walkable {
            if let due = due(row), due <= now { enqueue(row, priority: .refresh, isRecompute: true) }
        }
        if let due = bumpDue, due <= now { flushBumps() }
        schedule()
        planWake()
    }

    /// Only times `tick` acts on: a grace period already ended (its walk is stopping) or a
    /// retry already due (waiting for a free slot, started when a walk ends) would wake it again
    /// at once, forever.
    private func planWake() {
        let now = clock.now
        var next: Duration?
        func consider(_ time: Duration?) {
            guard let time else { return }
            next = min(next ?? time, time)
        }
        for job in jobs.values where job.isRunning && !job.cancel.isSet { consider(job.graceUntil) }
        for volume in volumes.values {
            consider(volume.coverDue)
            consider(volume.goingCheckDue)
        }
        consider(evictionDue)
        for row in rows.values { consider(wakeTime(of: row, now: now)) }
        consider(bumpDue)
        if let next { wake(at: next) }
    }

    /// After a change to one row (observed, left, walked): only its own times, its volume's
    /// stream change and the last-used batch can come sooner than the wake already planned.
    /// Every other time was planned when it was set, and each wake plans everything again.
    private func planWake(for row: Row?, volume: String? = nil) {
        let now = clock.now
        var next: Duration?
        func consider(_ time: Duration?) {
            guard let time else { return }
            next = min(next ?? time, time)
        }
        if let key = volume ?? row?.volume { consider(volumes[key]?.coverDue) }
        if let row {
            let job = row.jobID.flatMap { jobs[$0] }
            if let job, job.isRunning, !job.cancel.isSet { consider(job.graceUntil) }
            consider(wakeTime(of: row, now: now))
        }
        consider(bumpDue)
        if let next { wake(at: next) }
    }

    /// The row's own time to wake `tick`, both `planWake`s' rule: when it is due (no walk, no
    /// replay awaited), or the retry of a walk waiting for a free slot that is not due yet.
    private func wakeTime(of row: Row, now: Duration) -> Duration? {
        guard row.isActive && row.walkable else { return nil }
        if row.jobID == nil { return row.awaitingReplay ? nil : due(row) }
        if let retry = row.retryAt, retry > now { return retry }
        return nil
    }

    private func wake(at deadline: Duration) {
        if let scheduled = scheduledWake, scheduled <= deadline { return }
        scheduledWake = deadline
        let delay = max(deadline - clock.now, .zero)
        let clock = clock
        Task { [weak self] in
            try? await clock.sleep(for: delay)
            self?.tick()
        }
    }

    // MARK: State

    private struct Observer {
        var priority: SizePriority
        var isActive: Bool
        let onChange: @MainActor (SizeState) -> Void
    }

    /// One observed folder (or a walk still running in its grace period).
    private final class Row {
        let path: String
        var request: SizeRequest
        var observers: [Int: Observer] = [:]
        var state: SizeState = .unknown
        var jobID: Int?
        /// The policy lets it be walked (and watched).
        var walkable = false
        var dirty = false
        var firstDirty: Duration?
        var lastEvent: Duration?
        /// Shown stale until the history since it was last watched has been replayed.
        var awaitingReplay = false
        var minInterval: Duration = .zero
        var lastRecomputeEnd: Duration?
        var lastRecomputeClean = true
        var walkMilliseconds = 0
        var lastWalkStart: Duration?
        var retryAttempt = 0
        var retryAt: Duration?

        init(path: String, request: SizeRequest) {
            self.path = path
            self.request = request
        }

        var volume: String { request.context.key.volume }
        var isActive: Bool { observers.values.contains { $0.isActive } }
        var priority: SizePriority { observers.values.map(\.priority).max() ?? .grace }
    }

    private final class Job {
        let id: Int
        let path: String
        let volume: String
        let slot: String
        let limit: Int
        var priority: SizePriority
        let isNetwork: Bool
        /// A walk of a row that already had a value (backoff applies).
        let isRecompute: Bool
        let cancel = CancelFlag()
        var isRunning = false
        var graceUntil: Duration?
        var startEventID: UInt64 = 0
        /// The volume's state when the walk started (nil: it had gone away), and that state's
        /// generation then: the walk saves something only if both are still current.
        var volumeState: VolumeState?
        var generation = 0
        /// The privacy decisions the walk runs under (the places it may enter), once started.
        var policy: PrivacyPolicy?
        /// The cached totals the walk was offered, with how far each one's changes are known.
        var composable: [String: Checkpoint] = [:]
        /// The changes delivered under the walk that it may or may not count.
        var taint = WalkTaint()
        var lastTaint: Duration?
        /// Wall-clock seconds since 2001 when it started: what it saves is computed as of then.
        var startWallClock = Date().timeIntervalSinceReferenceDate
        var calmBefore = true

        init(
            id: Int, path: String, volume: String, slot: String, limit: Int, priority: SizePriority, isNetwork: Bool,
            isRecompute: Bool
        ) {
            self.id = id
            self.path = path
            self.volume = volume
            self.slot = slot
            self.limit = limit
            self.priority = priority
            self.isNetwork = isNetwork
            self.isRecompute = isRecompute
        }

        /// Whether the walk's result may leave out a change at `path` (event `id`; `recursive`:
        /// anything below it may have changed unseen), which then taints it (§4.6):
        /// - a change in its subtree made after it started (an ID above its start ID): the
        ///   walk may or may not have read it;
        /// - one made before, inside a cached total the walk was offered and known only up to
        ///   an older event: the walk takes that total's old value instead of reading the
        ///   folder (R8). FSEvents' latency delivers such a change during the walk, when rules
        ///   2–3 cannot mark a row the walk has not saved yet (or the save overwrites the mark),
        ///   and a parent's finished replay makes the saved row look known.
        ///
        /// A change made before the walk started in a part it reads itself is counted, so the
        /// replay of a stream made at its start does not taint it. Offered rather than used
        /// totals are checked (what was used is known only at the end): a total offered but
        /// not used, because the walk read that part itself, at worst costs one recompute.
        func mayLeaveOut(_ path: String, id: UInt64, recursive: Bool) -> Bool {
            let inside = FolderPath.isAtOrInside(path, self.path)
            guard inside || (recursive && FolderPath.isAtOrInside(self.path, path)) else { return false }
            if id > startEventID { return true }
            guard !composable.isEmpty else { return false }
            func missed(_ total: Checkpoint) -> Bool { (total.checkedThrough ?? startEventID) < id }
            if inside {
                // The totals holding the change: its folder and those above it, up to the root
                // (never offered: it is what the walk computes).
                var candidate = path
                while candidate != self.path {
                    if let total = composable[candidate], missed(total) { return true }
                    guard let parent = FolderPath.parent(of: candidate) else { break }
                    candidate = parent
                }
            }
            // Anything below may have changed: every total offered there.
            return recursive && composable.contains { FolderPath.isAtOrInside($0.key, path) && missed($0.value) }
        }
    }

    private final class VolumeState {
        let key: String
        let rootPath: String
        /// The volume's root as the file system names it, and the device mounted there when the
        /// state was made (nil: it could not be read).
        let mountPath: String
        let device: dev_t?
        /// Has event history and is local: its rows may be written down.
        let persistent: Bool
        /// A network volume: the folders above its watched paths are not watched for moves.
        let isNetwork: Bool
        /// Its unmount was approved (or its disk disappeared): nothing starts on it until this
        /// time, while it is checked (`checkGoing`); nil otherwise.
        var goingUntil: Duration?
        var goingCheckDue: Duration?
        var goingCheckRunning = false
        /// Raised each time the volume's rows are dropped while this state lives (the event IDs
        /// wrapped): walks started before save nothing.
        var generation = 0
        private let locations: ProtectedLocations
        /// Cached paths (both caches): whether each is in memory only.
        private(set) var cached: [String: Bool] = [:]
        private(set) var children: [String: Set<String>] = [:]
        /// App-data and Full Disk Access places holding rows of this session (the user browsed
        /// inside them; nothing there is written down, §4.5), with how many: only their events
        /// are mapped (§4.6 rule 1). Kept with the index, so a delivery never scans every
        /// cached path for each event.
        private(set) var browsedProtected: [String: Int] = [:]
        var lastProcessed: UInt64?
        /// The paths the stream watches now.
        var cover: [String] = [] {
            didSet { coverRoots = FolderSet(cover) }
        }
        /// The same, for lookups (`isCovered`).
        private(set) var coverRoots = FolderSet([String]())
        /// The places the stream leaves out (`exclusions`).
        var excluded: [String] = []
        /// How each watched place has been watched (see `Watch`): the cover's paths, folders
        /// inside them watched on their own before (they keep their longer watch), and paths
        /// whose history the stream replays again.
        private(set) var watched: [String: Watch] = [:]
        /// The last stream asked for could be made (false: nothing is delivered).
        var streamWorks = true
        var coverDue: Duration?
        /// Observed rows that need a replay before they are trusted.
        var needsReplay: Set<String> = []
        /// (Step-2 review round 2) Folders above rows coming back into view that may have moved
        /// meanwhile (`probeMovesAbove`): the stream watches them too until its replay is done,
        /// so that the history names such a move at their own path (rule 4a). Each with the
        /// event its replay starts after: the oldest checked ID of those rows.
        var probes: [String: UInt64] = [:]
        /// A rename sets the moved folder's change time (APFS) [measured]; on HFS+ it does not,
        /// only its parent's [measured on a `-nobrowse` image] (`probeMovesAbove`).
        var renameSetsChangeTime = false
        /// (Step-2 review round 3) The folders above the watched paths the feed was asked to
        /// watch for moves, and those it watches (rule 6a; `watchMoves`).
        var movesRequested: Set<String> = []
        var movesWatched: Set<String> = []
        /// The highest event ID mapped per folder, for scripts (`sizes wait` after `touch`).
        private(set) var recentEvents: [String: UInt64] = [:]
        /// Events seen this session in each protected place (the most specific one): the
        /// busiest places are left out of the stream first.
        private(set) var placeEvents: [String: Int] = [:]

        /// The events after `from` at or below a place are delivered in order, by the current
        /// stream and those before it without a break; `historyDone` once the replay of those up
        /// to the current stream's creation has arrived.
        struct Watch {
            var from: UInt64
            var historyDone: Bool
        }

        enum History {
            /// Every change since is mapped.
            case known
            /// The current stream is replaying them: known at its HistoryDone.
            case replaying
            /// Not delivered: a replay from that ID is needed (on a volume with history).
            case unknown
        }

        init(
            key: String, rootPath: String, mountPath: String, device: dev_t?, persistent: Bool, isNetwork: Bool,
            locations: ProtectedLocations
        ) {
            self.key = key
            self.rootPath = rootPath
            self.mountPath = mountPath
            self.device = device
            self.persistent = persistent
            self.isNetwork = isNetwork
            self.locations = locations
        }

        func contains(_ path: String) -> Bool { cached[path] != nil }

        // MARK: What is known of the changes

        /// What is known of the changes at or below `path` after event `checked`: from the
        /// watches of `path` and the folders above it (a lookup per level).
        func history(of path: String, after checked: UInt64) -> History {
            var replaying = false
            for place in [path] + FolderPath.ancestors(of: path) {
                guard let watch = watched[place], watch.from <= checked else { continue }
                if watch.historyDone { return .known }
                replaying = true
            }
            return replaying ? .replaying : .unknown
        }

        /// Whether the stream leaves out a place a walk of `root` needs: one holding the root,
        /// or one below it that the walk may enter.
        func leavesOut(_ root: String, entering policy: PrivacyPolicy) -> Bool {
            excluded.contains { place in
                FolderPath.isAtOrInside(root, place)
                    || (FolderPath.isAtOrInside(place, root) && policy.decision(forFolder: place) == .enter)
            }
        }

        /// The paths whose history the current stream is replaying (until its HistoryDone).
        var replaying: [String] { watched.compactMap { $0.value.historyDone ? nil : $0.key } }

        /// A new stream over `desired`, delivering the events after `from` for `entering`:
        /// what stays watched keeps how long it has been (a folder that becomes a root of its
        /// own keeps the watch of the root that held it), and a replay cut short is dropped.
        func rewatch(desired: [String], entering: Set<String>, from: UInt64, historyDone: Bool, watching: Bool) {
            guard watching, !desired.isEmpty else {
                watched = [:]
                return
            }
            let finished = watched.filter { $0.value.historyDone }
            let roots = FolderSet(desired)
            watched = finished.filter { place, _ in roots.holds(place) }
            for root in desired where watched[root] == nil {
                let holding = ([root] + FolderPath.ancestors(of: root)).compactMap { finished[$0] }
                if let longest = holding.min(by: { $0.from < $1.from }) { watched[root] = longest }
            }
            for path in entering { watched[path] = Watch(from: from, historyDone: historyDone) }
        }

        /// The current stream's replay has ended: what it replayed is known from now on. Returns
        /// those paths with the event each replay began after (to record them as checked).
        func finishHistory() -> [(path: String, from: UInt64)] {
            var finished: [(path: String, from: UInt64)] = []
            for (path, watch) in watched where !watch.historyDone {
                watched[path]?.historyDone = true
                finished.append((path, watch.from))
            }
            return finished
        }

        // MARK: Cached paths

        func index(_ path: String, volatile: Bool) {
            let was = cached.updateValue(volatile, forKey: path)
            if volatile != (was == true) { countBrowsed(path, volatile ? 1 : -1) }
            if let parent = FolderPath.parent(of: path) { children[parent, default: []].insert(path) }
        }

        func unindex(subtreeOf root: String, includingRoot: Bool) {
            unindex(cached.keys.filter { FolderPath.isAtOrInside($0, root) && (includingRoot || $0 != root) })
        }

        func unindex(_ paths: some Sequence<String>) {
            for path in paths {
                if cached.removeValue(forKey: path) == true { countBrowsed(path, -1) }
                if let parent = FolderPath.parent(of: path) { children[parent]?.remove(path) }
            }
        }

        func resetIndex() {
            cached = [:]
            children = [:]
            browsedProtected = [:]
        }

        /// Counts a row in memory in every app-data or Full Disk Access place holding it (a
        /// container's own folder, and Containers above it).
        private func countBrowsed(_ path: String, _ delta: Int) {
            var next: String? = path
            while let current = next, let root = locations.root(containing: current) {
                if root.kind == .appData || root.kind == .silent {
                    let count = (browsedProtected[root.path] ?? 0) + delta
                    browsedProtected[root.path] = count > 0 ? count : nil
                }
                next = FolderPath.parent(of: root.path)
            }
        }

        // MARK: Events

        func noteEvent(at path: String, id: UInt64) {
            if recentEvents.count > 4096 { recentEvents = [:] }
            recentEvents[path] = max(recentEvents[path] ?? 0, id)
        }

        func notePlaceEvent(_ place: String) {
            if placeEvents.count > 4096 { placeEvents = [:] }
            placeEvents[place, default: 0] += 1
        }

        /// Events seen at or below `place` (its own count and the places inside it).
        func events(inside place: String) -> Int {
            placeEvents.reduce(0) { FolderPath.isAtOrInside($1.key, place) ? $0 + $1.value : $0 }
        }
    }
}

/// One observer of a folder's size. While it lives (and is not cancelled), the service keeps
/// the size current; `priority` and `isActive` (its window can be seen) steer the work.
@MainActor final class SizeObservation {
    private weak var service: FolderSizeService?
    let path: String
    private let id: Int
    private(set) var isCancelled = false

    var priority: SizePriority {
        didSet { if priority != oldValue { changed() } }
    }

    /// False while the window cannot be seen (occlusion): nothing is started or recomputed for it.
    var isActive = true {
        didSet { if isActive != oldValue { changed() } }
    }

    fileprivate init(service: FolderSizeService, path: String, id: Int, priority: SizePriority, isActive: Bool) {
        self.service = service
        self.path = path
        self.id = id
        self.priority = priority
        self.isActive = isActive
    }

    /// The row left the listing or the window moved on: a walk running for it goes on for the
    /// grace period, in case the user comes back.
    func cancel() { end(immediately: false) }

    /// Calculate all sizes was turned off, the window closed: a walk nobody else observes stops now.
    func cancelNow() { end(immediately: true) }

    var state: SizeState { service?.state(of: path) ?? .unknown }

    private func changed() {
        guard !isCancelled else { return }
        service?.observationChanged(path: path, id: id, priority: priority, isActive: isActive)
    }

    private func end(immediately: Bool) {
        guard !isCancelled else { return }
        isCancelled = true
        service?.observationEnded(path: path, id: id, immediately: immediately)
    }

    isolated deinit {
        end(immediately: false)
    }
}
