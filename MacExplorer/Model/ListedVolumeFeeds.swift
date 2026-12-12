import Darwin
import Foundation
import Synchronization
import os

/// One entry of the mount list, as the kernel caches it.
nonisolated struct MountEntry: Sendable, Equatable {
    let fstype: String
    let flags: UInt32
    let path: String
}

/// The mounted volumes (rule B18). Real: the kernel's cached list, which calls no volume.
nonisolated protocol MountTable: Sendable {
    func list() -> [MountEntry]
    /// Whether `mount` is still the mount point of the volume on `device`: `stat` gives that
    /// device and `statfs` that mount point.
    func isMounted(_ mount: String, device: dev_t) -> Bool
}

nonisolated struct SystemMountTable: MountTable {
    func list() -> [MountEntry] {
        // getfsstat with MNT_NOWAIT: the data getmntinfo(MNT_NOWAIT) returns, in a buffer of our
        // own (getmntinfo's is shared by the whole process).
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let blank = statfs()
        var volumes = Array(repeating: blank, count: Int(count) + 4)
        let read = volumes.withUnsafeMutableBufferPointer { buffer in
            getfsstat(buffer.baseAddress, Int32(MemoryLayout<statfs>.stride * buffer.count), MNT_NOWAIT)
        }
        guard read > 0 else { return [] }
        return volumes.prefix(Int(read)).map { volume in
            MountEntry(fstype: Self.text(volume.f_fstypename), flags: volume.f_flags, path: Self.text(volume.f_mntonname))
        }
    }

    func isMounted(_ mount: String, device: dev_t) -> Bool {
        var info = stat()
        var volume = statfs()
        guard stat(mount, &info) == 0, info.st_dev == device, statfs(mount, &volume) == 0 else { return false }
        return Self.text(volume.f_mntonname).utf8.elementsEqual(mount.utf8)
    }

    private static func text<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// What resolving a mount point told: the volume key its rows use, whether it is a listed
/// volume (FAT or exFAT without persistent IDs), and its device.
nonisolated struct ResolvedVolume: Sendable, Equatable {
    let key: String
    let listed: Bool
    let device: dev_t
}

/// The quiet and cap timers' clock (rule B18). Real: the wall clock and dispatch timers.
nonisolated protocol FeedClock: Sendable {
    func now() -> Double
    /// Runs `body` on `queue` after `delay` seconds, unless cancelled first.
    func after(_ delay: Double, on queue: DispatchQueue, _ body: @escaping @Sendable () -> Void) -> any FeedTimer
}

nonisolated protocol FeedTimer: Sendable {
    func cancel()
}

nonisolated struct SystemFeedClock: FeedClock {
    func now() -> Double { Date().timeIntervalSince1970 }

    func after(_ delay: Double, on queue: DispatchQueue, _ body: @escaping @Sendable () -> Void) -> any FeedTimer {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + max(0, delay), leeway: .milliseconds(20))
        source.setEventHandler(handler: body)
        source.resume()
        return DispatchFeedTimer(source: source)
    }
}

private nonisolated final class DispatchFeedTimer: FeedTimer, @unchecked Sendable {
    let source: any DispatchSourceTimer
    init(source: any DispatchSourceTimer) { self.source = source }
    func cancel() { source.cancel() }
}

/// One listed volume's feed (rule B18): its stream, its buffer of events, its timer, and what
/// it did. The delivery queue appends to the buffer behind the lock; nothing else runs there.
nonisolated final class VolumeFeed: @unchecked Sendable {
    let volume: String
    let mount: String
    let device: dev_t
    let probe: any FeedProbe
    let parser: FolderEventParser
    /// Set when the feed stops: no plan or early marking starts after.
    let cancel = CancelFlag()

    struct State {
        var buffer = FeedBuffer()
        var timer: (any FeedTimer)?
        var burstStart: Double?
        var planning = false
        var again = false
        var stopped = false
        var drops = 0
        var history: Bool?
        var plans = 0
        var writes = 0
        var moved = 0
        var restored = 0
        var outside = 0
        var marked = 0
        /// The flag of the plan or early marking run under way: the feed's stop and an eject's
        /// approval (`WalkRegistry`) set it, and the run stops at its next look.
        var run: CancelFlag?
        /// An eject's approval came: until then no plan and no early marking starts on the
        /// volume, which may be being unmounted (sticks F5). Nil: not held.
        var heldUntil: Double?
        var holdTimer: (any FeedTimer)?
        /// A plan was put off, or stopped, by the hold or the eject: one runs when it ends and the
        /// volume is still mounted (sticks F4). `markAfterHold`: early marking too.
        var afterHold = false
        var markAfterHold = false
        /// The id of the latest event delivered (0: none yet).
        var lastEventID: UInt64 = 0
        /// The stream was stopped at an eject's approval: started again from this event id when
        /// the hold ends with the volume still mounted (follow re-check R3). Nil: not paused.
        var resumeFrom: UInt64?
        /// A stream started again from `resumeFrom` replays what came meanwhile: planned at its
        /// HistoryDone, as a start's replay is.
        var resuming = false
        /// The stream was stopped for an eject that failed: the next plan first looks for the
        /// renames fseventsd did not give (`FeedFollowing.gapRenames`, follow re-check R5).
        var scanGap = false
    }

    let state = Mutex(State())
    /// Main only.
    var token: FolderEventStreamToken?
    /// Used on the work queue only.
    var reader: FeedRowReader?

    init(volume: String, mount: String, device: dev_t, probe: any FeedProbe) {
        self.volume = volume
        self.mount = mount
        self.device = device
        self.probe = probe
        parser = FolderEventParser(mount: mount)
    }

    /// A flag for one run on the volume, set at once when the feed has stopped.
    func newRun() -> CancelFlag {
        let flag = CancelFlag()
        state.withLock { state in
            state.run = flag
            if state.stopped { flag.set() }
        }
        if cancel.isSet { flag.set() }
        return flag
    }
}

/// What `feeds` prints for one volume.
nonisolated struct FeedStatus: Sendable {
    let volume: String
    let mount: String
    let state: String
    let history: Bool?
    let replayed: Int
    let pending: Int
    let plans: Int
    let writes: Int
    let moved: Int
    let restored: Int
    let drops: Int
    let droppedPaths: Int
    let marked: Int
}

/// Rule B18: one FSEvents stream per mounted FAT or exFAT volume, started at the mount's
/// history. A burst of folder renames is planned once it is quiet (0.5 s, at most 5 s after it
/// began), off the main thread, and written on main. Rule B17 runs after each start's replay.
/// Nothing runs for any other volume, and nothing about the stream is stored.
@MainActor
final class ListedVolumeFeeds {
    /// The quiet a burst needs before its plan, and the most a burst waits.
    nonisolated static let quiet = 0.5
    nonisolated static let cap = 5.0
    nonisolated static let latency = 0.2
    /// Early marking reads and writes this many rows at a time.
    nonisolated static let chunk = 2000
    /// Sticks F2: a stream made before fseventsd has the device's history (its UUID) can hear
    /// nothing for the whole mount. A feed started without one asks again this often, for
    /// `historyWait` seconds, and starts again from the mount's history once it has one.
    nonisolated static let historyPoll = 0.25
    nonisolated static let historyWait = 5.0
    /// Sticks F4, F5: after an eject's approval a feed starts no plan and no early marking for
    /// this long, longer than an unmount attempt on a busy stick (hdiutil tried for about 10 s);
    /// then, if the volume is still mounted, what was put off runs.
    nonisolated static let ejectHold = 12.0

    private let store: FolderSettingsStore
    private let source: any FolderEventSource
    private let mounts: any MountTable
    private let resolver: @Sendable (String) -> ResolvedVolume?
    private let makeProbe: @Sendable (String, dev_t) -> any FeedProbe
    private let admits: @Sendable (String) -> Bool
    private let flushWindows: @MainActor (String, String) -> Void
    private let clock: any FeedClock
    private let registry: WalkRegistry

    private let historyWait: Double
    private let ejectHold: Double

    private let deliveryQueue = DispatchQueue(label: "MacExplorer.feed.delivery", qos: .utility)
    private let workQueue = DispatchQueue(label: "MacExplorer.feed.work", qos: .utility)
    /// Starts and the checks after a wake: they call the volume and fseventsd, never on main
    /// (code F3), nor on the work queue behind a long plan.
    private let startQueue = DispatchQueue(label: "MacExplorer.feed.start", qos: .utility)
    private var feeds: [String: VolumeFeed] = [:]
    /// Starts and wake checks under way (`isSettled`).
    private var checking = 0
    private var stopped = false
    private var discovering = false
    private var discoverAgain = false
    /// Plans and early marking runs under way (`settleNowForTesting`, `isSettled`).
    private var running = 0

    init(
        store: FolderSettingsStore, source: any FolderEventSource = FSEventsFolderEventSource(),
        mounts: any MountTable = SystemMountTable(),
        resolver: @escaping @Sendable (String) -> ResolvedVolume? = ListedVolumeFeeds.resolve,
        probe: @escaping @Sendable (String, dev_t) -> any FeedProbe = { VolumeFeedProbe(mount: $0, device: $1) },
        admits: @escaping @Sendable (String) -> Bool = { _ in true },
        flushWindows: @escaping @MainActor (String, String) -> Void = { _, _ in },
        clock: any FeedClock = SystemFeedClock(), registry: WalkRegistry = .shared,
        historyWait: Double = ListedVolumeFeeds.historyWait, ejectHold: Double = ListedVolumeFeeds.ejectHold
    ) {
        self.store = store
        self.source = source
        self.mounts = mounts
        self.resolver = resolver
        makeProbe = probe
        self.admits = admits
        self.flushWindows = flushWindows
        self.clock = clock
        self.registry = registry
        self.historyWait = historyWait
        self.ejectHold = ejectHold
        registry.observeGoing { [weak self] path in
            Task { @MainActor in self?.volumeGoing(path) }
        }
        store.onPathKeyedMoves = { [weak self] volume in self?.windowsMoved(on: volume) }
        store.placeNow = { [weak self] volume, inode, birth, offset, lastAt in
            self?.placeNow(volume, inode: inode, birth: birth, keptAt: offset, lastAt: lastAt)
        }
        store.arrivedByRename = { [weak self] volume, inode, key, rowWasAt, wait in
            self?.arrivedByRename(volume, inode: inode, at: key, rowWasAt: rowWasAt, waitingUpTo: wait)
        }
    }

    /// The real resolution, on the work queue: a listed volume's key, its device.
    nonisolated static func resolve(_ mount: String) -> ResolvedVolume? {
        guard let identity = FolderIdentity.resolve(URL(fileURLWithPath: mount, isDirectory: true)) else { return nil }
        var info = stat()
        guard stat(mount, &info) == 0 else { return nil }
        return ResolvedVolume(
            key: identity.key.volume, listed: identity.keyedByListing && !identity.supportsPersistentIDs, device: info.st_dev)
    }

    /// Which mounts a run may follow: a scripted run only those inside `feedRoot`, and none
    /// without it (so no scripted run streams a volume it did not make).
    nonisolated static func admits(_ mount: String, scripted: Bool, feedRoot: String?) -> Bool {
        guard scripted else { return true }
        guard let feedRoot else { return false }
        return FolderPath.isAtOrInside(FolderPath.normalised(mount), FolderPath.normalised(feedRoot))
            && FolderPath.normalised(mount) != FolderPath.normalised(feedRoot)
    }

    // MARK: Lifecycle

    func start() {
        stopped = false
        discover()
    }

    /// Quit: every stream stops, pending events are dropped.
    func stop() {
        stopped = true
        for feed in Array(feeds.values) { stopFeed(feed) }
    }

    /// A volume was mounted (after `FolderSpelling.forgetAll`).
    func volumeMounted() { discover() }

    /// A volume was unmounted, or renamed: its feed stops, and the mounts are looked at again
    /// (a feed that stopped for a shared key may start).
    func volumeUnmounted(at path: String?) {
        for feed in Array(feeds.values) where path == nil || FolderPath.normalised(feed.mount) == FolderPath.normalised(path!) {
            stopFeed(feed)
        }
        discover()
    }

    func volumeRenamed(from old: String?, to new: String?) {
        for feed in Array(feeds.values) {
            let mount = FolderPath.normalised(feed.mount)
            if old.map({ FolderPath.normalised($0) == mount }) ?? true || new.map({ FolderPath.normalised($0) == mount }) ?? false {
                stopFeed(feed)
            }
        }
        discover()
    }

    /// After a wake: a feed whose volume changed under it stops. Nothing else. The volumes are
    /// looked at off the main thread (code F3).
    func woke() {
        let looked = Array(feeds.values)
        guard !looked.isEmpty else { return }
        let mounts = self.mounts
        checking += 1
        startQueue.async { [weak self] in
            let changed = looked.filter { !mounts.isMounted($0.mount, device: $0.device) }
            Task { @MainActor in self?.wokeChecked(changed) }
        }
    }

    private func wokeChecked(_ changed: [VolumeFeed]) {
        checking -= 1
        var stoppedOne = false
        for feed in changed where feeds[feed.volume] === feed {
            stopFeed(feed)
            stoppedOne = true
        }
        if stoppedOne { discover() }
    }

    private func discover() {
        guard !stopped else { return }
        if discovering {
            discoverAgain = true
            return
        }
        discovering = true
        let mounts = self.mounts
        let resolver = self.resolver
        let admits = self.admits
        Task { @MainActor in
            let found = await work { () -> [(mount: String, volume: ResolvedVolume)] in
                // The cached list, filtered by type first: no other volume is looked at.
                let candidates = mounts.list().filter { entry in
                    (entry.fstype == "msdos" || entry.fstype == "exfat") && entry.flags & UInt32(MNT_LOCAL) != 0
                        && entry.flags & UInt32(MNT_RDONLY) == 0 && admits(entry.path)
                }
                return candidates.compactMap { entry in
                    resolver(entry.path).flatMap { $0.listed ? (entry.path, $0) : nil }
                }
            }
            discovering = false
            if !stopped { use(found) }
            if discoverAgain {
                discoverAgain = false
                discover()
            }
        }
    }

    private func use(_ found: [(mount: String, volume: ResolvedVolume)]) {
        // While two volumes share a key, neither has a feed: their rows are one set.
        let counts = Dictionary(grouping: found, by: \.volume.key).mapValues(\.count)
        let wanted = found.filter { counts[$0.volume.key] == 1 }
        for feed in Array(feeds.values) {
            let still = wanted.contains { $0.volume.key == feed.volume && $0.mount == feed.mount && $0.volume.device == feed.device }
            if !still { stopFeed(feed) }
        }
        for candidate in wanted where feeds[candidate.volume.key] == nil {
            startFeed(candidate.mount, candidate.volume)
        }
    }

    /// Records the feed at once (on main: `use` starts no second one, and its stop cancels the
    /// start; rows are followed from now on, as the stream starts at the mount's history), then
    /// starts its stream on the start queue (code F3).
    private func startFeed(_ mount: String, _ volume: ResolvedVolume) {
        guard let databaseFile = store.databaseFile else { return }
        let feed = VolumeFeed(volume: volume.key, mount: mount, device: volume.device, probe: makeProbe(mount, volume.device))
        feeds[volume.key] = feed
        store.setFeedFollowing(volume.key, true)
        checking += 1
        let source = self.source
        let mounts = self.mounts
        let deliveryQueue = self.deliveryQueue
        let workQueue = self.workQueue
        let deliver = delivery(to: feed)
        startQueue.async { [weak self] in
            let started = Self.openStream(
                feed, databaseFile: databaseFile, source: source, mounts: mounts, deliveryQueue: deliveryQueue,
                workQueue: workQueue, deliver: deliver)
            Task { @MainActor in self?.started(feed, started) }
        }
    }

    private func delivery(to feed: VolumeFeed) -> @Sendable ([RawFolderEvent]) -> Void {
        { [weak self, weak feed] events in
            guard let feed else { return }
            self?.deliver(events, to: feed)
        }
    }

    /// On the start queue: asks for the device's history, opens the feed's reader, starts the
    /// stream from the mount's history, and checks the volume did not change meanwhile.
    private nonisolated static func openStream(
        _ feed: VolumeFeed, databaseFile: String, source: any FolderEventSource, mounts: any MountTable,
        deliveryQueue: DispatchQueue, workQueue: DispatchQueue, deliver: @escaping @Sendable ([RawFolderEvent]) -> Void
    ) -> (token: FolderEventStreamToken, history: Bool)? {
        guard !feed.cancel.isSet else { return nil }
        let history = source.historyUUID(device: feed.device) != nil
        // Queued before the stream starts: the first plan, on the same queue, finds it open.
        workQueue.async {
            if !feed.cancel.isSet { feed.reader = try? FeedRowReader(path: databaseFile) }
        }
        guard
            let token = source.start(
                device: feed.device, mount: feed.mount, since: 0, latency: latency, queue: deliveryQueue, deliver: deliver)
        else { return nil }
        // The volume may have changed between the look and the start.
        guard mounts.isMounted(feed.mount, device: feed.device) else {
            deliveryQueue.sync { source.stop(token) }
            Log.settings.info("Feed not started: the volume changed as it started")
            return nil
        }
        return (token, history)
    }

    private func started(_ feed: VolumeFeed, _ started: (token: FolderEventStreamToken, history: Bool)?) {
        checking -= 1
        guard let started else {
            if feeds[feed.volume] === feed { stopFeed(feed) }
            return
        }
        guard feeds[feed.volume] === feed, !feed.cancel.isSet else {
            // Stopped while it started.
            let source = self.source
            deliveryQueue.sync { source.stop(started.token) }
            workQueue.async {
                feed.reader?.close()
                feed.reader = nil
            }
            return
        }
        feed.token = started.token
        feed.state.withLock { $0.history = started.history }
        if !started.history { watchHistory(of: feed) }
    }

    /// Sticks F2: asks for the history of a feed started without one, every `historyPoll`
    /// seconds for `historyWait` seconds. Once there is one, the feed starts again from the
    /// mount's history, which holds what happened meanwhile. Without one by then, the feed
    /// keeps the stream it has (a mount fseventsd keeps no history for).
    private func watchHistory(of feed: VolumeFeed) {
        let polls = Int((historyWait / Self.historyPoll).rounded(.up))
        Self.askHistory(of: feed, source: source, left: polls, on: startQueue) { [weak self] in
            Task { @MainActor in self?.historyCame(for: feed) }
        }
    }

    private nonisolated static func askHistory(
        of feed: VolumeFeed, source: any FolderEventSource, left: Int, on queue: DispatchQueue,
        found: @escaping @Sendable () -> Void
    ) {
        guard left > 0 else { return }
        queue.asyncAfter(deadline: .now() + historyPoll) {
            guard !feed.cancel.isSet else { return }
            if source.historyUUID(device: feed.device) != nil {
                found()
            } else {
                askHistory(of: feed, source: source, left: left - 1, on: queue, found: found)
            }
        }
    }

    /// The feed starts again from the mount's history. The volume stays followed: the rows
    /// windows' moves displaced meanwhile are kept for the new stream, whose replay holds the
    /// renames that place them [code re-check N1].
    private func historyCame(for feed: VolumeFeed) {
        guard !stopped, feeds[feed.volume] === feed, feed.token != nil else { return }
        Log.settings.info("Feed restarted on \(feed.volume, privacy: .public): its history came after its start")
        stopFeed(feed, keepingDisplaced: true)
        startFeed(feed.mount, ResolvedVolume(key: feed.volume, listed: true, device: feed.device))
    }

    // MARK: Ejects (sticks F4, F5)

    /// An eject's approval for a volume (`WalkRegistry.cancelWalks`): its feed starts no plan
    /// and no early marking for `ejectHold` seconds (a later approval holds it longer), and its
    /// stream stops. A stream fseventsd serves during the unmount slowed another process's
    /// renames on the volume and made the unmount fail: with the feed, 5 ejects of 5 failed
    /// during a burst of 3,000 renames on FAT32, without it 1 of 5 [follow re-check R3]. If the
    /// volume stays, the stream starts again from its latest event (`endHold`).
    private func volumeGoing(_ path: String) {
        let volume = FolderPath.normalised(path)
        for feed in feeds.values where FolderPath.normalised(feed.mount) == volume {
            pauseStream(feed)
            let until = clock.now() + ejectHold
            // A burst whose timer is armed is planned at the hold's end without a flag of its
            // own: its entries are still in the buffer (kept a minute), the stream just stopped
            // left `scanGap`, and a stream starting again plans at its HistoryDone [re-check 3,
            // code F6: the flag set here was never needed, mutation R49].
            feed.state.withLock { state in
                state.heldUntil = until
                if let timer = state.timer {
                    timer.cancel()
                    state.timer = nil
                    state.burstStart = nil
                }
            }
            // A later approval replaces the timer; one that fires for an older hold does nothing.
            let timer = clock.after(ejectHold, on: deliveryQueue) { [weak self] in self?.holdLapsed(feed, until: until) }
            feed.state.withLock { state in
                state.holdTimer?.cancel()
                state.holdTimer = timer
            }
        }
    }

    private nonisolated func holdLapsed(_ feed: VolumeFeed, until: Double) {
        let current = feed.state.withLock { !$0.stopped && $0.heldUntil == until }
        guard current else { return }
        Task { @MainActor [weak self] in await self?.endHold(feed, until: until) }
    }

    /// The hold is over: a volume gone is let go of; one still mounted (its unmount failed or
    /// was refused) runs what was put off.
    private func endHold(_ feed: VolumeFeed, until: Double) async {
        guard feeds[feed.volume] === feed else { return }
        let mounts = self.mounts
        checking += 1
        let mounted = await withCheckedContinuation { continuation in
            startQueue.async { continuation.resume(returning: mounts.isMounted(feed.mount, device: feed.device)) }
        }
        checking -= 1
        guard feeds[feed.volume] === feed else { return }
        let (current, plan, mark) = feed.state.withLock { state -> (Bool, Bool, Bool) in
            guard state.heldUntil == until else { return (false, false, false) }
            state.heldUntil = nil
            state.holdTimer = nil
            defer {
                state.afterHold = false
                state.markAfterHold = false
            }
            return (true, state.afterHold || state.scanGap || !state.buffer.entries.isEmpty, state.markAfterHold)
        }
        guard current else { return }
        guard mounted else {
            volumeUnmounted(at: feed.mount)
            return
        }
        // Its unmount failed or was refused: walks and plans may open it again, and its stream
        // starts again from where it stopped (fseventsd's history holds what came meanwhile).
        registry.volumeSettled(feed.mount)
        resumeStream(feed)
        guard plan || mark else { return }
        let starts = feed.state.withLock { state -> Bool in
            if state.planning {
                state.again = true
                return false
            }
            state.planning = true
            return true
        }
        if starts { await self.plan(feed, thenMark: mark) }
    }

    /// Stops `feed`'s stream (at an eject's approval), remembering where to start it again: the
    /// latest event delivered, or during the replay the start of the history if none was.
    private func pauseStream(_ feed: VolumeFeed) {
        guard let token = feed.token else { return }
        feed.token = nil
        let source = self.source
        let current = source.currentEventID()
        deliveryQueue.sync { source.stop(token) }
        feed.state.withLock { state in
            if state.resumeFrom == nil {
                state.resumeFrom = state.buffer.replaying || state.lastEventID > 0 ? state.lastEventID : current
            }
            state.scanGap = true
        }
    }

    /// Starts a paused stream again, from its event id, on the start queue (code F3).
    private func resumeStream(_ feed: VolumeFeed) {
        guard feed.token == nil, let since = feed.state.withLock({ $0.resumeFrom }) else { return }
        let source = self.source
        let deliveryQueue = self.deliveryQueue
        let deliver = delivery(to: feed)
        feed.state.withLock { $0.resuming = true }
        checking += 1
        startQueue.async { [weak self] in
            let token = feed.cancel.isSet
                ? nil
                : source.start(
                    device: feed.device, mount: feed.mount, since: since, latency: Self.latency, queue: deliveryQueue,
                    deliver: deliver)
            Task { @MainActor in
                guard let self else { return }
                self.checking -= 1
                guard let token else {
                    feed.state.withLock { $0.resuming = false }
                    return
                }
                guard self.feeds[feed.volume] === feed, !feed.cancel.isSet, feed.token == nil,
                    feed.state.withLock({ $0.heldUntil == nil })
                else {
                    deliveryQueue.sync { source.stop(token) }
                    feed.state.withLock { $0.resuming = false }
                    return
                }
                feed.token = token
                feed.state.withLock { $0.resumeFrom = nil }
                // Its replay may have come already: planned at its end, or now.
                Log.settings.info("Feed resumed on \(feed.volume, privacy: .public) from event \(since, privacy: .public)")
            }
        }
    }

    // MARK: Quit (follow re-check R6)

    /// How long a quit waits, at most, for the feeds to place what windows' moves displaced.
    nonisolated static let quitWait = 4.0
    /// A quit ends an eject's hold this long after the approval, the volume still mounted:
    /// hdiutil tried for about 10 s with no new approval, so the attempt is over.
    nonisolated static let quitAfterApproval = 10.5

    /// Whether a feed has work a quit would lose: displaced rows, a burst not yet planned, a plan
    /// under way, or what an eject's hold put off once the attempt is over.
    var hasPendingWork: Bool {
        let now = clock.now()
        return feeds.values.contains { feed in
            if let held = feed.state.withLock({ $0.heldUntil }) {
                return now >= held - ejectHold + Self.quitAfterApproval
                    && feed.state.withLock { $0.resumeFrom != nil || $0.afterHold || !$0.buffer.entries.isEmpty }
            }
            return (feed.token != nil && hasPlaceableDisplaced(feed))
                || feed.state.withLock { $0.timer != nil || $0.planning || $0.resuming || $0.scanGap }
        }
    }

    /// Whether `feed`'s volume has displaced rows (rule W2) a plan may still place: not those
    /// whose folder the feed heard deleted (removed, and not renamed since). A window's folder
    /// renamed onto the name of a folder deleted just before displaces that folder's row, which
    /// no plan can place, and the quit waited its whole 4 s for it [re-check 3, code F8: 4.07 s
    /// on FAT32 and exFAT; check4 0.02 s].
    private func hasPlaceableDisplaced(_ feed: VolumeFeed) -> Bool {
        let rows = store.displacedRows(on: feed.volume)
        guard !rows.isEmpty else { return false }
        return feed.state.withLock { state in
            rows.contains { row in
                let inode = UInt64(bitPattern: row.mark)
                return !state.buffer.wasRemoved(inode) || state.buffer.latestRename(of: inode) != nil
            }
        }
    }

    /// At a quit, before anything is decided: each stream hands over what fseventsd still holds
    /// (`FSEventStreamFlushSync`), then whether a feed has work the quit would lose. Under load
    /// the feed heard nothing of a swap for 9 s, and the quit lost its rows [follow re-check R6].
    func flushForQuit() -> Bool {
        for feed in feeds.values {
            if let token = feed.token { source.flush(token) }
        }
        deliveryQueue.sync {}
        return hasPendingWork
    }

    /// Before quitting: each stream delivers what it holds back, and the bursts are planned at
    /// once, until no displaced row is left (they are kept in memory only) or `seconds` pass.
    /// Under load fseventsd delivered a burst 9 s late, after the quit, and the rows its plan
    /// would have placed were lost [follow re-check R6, 1 run of 21 at load 29].
    func finish(within seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        // An eject that failed more than 10 s ago: its hold ends now, and what it put off runs
        // (follow re-check R5: a quit 11.5 s after a failed eject lost the moves made after it).
        let now = clock.now()
        for feed in Array(feeds.values) {
            guard let held = feed.state.withLock({ $0.heldUntil }), now >= held - ejectHold + Self.quitAfterApproval
            else { continue }
            feed.state.withLock { $0.holdTimer?.cancel() }
            await endHold(feed, until: held)
        }
        var lastFlush = Date.distantPast
        while Date() < end {
            if Date().timeIntervalSince(lastFlush) >= 0.5 {
                lastFlush = Date()
                for feed in feeds.values { if let token = feed.token { source.flush(token) } }
            }
            deliveryQueue.sync {}
            for feed in Array(feeds.values) {
                let armed = feed.state.withLock { state -> Bool in
                    guard let timer = state.timer, state.heldUntil == nil else { return false }
                    timer.cancel()
                    return true
                }
                if armed { deliveryQueue.sync { quietFired(feed) } }
            }
            let waiting = checking > 0 || running > 0 || feeds.values.contains { feed in
                feed.state.withLock { $0.heldUntil == nil && ($0.planning || $0.timer != nil || $0.resuming) }
                    || (feed.token != nil && hasPlaceableDisplaced(feed))
            }
            if !waiting { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        Log.settings.info("Quit: the feeds did not finish in \(seconds, privacy: .public) s")
    }

    /// `keepingDisplaced`: a new feed of the volume starts at once (on main, before anything
    /// else runs): the store keeps following it, with its displaced rows.
    private func stopFeed(_ feed: VolumeFeed, keepingDisplaced: Bool = false) {
        if feeds[feed.volume] === feed { feeds[feed.volume] = nil }
        feed.cancel.set()
        feed.state.withLock { state in
            state.run?.set()
            state.stopped = true
            state.timer?.cancel()
            state.timer = nil
            state.holdTimer?.cancel()
            state.holdTimer = nil
            _ = state.buffer.drop()
        }
        if let token = feed.token {
            feed.token = nil
            let source = self.source
            deliveryQueue.sync { source.stop(token) }
        }
        if feeds[feed.volume] == nil, !keepingDisplaced { store.setFeedFollowing(feed.volume, false) }
        workQueue.async {
            feed.reader?.close()
            feed.reader = nil
        }
    }

    // MARK: Delivery queue

    private nonisolated func deliver(_ events: [RawFolderEvent], to feed: VolumeFeed) {
        let now = clock.now()
        var historyDone = false
        var resumed = false
        var gone = false
        feed.state.withLock { state in
            guard !state.stopped else { return }
            state.buffer.prune(now: now)
            for event in events {
                state.lastEventID = max(state.lastEventID, event.id)
                if state.resuming, event.flags & FolderEventParser.historyDone != 0 {
                    state.resuming = false
                    // During the start's own replay, its HistoryDone plans it all.
                    if !state.buffer.replaying { resumed = true }
                }
                switch state.buffer.add(feed.parser.parse(event, arrival: now), now: now) {
                case .kept:
                    if state.planning { state.again = true } else { arm(&state, feed, now: now) }
                case .historyDone:
                    historyDone = true
                case .dropped:
                    // A plan in flight is discarded at its write (`drops` moved).
                    state.drops += 1
                    state.timer?.cancel()
                    state.timer = nil
                    state.burstStart = nil
                case .gone:
                    gone = true
                case .outside:
                    state.outside += 1
                case .none:
                    break
                }
            }
            if historyDone || resumed {
                state.timer?.cancel()
                state.timer = nil
                state.burstStart = nil
                if state.planning {
                    state.again = true
                    resumed = false
                } else {
                    state.planning = true
                }
            }
        }
        if gone {
            Task { @MainActor [weak self] in self?.volumeUnmounted(at: feed.mount) }
        } else if historyDone {
            Task { @MainActor [weak self] in await self?.plan(feed, thenMark: true) }
        } else if resumed {
            Task { @MainActor [weak self] in await self?.plan(feed, thenMark: false) }
        }
    }

    /// Arms the quiet timer: 0.5 s after the last entry, at most 5 s after the burst began.
    private nonisolated func arm(_ state: inout VolumeFeed.State, _ feed: VolumeFeed, now: Double) {
        let start = state.burstStart ?? now
        state.burstStart = start
        let delay = max(0, min(Self.quiet, start + Self.cap - now))
        state.timer?.cancel()
        state.timer = clock.after(delay, on: deliveryQueue) { [weak self] in self?.quietFired(feed) }
    }

    private nonisolated func quietFired(_ feed: VolumeFeed) {
        let starts = feed.state.withLock { state -> Bool in
            state.timer = nil
            state.burstStart = nil
            guard !state.stopped else { return false }
            // The volume may be being unmounted: the plan waits for the hold's end.
            if state.heldUntil != nil {
                state.afterHold = true
                return false
            }
            if state.planning {
                state.again = true
                return false
            }
            state.planning = true
            return true
        }
        if starts { Task { @MainActor [weak self] in await self?.plan(feed, thenMark: false) } }
    }

    /// A window moved rows on `volume`: the feed plans again if it holds events or displaced rows.
    private func windowsMoved(on volume: String) {
        guard let feed = feeds[volume] else { return }
        let displaced = !store.displacedRows(on: volume).isEmpty
        let now = clock.now()
        deliveryQueue.async { [weak self] in
            guard let self else { return }
            feed.state.withLock { state in
                guard !state.stopped, !state.buffer.replaying else { return }
                state.buffer.prune(now: now)
                guard displaced || !state.buffer.entries.isEmpty else { return }
                if state.planning { state.again = true } else { self.arm(&state, feed, now: now) }
            }
        }
    }

    // MARK: Plans

    private func work<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            workQueue.async { continuation.resume(returning: body()) }
        }
    }

    /// One plan of `feed`'s buffer, then its write; after the replay's, early marking.
    private func plan(_ feed: VolumeFeed, thenMark: Bool) async {
        running += 1
        defer { running -= 1 }
        // An eject's approval came: nothing opens the volume until the hold's end.
        let held = feed.state.withLock { state -> Bool in
            guard state.heldUntil != nil else { return false }
            state.afterHold = true
            if thenMark { state.markAfterHold = true }
            return true
        }
        if !held, feeds[feed.volume] === feed, !feed.cancel.isSet {
            await planOnce(feed)
            if thenMark, feeds[feed.volume] === feed { await markEarly(feed) }
        }
        let now = clock.now()
        feed.state.withLock { state in
            state.planning = false
            guard !state.stopped, state.again else { return }
            state.again = false
            arm(&state, feed, now: now)
        }
    }

    /// After an eject that failed: the renames made while the stream was stopped, found by
    /// looking (`FeedFollowing.gapRenames`), join the buffer as fseventsd would have given them,
    /// after every event it gave (follow re-check R5). An eject meanwhile: looked for again later.
    private func scanGap(_ feed: VolumeFeed) async {
        let volume = feed.volume
        let heard = feed.state.withLock { state in Set(state.buffer.entries.map(\.fileID)) }
        let registry = self.registry
        let flag = feed.newRun()
        let found = await work { () -> [(inode: UInt64, old: String, new: String)] in
            let token = registry.enter(path: feed.mount, cancel: flag)
            defer { registry.leave(token) }
            guard let reader = feed.reader, let rows = try? reader.rows(on: volume) else { return [] }
            return FeedFollowing.gapRenames(rows: rows, skipping: heard, probe: feed.probe, cancel: flag)
        }
        guard !flag.isSet, feeds[volume] === feed else { return }
        let now = clock.now()
        let flags = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag
        feed.state.withLock { state in
            state.scanGap = false
            var id = state.lastEventID
            for gap in found {
                for path in [gap.old, gap.new] {
                    id += 1
                    _ = state.buffer.add(.kept(FolderEvent(id: id, path: path, fileID: gap.inode, flags: flags, arrival: now)), now: now)
                }
            }
        }
        if !found.isEmpty {
            Log.settings.info("Feed on \(volume, privacy: .public): \(found.count, privacy: .public) renames found after a failed eject")
        }
    }

    private func planOnce(_ feed: VolumeFeed) async {
        if feed.state.withLock({ $0.scanGap }) { await scanGap(feed) }
        let now = clock.now()
        let (entries, removed, made, drops) = feed.state.withLock { state in
            state.buffer.prune(now: now)
            state.plans += 1
            return (state.buffer.entries, state.buffer.removed, state.buffer.made, state.drops)
        }
        let volume = feed.volume
        if !entries.isEmpty { await markGoneRowsTaken(feed, entries: entries, removed: removed, made: made) }
        // Steps 0 and 1: strings only, no disk. Nothing relevant: no flush, no write.
        let before = store.displacedRows(on: volume)
        let relevant = await work { () -> Bool in
            guard let reader = feed.reader, let rows = try? reader.rows(on: volume) else { return false }
            let gone = (try? reader.goneRows(on: volume)) ?? []
            return !FeedFollowing.relevance(entries: entries, keys: (rows + before).map(\.key) + gone.map(\.key)).isEmpty
        }
        guard relevant, feeds[volume] === feed else { return }
        // Step 2: the windows tell their moves first; then the rows as they left them.
        flushWindows(volume, feed.mount)
        let displaced = store.displacedRows(on: volume)
        let registry = self.registry
        let flag = feed.newRun()
        let result = await work { () -> FeedPlanResult? in
            let token = registry.enter(path: feed.mount, cancel: flag)
            defer { registry.leave(token) }
            guard let reader = feed.reader, let rows = try? reader.rows(on: volume) else { return nil }
            let gone = (try? reader.goneRows(on: volume)) ?? []
            return try? FeedFollowing.plan(
                entries: entries, rows: rows + displaced, gone: gone, removed: removed, made: made, probe: feed.probe,
                cancel: flag
            ) { try reader.occupants(on: volume, at: $0) }
        }
        // A drop since the snapshot, a stop, a restart or an eject: the plan is discarded. After
        // an eject's approval it runs again once the hold is over, if the volume stayed (F4).
        guard let result, feeds[volume] === feed, !flag.isSet,
            feed.state.withLock({ $0.drops == drops && !$0.stopped })
        else {
            if flag.isSet { feed.state.withLock { $0.afterHold = true } }
            return
        }
        let outcome = store.applyFeedPlan(
            FeedPlan(
                volume: volume, mount: feed.mount, moves: result.moves, replaced: result.replaced,
                goneMoves: result.goneMoves))
        switch outcome {
        case .written(let moved, let restored):
            feed.state.withLock { state in
                if moved + restored > 0 { state.writes += 1 }
                state.moved += moved
                state.restored += restored
            }
        case .retry:
            await store.waitUntilBatchesEnd()
            feed.state.withLock { $0.again = true }
        case .discarded:
            break
        }
    }

    /// Rule B17, after the replay's write: rows of folders standing at their keys get a stamp.
    private func markEarly(_ feed: VolumeFeed) async {
        let volume = feed.volume
        let memo = ListingMemo()
        let registry = self.registry
        var written = 0
        var stoppedByEject = false
        for unmarked in [true, false] {
            var cursor: Int64 = 0
            while feeds[volume] === feed, !feed.cancel.isSet, !stoppedByEject {
                let now = clock.now()
                let recent = feed.state.withLock { state in
                    state.buffer.prune(now: now)
                    return state.buffer.entries
                }
                let after = cursor
                let flag = feed.newRun()
                let chunk = await work { () -> (marks: [EarlyMark], last: Int64?)? in
                    let token = registry.enter(path: feed.mount, cancel: flag)
                    defer { registry.leave(token) }
                    guard let reader = feed.reader else { return nil }
                    do {
                        if unmarked {
                            let rows = try reader.unmarkedRows(on: volume, after: after, limit: Self.chunk)
                            let marks = try FeedFollowing.earlyMarks(
                                unmarked: rows, probe: feed.probe, memo: memo, recent: recent, cancel: flag)
                            return (marks, rows.last?.id)
                        }
                        let rows = try reader.markedRows(on: volume, after: after, limit: Self.chunk)
                        return (try FeedFollowing.earlyBirths(marked: rows, probe: feed.probe, cancel: flag), rows.last?.id)
                    } catch {
                        return nil
                    }
                }
                // Stopped (an eject's approval, the feed's stop): the rest waits for the next start,
                // or for the hold's end if the volume stays (F4).
                guard let chunk, let last = chunk.last, !flag.isSet else {
                    stoppedByEject = flag.isSet
                    if stoppedByEject {
                        feed.state.withLock { state in
                            state.afterHold = true
                            state.markAfterHold = true
                        }
                    }
                    break
                }
                cursor = last
                if !chunk.marks.isEmpty {
                    await store.waitUntilBatchesEnd()
                    guard feeds[volume] === feed, !flag.isSet else { break }
                    written += store.applyEarlyMarks(chunk.marks)
                }
            }
        }
        if written > 0 { store.discardCache() }
        let history = feed.state.withLock { state -> (Bool?, Int) in
            state.marked += written
            return (state.history, state.buffer.replayed)
        }
        Log.settings.info(
            "Feed started on \(volume, privacy: .public): history \(history.0 == true ? "yes" : "no", privacy: .public), replayed \(history.1, privacy: .public), marked \(written, privacy: .public)"
        )
    }

    /// Rule B9 with births [follow re-check R2]: the rows gone folders left where the feed saw
    /// another folder arrive by a rename get the mark "owner unknown" (one lookup per inode
    /// renamed, one `lstat` per row found).
    private func markGoneRowsTaken(
        _ feed: VolumeFeed, entries: [FolderEvent], removed: [(fileID: UInt64, id: UInt64, arrival: Double)],
        made: [FolderEvent]
    ) async {
        let volume = feed.volume
        let registry = self.registry
        let flag = feed.newRun()
        let wereAt = store.goneRowsWereAt(on: volume)
        let taken = await work { () -> [(id: Int64, key: String, birth: Double)] in
            let token = registry.enter(path: feed.mount, cancel: flag)
            defer { registry.leave(token) }
            guard let reader = feed.reader else { return [] }
            return
                (try? FeedFollowing.goneRowsTaken(
                    entries: entries, removed: removed, made: made, rowWasAt: wereAt, probe: feed.probe, cancel: flag,
                    goneRow: { try reader.goneRow(on: volume, at: $0) },
                    goneRowsBelow: { try reader.goneRows(on: volume, below: $0) })) ?? []
        }
        guard !taken.isEmpty, feeds[volume] === feed, !flag.isSet else { return }
        let marked = store.markGoneRowsTaken(on: volume, taken)
        if marked > 0 { Log.settings.info("Rows of gone folders refused to folders moved there: \(marked, privacy: .public)") }
    }

    /// Rule B9 with births [follow re-check R2]: whether the feed of `volume` saw the folder with
    /// `inode` arrive at `key` by a rename since it was last removed (the latest of its entries
    /// is at the key, by names), once the stream has delivered what it held back. Nil when no
    /// feed's stream runs on the volume. Not seen: asked again, the stream flushed each time,
    /// for up to `wait` seconds (fseventsd can hand a rename over later than a window sees the
    /// folder: 1 run of 4 on FAT16, `wm-new`). Blocks the main thread meanwhile, unless the feed
    /// heard the folder made at the key, with nothing of its inode since: no rename brought it
    /// there, and false at once (a folder made again there waited the whole second: 1,049 ms
    /// on FAT32 when opened, finish pass).
    ///
    /// A folder with no rename of its own whose folder above arrived by a rename (`arrivedAbove`)
    /// came with it, or was put in it since: true, at once when the feed heard it made elsewhere,
    /// else once the wait is over (it may still be heard made at the key). Asked only for its own
    /// inode, the subfolders of a folder moved onto a gone folder's name took the gone
    /// subfolders' rows, after the whole second's wait when young [re-check 3, code F2: 3 of 3;
    /// F3: 1,019 ms on FAT32, 1,024 ms on exFAT].
    ///
    /// Final re-check: the folder's making is looked at first, and its latest rename where the
    /// renames of the folders above it since carried it (`FeedBuffer.carried`). Made where the
    /// row stood (at `key`, or at a key the row had before a window's move carried it,
    /// `rowWasAt`): false at once. Its latest rename at the key: true. Its latest rename
    /// elsewhere: it came to the key by a rename not handed over yet, its own or a folder's above
    /// it: never false; true once that is heard, or when the wait is over [RC4-1: a folder renamed
    /// once, then moved onto the name, was answered "not by a rename" at the first look, FAT32 3 of
    /// 3, FAT16 2 of 2, exFAT 3 of 3]. A rename above that carried the row is not the folder's
    /// arrival [RC4-3]. The buffer is read again only when it changed.
    func arrivedByRename(
        _ volume: String, inode: UInt64, at key: String, rowWasAt: [String] = [], waitingUpTo wait: Double = 0
    ) -> Bool? {
        guard let feed = feeds[volume], feed.token != nil, FolderIdentity.isRealInode(inode) else { return nil }
        let end = Date().addingTimeInterval(wait)
        let keys = [key] + rowWasAt
        func atKey(_ path: String, _ key: String) -> Bool {
            FolderSettingsStore.isAtOrInside(path, sameNamesAs: key) && FolderSettingsStore.isAtOrInside(key, sameNamesAs: path)
        }
        var seen: [UInt64]?
        var answer: (latest: String?, making: String?, above: Bool) = (nil, nil, false)
        while true {
            if let token = feed.token { source.flush(token) }
            let now = clock.now()
            answer = feed.state.withLock { state -> (String?, String?, Bool) in
                state.buffer.prune(now: now)
                let changed = state.buffer.fingerprint
                guard changed != seen else { return answer }
                seen = changed
                let renames = state.buffer.renames()
                let latest = state.buffer.latestRename(of: inode).map {
                    FeedBuffer.carried($0.path, of: inode, after: $0.id, renames: renames)
                }
                return (
                    latest, state.buffer.latestMaking(of: inode)?.path,
                    FeedBuffer.arrivedAbove(key, rowWasAt: rowWasAt, renames: renames)
                )
            }
            let (latest, making, above) = answer
            if let making, keys.contains(where: { atKey(making, $0) }) { return false }
            if let latest, atKey(latest, key) { return true }
            let over = Date() >= end
            if latest != nil, above || over { return true }
            if above, making != nil || over { return true }
            if over { return false }
            // fseventsd is often a few milliseconds behind a window, which hears of a folder made
            // again from its own watcher: asked again soon (in-app remake on exFAT: one 50 ms step
            // was 45 of a 138 ms stall, finish pass).
            Thread.sleep(forTimeInterval: Self.arrivalStep)
        }
    }

    /// How often `arrivedByRename` flushes and looks again while it waits.
    nonisolated static let arrivalStep = 0.005

    // MARK: Kept folders (rule B18, 3.8)

    /// Where the folder with `inode` (and `birth`, read in the UTC offset `offset`, when known)
    /// stands now, when the feed saw it leave `lastAt` by a rename in the last minute and was not
    /// told it was removed: the highest-id place of its events where `lstat` finds it, and whose
    /// listed key gives it too. Nil otherwise. A folder with that inode and another birth is
    /// another folder, made since with the freed inode (sticks F1).
    func placeNow(_ volume: String, inode: UInt64, birth: Double? = nil, keptAt offset: Int? = nil, lastAt: String) -> String? {
        guard let feed = feeds[volume], FolderIdentity.isRealInode(inode) else { return nil }
        let now = clock.now()
        let (entries, removed) = feed.state.withLock { state in
            state.buffer.prune(now: now)
            return (state.buffer.entries.filter { $0.fileID == inode }, state.buffer.wasRemoved(inode))
        }
        guard !removed,
            entries.contains(where: {
                FolderSettingsStore.isAtOrInside($0.path, sameNamesAs: lastAt)
                    && FolderSettingsStore.isAtOrInside(lastAt, sameNamesAs: $0.path)
                    && $0.path.utf8.split(separator: UInt8(ascii: "/")).count == lastAt.utf8.split(separator: UInt8(ascii: "/")).count
            })
        else { return nil }
        func proves(_ path: String) -> Bool {
            guard let found = feed.probe.stamp(at: path) else { return false }
            // The birth kept in its offset, read now in the offset of now: one folder across a
            // change of summer time [re-check 3, code F7].
            return found.inode == inode && FolderIdentity.birthAllows(birth, keptAt: offset, found.birth)
        }
        guard let place = entries.sorted(by: { $0.id > $1.id }).first(where: { proves($0.path) }) else { return nil }
        let key = feed.probe.keyPath(place.path, memo: nil)
        return proves(key) ? key : nil
    }

    // MARK: Scripts and tests

    /// Nothing pending, no plan running, no look at the mounts, no start or wake check under way.
    var isSettled: Bool {
        running == 0 && checking == 0 && !discovering
            && feeds.values.allSatisfy { feed in
                feed.state.withLock { $0.timer == nil && !$0.planning && !$0.buffer.replaying }
            }
    }

    var statuses: [FeedStatus] {
        feeds.values.sorted { $0.volume < $1.volume }.map { feed in
            feed.state.withLock { state in
                FeedStatus(
                    volume: feed.volume, mount: feed.mount,
                    state: state.buffer.replaying ? "replaying" : (state.planning ? "planning" : (state.timer == nil ? "idle" : "pending")),
                    history: state.history, replayed: state.buffer.replayed, pending: state.buffer.entries.count,
                    plans: state.plans, writes: state.writes, moved: state.moved, restored: state.restored,
                    drops: state.drops, droppedPaths: state.outside, marked: state.marked)
            }
        }
    }

    /// Waits until nothing is pending and no plan runs, up to `timeout` seconds.
    func settle(timeout: Double) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !isSettled {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    #if DEBUG
        /// Tests: fires every armed timer now, then waits for the plans and their writes.
        func settleNowForTesting() async {
            // A plan may arm the timer again (events came meanwhile, a batch was writing).
            for _ in 0..<10 {
                // A window's move arms the timer from the delivery queue: let it.
                deliveryQueue.sync {}
                var fired = false
                for feed in feeds.values {
                    let armed = feed.state.withLock { state -> Bool in
                        guard let timer = state.timer else { return false }
                        timer.cancel()
                        return true
                    }
                    if armed {
                        fired = true
                        deliveryQueue.sync { quietFired(feed) }
                    }
                }
                // The plans hop between the work queue and main: let them.
                let end = Date().addingTimeInterval(20)
                while running > 0 || feeds.values.contains(where: { feed in feed.state.withLock { $0.planning } }), Date() < end {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                let armed = feeds.values.contains { feed in feed.state.withLock { $0.timer != nil } }
                if !fired && !armed { return }
            }
        }

        /// Tests: a start or a wake check is under way (on the start queue, or its hop to main).
        var checksUnderWayForTesting: Bool { checking > 0 }

        /// Tests: the buffer of `volume`'s feed.
        func bufferForTesting(_ volume: String) -> FeedBuffer? {
            feeds[volume]?.state.withLock { $0.buffer }
        }

        var runningVolumesForTesting: [String] { feeds.keys.sorted() }
    #endif
}
