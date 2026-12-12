import Darwin
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import MacExplorer

/// A volume as the feed's planner sees it, from a table: which folder (inode and birth) stands
/// at each path, how each path is spelled as a key, and which names are listed alike. It models
/// what the test machine cannot make: FAT's reused inodes with new births, and twins.
nonisolated final class FakeFeedProbe: FeedProbe, @unchecked Sendable {
    private struct State {
        var stamps: [String: FeedStamp] = [:]
        var keys: [String: String] = [:]
        var alike: Set<String> = []
        var caseInsensitive = false
        var calls = 0
        var onCall: (@Sendable (Int) -> Void)?
        var memos: [ObjectIdentifier?] = []
    }

    private let state = Mutex(State())

    init(_ stamps: [String: FeedStamp] = [:]) {
        state.withLock { $0.stamps = stamps }
    }

    /// The disk changes: `path` now holds this folder (nil: nothing).
    func set(_ path: String, _ stamp: FeedStamp?) { state.withLock { $0.stamps[path] = stamp } }
    /// `path` is spelled `key` by its parents' listings.
    func spell(_ path: String, as key: String) { state.withLock { $0.keys[path] = key } }
    func listAlike(_ path: String) { state.withLock { _ = $0.alike.insert(path) } }
    /// A volume that finds "P" at "p" (APFS, FAT, exFAT): ASCII case only.
    func ignoreCase() { state.withLock { $0.caseInsensitive = true } }
    /// Calls made so far (stamp, keyPath, isListedAlike).
    var calls: Int { state.withLock { $0.calls } }
    /// The memo each keyPath call was given, in order (nil: none).
    var keyMemos: [ObjectIdentifier?] { state.withLock { $0.memos } }
    /// Runs before each call, with the number of calls made before it.
    func onCall(_ body: @escaping @Sendable (Int) -> Void) { state.withLock { $0.onCall = body } }

    private func count() {
        let (body, made) = state.withLock { state in
            state.calls += 1
            return (state.onCall, state.calls - 1)
        }
        body?(made)
    }

    func stamp(at relative: String) -> FeedStamp? {
        count()
        return state.withLock { state in
            if let found = state.stamps[relative] { return found }
            guard state.caseInsensitive else { return nil }
            return state.stamps.first { $0.key.lowercased() == relative.lowercased() }?.value
        }
    }

    func keyPath(_ relative: String, memo: ListingMemo?) -> String {
        count()
        return state.withLock { state in
            state.memos.append(memo.map(ObjectIdentifier.init))
            return state.keys[relative] ?? relative
        }
    }

    func isListedAlike(_ relative: String, memo: ListingMemo?) -> Bool {
        count()
        return state.withLock { $0.alike.contains(relative) }
    }

    /// The names of the table's folders directly in `relative` (not counted as a call).
    func folderNames(in relative: String) -> [String]? {
        state.withLock { state in
            state.stamps.keys.compactMap { path -> String? in
                let parent = (path as NSString).deletingLastPathComponent
                return parent == relative ? (path as NSString).lastPathComponent : nil
            }.sorted()
        }
    }
}

/// A renamed folder's two entries, as FSEvents gives them: its old path, then its new one.
func renamed(_ fileID: UInt64, _ old: String, _ new: String, id: UInt64) -> [FolderEvent] {
    let flags = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag
    return [
        FolderEvent(id: id, path: old, fileID: fileID, flags: flags, arrival: 0),
        FolderEvent(id: id + 1, path: new, fileID: fileID, flags: flags, arrival: 0),
    ]
}

/// FSEvents as the tests play it: each start is recorded, and raw events (path strings, flags,
/// ids, inodes) are delivered on the stream's queue, so the parser runs as in the app.
nonisolated final class FakeFolderEventSource: FolderEventSource, @unchecked Sendable {
    struct Stream {
        let token: FolderEventStreamToken
        let since: UInt64
        let queue: DispatchQueue
        let deliver: @Sendable ([RawFolderEvent]) -> Void
        var stopped = false
    }

    private let state = Mutex<(streams: [Stream], next: Int, history: Bool, nextEvent: UInt64)>(([], 0, true, 1000))

    var starts: [(mount: String, since: UInt64)] { state.withLock { $0.streams.map { ($0.token.mount, $0.since) } } }
    var running: [String] { state.withLock { $0.streams.filter { !$0.stopped }.map(\.token.mount) } }
    var stops: Int { state.withLock { $0.streams.filter(\.stopped).count } }
    func keepsNoHistory() { state.withLock { $0.history = false } }
    /// A start from an event id replays nothing, as fseventsd did after a failed eject
    /// (`mxspike-fix2-histgap.sh`).
    func replaysNothing() { keepsNoReplay.store(true, ordering: .relaxed) }
    private let keepsNoReplay = Atomic<Bool>(false)

    func start(
        device: dev_t, mount: String, since: UInt64, latency: Double, queue: DispatchQueue,
        deliver: @escaping @Sendable ([RawFolderEvent]) -> Void
    ) -> FolderEventStreamToken? {
        if Thread.isMainThread { onMain.add(1, ordering: .relaxed) }
        let token = state.withLock { state in
            state.next += 1
            let token = FolderEventStreamToken(device: device, mount: mount, id: state.next)
            state.streams.append(Stream(token: token, since: since, queue: queue, deliver: deliver))
            return token
        }
        // From an event id, as fseventsd keeps a mount's history: what came since, then the end
        // of the history (from 0 the tests play the replay themselves).
        if since > 0 {
            let replay = keepsNoReplay.load(ordering: .relaxed)
                ? [] : log.withLock { $0.filter { $0.id > since && (mount.isEmpty || $0.mount == nil || $0.mount == mount) } }
            queue.async {
                deliver(replay.map(\.event) + [RawFolderEvent(id: 0, path: "", flags: FolderEventParser.historyDone, fileID: 0)])
            }
        }
        return token
    }

    /// Every event pushed, as a device's history keeps it (for a start from an event id).
    private let log = Mutex<[(id: UInt64, mount: String?, event: RawFolderEvent)]>([])

    func stop(_ token: FolderEventStreamToken) {
        state.withLock { state in
            for index in state.streams.indices where state.streams[index].token === token { state.streams[index].stopped = true }
        }
    }

    func currentEventID() -> UInt64 { state.withLock { $0.nextEvent } }

    /// Every event is delivered when pushed, but those held back (`renameHeldBack`): delivered
    /// at a later flush, as fseventsd can hand a rename over after a window saw its folder.
    func flush(_ token: FolderEventStreamToken) {
        let count = flushes.add(1, ordering: .relaxed).newValue
        let due = heldBack.withLock { held -> [RawFolderEvent] in
            guard !held.events.isEmpty, count >= held.at else { return [] }
            defer { held.events = [] }
            return held.events
        }
        if !due.isEmpty { push(due) }
    }

    private let heldBack = Mutex<(events: [RawFolderEvent], at: Int)>(([], 0))

    /// A rename delivered only at the `later`-th flush from now.
    func renameHeldBack(_ fileID: UInt64, _ old: String, _ new: String, later: Int) {
        let flags = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag
        let events = [
            RawFolderEvent(id: nextID(), path: old, flags: flags, fileID: fileID),
            RawFolderEvent(id: nextID(), path: new, flags: flags, fileID: fileID),
        ]
        let now = flushes.load(ordering: .relaxed)
        heldBack.withLock { $0 = (events, now + later) }
    }

    /// How often a stream was flushed.
    let flushes = Atomic<Int>(0)

    func historyUUID(device: dev_t) -> String? {
        if Thread.isMainThread { onMain.add(1, ordering: .relaxed) }
        let asked = asks.withLock { asks -> Int in
            asks += 1
            return asks
        }
        if let comesAt = historyComesAt.withLock({ $0 }), asked >= comesAt { keepsHistory() }
        return state.withLock { $0.history ? "6D1F0C2B-0000-4000-8000-000000000001" : nil }
    }

    /// How often the history was asked for.
    let asks = Mutex(0)
    /// Code F3: how many starts and asks for the history ran on the main thread.
    let onMain = Atomic<Int>(0)
    /// Sticks F2: the history appears at this ask (1: the first), as fseventsd gives a new
    /// mount's UUID a moment after the mount.
    let historyComesAt = Mutex<Int?>(nil)
    func keepsHistory() { state.withLock { $0.history = true } }

    /// Delivers `events` to every running stream (or the one at `mount`), and returns once the
    /// delivery queue has taken them.
    func push(_ events: [RawFolderEvent], mount: String? = nil) {
        log.withLock { log in
            for event in events where event.id != 0 { log.append((event.id, mount, event)) }
        }
        let streams = state.withLock { $0.streams.filter { !$0.stopped && (mount == nil || $0.token.mount == mount) } }
        for stream in streams { stream.queue.sync { stream.deliver(events) } }
    }

    private func nextID() -> UInt64 { state.withLock { state in state.nextEvent += 1; return state.nextEvent } }

    /// A folder renamed whose old path was not handed over: its new path only, with its inode.
    func renamedLone(_ fileID: UInt64, _ new: String) {
        push([RawFolderEvent(id: nextID(), path: new, flags: FolderEventParser.isDirFlag | FolderEventParser.renamedFlag, fileID: fileID)])
    }

    /// A folder renamed: its old path, then its new one, with its inode.
    func rename(_ fileID: UInt64, _ old: String, _ new: String, mount: String? = nil) {
        let flags = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag
        push([
            RawFolderEvent(id: nextID(), path: old, flags: flags, fileID: fileID),
            RawFolderEvent(id: nextID(), path: new, flags: flags, fileID: fileID),
        ], mount: mount)
    }

    func removed(_ fileID: UInt64, _ path: String) {
        push([RawFolderEvent(id: nextID(), path: path, flags: FolderEventParser.isDirFlag | FolderEventParser.removedFlag, fileID: fileID)])
    }

    /// A folder made at `path` (Created). `removedToo`: in the same event as the removal of the
    /// folder that stood there, as FSEvents gives a folder removed and made again at once on FAT
    /// (`mxspike-f3-events.sh`, remade-fast: Created|Removed|IsDir with the one inode).
    func made(_ fileID: UInt64, _ path: String, removedToo: Bool = false) {
        var flags = FolderEventParser.isDirFlag | FolderEventParser.createdFlag
        if removedToo { flags |= FolderEventParser.removedFlag }
        push([RawFolderEvent(id: nextID(), path: path, flags: flags, fileID: fileID)])
    }

    func historyDone(mount: String? = nil) {
        push([RawFolderEvent(id: 0, path: "", flags: FolderEventParser.historyDone, fileID: 0)], mount: mount)
    }

    func mustScan() {
        push([RawFolderEvent(id: nextID(), path: "", flags: FolderEventParser.mustScanSubDirs, fileID: 0)])
    }

    func unmount(mount: String? = nil) {
        push([RawFolderEvent(id: nextID(), path: "", flags: FolderEventParser.unmountFlag, fileID: 0)], mount: mount)
    }
}

/// The mount list as a test sets it, counting how often it is read.
nonisolated final class FakeMountTable: MountTable, @unchecked Sendable {
    private let state = Mutex<(entries: [MountEntry], mounted: Bool, lists: Int)>(([], true, 0))

    init(_ entries: [MountEntry]) { state.withLock { $0.entries = entries } }

    func set(_ entries: [MountEntry]) { state.withLock { $0.entries = entries } }
    /// Whether `isMounted` answers yes (no: the volume changed under its mount point).
    func setMounted(_ mounted: Bool) { state.withLock { $0.mounted = mounted } }
    var lists: Int { state.withLock { $0.lists } }

    func list() -> [MountEntry] {
        state.withLock { state in
            state.lists += 1
            return state.entries
        }
    }

    func isMounted(_ mount: String, device: dev_t) -> Bool {
        if Thread.isMainThread { onMain.add(1, ordering: .relaxed) }
        return state.withLock { $0.mounted }
    }

    /// Code F3: how many looks at a volume ran on the main thread.
    let onMain = Atomic<Int>(0)
}

/// A clock the test moves: timers fire when it passes their deadline, on their queue.
nonisolated final class FakeFeedClock: FeedClock, @unchecked Sendable {
    private final class Timer: FeedTimer, @unchecked Sendable {
        let deadline: Double
        let queue: DispatchQueue
        let body: @Sendable () -> Void
        let cancelled = Atomic<Bool>(false)
        init(deadline: Double, queue: DispatchQueue, body: @escaping @Sendable () -> Void) {
            self.deadline = deadline
            self.queue = queue
            self.body = body
        }
        func cancel() { cancelled.store(true, ordering: .relaxed) }
    }

    private let state = Mutex<(now: Double, timers: [Timer])>((1_000_000, []))

    func now() -> Double { state.withLock { $0.now } }

    func after(_ delay: Double, on queue: DispatchQueue, _ body: @escaping @Sendable () -> Void) -> any FeedTimer {
        state.withLock { state in
            let timer = Timer(deadline: state.now + delay, queue: queue, body: body)
            state.timers.append(timer)
            return timer
        }
    }

    /// Armed and not yet fired.
    var armed: Int { state.withLock { $0.timers.filter { !$0.cancelled.load(ordering: .relaxed) }.count } }

    /// Moves the clock on, firing each timer whose deadline passes, in order.
    func advance(by seconds: Double) {
        let end = state.withLock { $0.now + seconds }
        while true {
            let due = state.withLock { state -> Timer? in
                state.timers.removeAll { $0.cancelled.load(ordering: .relaxed) }
                guard let next = state.timers.min(by: { $0.deadline < $1.deadline }), next.deadline <= end else { return nil }
                state.timers.removeAll { $0 === next }
                state.now = max(state.now, next.deadline)
                return next
            }
            guard let due else { break }
            due.queue.sync { due.body() }
        }
        state.withLock { $0.now = end }
    }
}

/// A feed on the scratch tree, as on a FAT volume: the store's rows are keyed below "/" as the
/// scratch identities are, events come from a fake source, and the volume is found through a
/// fake mount table and resolver. The probe is the real one (`lstat` on the scratch tree), or a
/// fake for what the test machine cannot make.
@MainActor
final class FeedRig {
    let scratch: Scratch
    let store: FolderSettingsStore
    let source = FakeFolderEventSource()
    let mounts: FakeMountTable
    let clock: (any FeedClock)?
    let registry = WalkRegistry()
    let volume: String
    let mount: String
    let device: dev_t
    let feeds: ListedVolumeFeeds
    private let flushes = Counter()
    var flushCount: Int { flushes.value }
    let resolves = Counter()

    /// Keys below the scratch folder itself, mounted there (`rooted`), rather than below "/".
    let rootKey: String

    /// `rooted`: the scratch folder stands for the volume's root, as an image mounted there
    /// would (an eject is never approved for "/"). Rows are then written by `insert` only.
    init(
        _ scratch: Scratch, store: FolderSettingsStore? = nil, probe: (any FeedProbe)? = nil, clock: (any FeedClock)? = nil,
        start: Bool = true, rooted: Bool = false
    ) async throws {
        self.scratch = scratch
        self.store = try store ?? FolderSettingsStore(databaseURL: scratch.databaseURL)
        let root = try scratch.identity("")
        if rooted {
            volume = "mxtest-rooted"
            mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
            rootKey = ""
        } else {
            volume = root.key.volume
            mount = root.volumeRootPath
            rootKey = root.key.path
        }
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        device = info.st_dev
        mounts = FakeMountTable([MountEntry(fstype: "msdos", flags: UInt32(MNT_LOCAL), path: mount)])
        self.clock = clock
        let key = volume
        let dev = device
        let resolves = self.resolves
        let flushes = self.flushes
        feeds = ListedVolumeFeeds(
            store: self.store, source: source, mounts: mounts,
            resolver: { _ in
                resolves.add()
                return ResolvedVolume(key: key, listed: true, device: dev)
            },
            probe: { mount, device in probe ?? VolumeFeedProbe(mount: mount, device: dev) },
            flushWindows: { _, _ in flushes.add() }, clock: clock ?? SystemFeedClock(), registry: registry)
        if start {
            try await startAndReplay()
        }
    }

    /// Starts the feed and ends its replay (the mount kept no history of earlier events).
    func startAndReplay() async throws {
        feeds.start()
        try await waitForStream()
        source.historyDone()
        _ = await feeds.settle(timeout: 20)
    }

    func waitForStream(count: Int = 1) async throws {
        let end = Date().addingTimeInterval(10)
        while source.running.count < count || feeds.checksUnderWayForTesting, Date() < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(source.running.count >= count, "the feed did not start")
    }

    /// The key of `relative` in the scratch tree.
    func key(_ relative: String) throws -> String {
        if rootKey.isEmpty { return relative }
        return relative.isEmpty ? rootKey + "/" : rootKey + "/" + relative
    }

    isolated deinit {
        feeds.stop()
    }

    /// The scratch folder at `relative` as found on a listed volume.
    func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    /// The inode of the folder at `relative`.
    func inode(_ relative: String) throws -> UInt64 { try scratch.identity(relative).inode }

    /// A rename on disk, and its events.
    func rename(_ old: String, _ new: String, told: Bool = true) throws {
        let inode = try inode(old)
        try scratch.move(old, to: new)
        if told { source.rename(inode, try key(old), try key(new)) }
    }

    /// Fires the timers now, and waits for the plans and their writes.
    func settle() async {
        await feeds.settleNowForTesting()
    }

    /// The feed's counts.
    var status: FeedStatus? { feeds.statuses.first }

    // MARK: The file, read and written without the store

    struct Row: Equatable {
        var textSize: Int?
        var mark: Int64?
        var birth: Double?
    }

    /// Every row of the scratch tree's volume keyed by path, by path relative to the scratch folder.
    func rows() throws -> [String: Row] {
        let prefix = try key("")
        var found: [String: Row] = [:]
        for row in try sql("SELECT path, settings, made_for, made_for_birth FROM folder_views WHERE inode IS NULL") {
            guard row[0].hasPrefix(prefix) else { continue }
            let settings = (try? JSONDecoder().decode(FolderViewOverrides.self, from: Data(row[1].utf8))) ?? FolderViewOverrides()
            found[String(row[0].dropFirst(prefix.count))] = Row(
                textSize: settings.textSize, mark: row[2] == "NULL" ? nil : Int64(row[2]),
                birth: row[3] == "NULL" ? nil : Double(row[3]))
        }
        return found
    }

    /// A row keyed by path at `relative`, written behind the store's back.
    func insert(_ relative: String, textSize: Int, mark: Int64?, birth: Double?, updated: Double = 1) throws {
        let settings = "{\"textSize\":\(textSize)}"
        try sql(
            "INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth) VALUES ('\(volume)', NULL, '\(try key(relative))', '\(settings)', \(updated), \(mark.map(String.init) ?? "NULL"), \(birth.map { String($0) } ?? "NULL"))"
        )
        store.discardCache()
    }

    /// The stamp `lstat` gives for the folder at `relative`.
    func stamp(_ relative: String) throws -> FeedStamp {
        var info = stat()
        try #require(lstat(scratch.url(relative).path, &info) == 0)
        return FeedStamp(
            inode: UInt64(info.st_ino),
            birth: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000)
    }

    /// Runs `sql` on a connection of its own; rows as text, "NULL" for a null.
    @discardableResult
    func sql(_ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw CocoaError(.fileWriteUnknown) }
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_type(statement, column) == SQLITE_NULL
                    ? "NULL" : String(cString: sqlite3_column_text(statement, column))
            })
        }
        return rows
    }
}

/// The real probe, with keys spelled below the scratch folder: on the test machine "/" holds
/// the scratch folder through a firmlink, where `FolderSpelling` stops spelling.
nonisolated struct ScratchProbe: FeedProbe {
    let base: VolumeFeedProbe
    /// The scratch folder's key, and its real path.
    let rootKey: String
    let realRoot: String

    func stamp(at relative: String) -> FeedStamp? { base.stamp(at: relative) }
    func isListedAlike(_ relative: String, memo: ListingMemo?) -> Bool { base.isListedAlike(relative, memo: memo) }
    func folderNames(in relative: String) -> [String]? { base.folderNames(in: relative) }

    func keyPath(_ relative: String, memo: ListingMemo?) -> String {
        guard relative.hasPrefix(rootKey + "/") else { return relative }
        let below = String(relative.dropFirst(rootKey.count + 1))
        return rootKey + "/" + FolderSpelling.keyPath(ofRelative: below, belowMount: realRoot, memo: memo)
    }
}

/// A probe that takes its time: each look waits, as a slow stick would.
nonisolated final class SlowProbe: FeedProbe, @unchecked Sendable {
    let base: any FeedProbe
    let delay: Double
    let looks = Atomic<Int>(0)

    init(_ base: any FeedProbe, delay: Double) {
        self.base = base
        self.delay = delay
    }

    private func wait() {
        looks.add(1, ordering: .relaxed)
        Thread.sleep(forTimeInterval: delay)
    }

    func stamp(at relative: String) -> FeedStamp? {
        wait()
        return base.stamp(at: relative)
    }

    func keyPath(_ relative: String, memo: ListingMemo?) -> String {
        wait()
        return base.keyPath(relative, memo: memo)
    }

    func isListedAlike(_ relative: String, memo: ListingMemo?) -> Bool {
        wait()
        return base.isListedAlike(relative, memo: memo)
    }

    func folderNames(in relative: String) -> [String]? {
        wait()
        return base.folderNames(in: relative)
    }
}

/// A probe whose first look waits until the test opens the gate: a plan held in the middle.
nonisolated final class GatedProbe: FeedProbe, @unchecked Sendable {
    let base: any FeedProbe
    let entered = Atomic<Int>(0)
    private let gate = DispatchSemaphore(value: 0)
    private let open = Atomic<Bool>(false)

    init(_ base: any FeedProbe) { self.base = base }

    func release() {
        open.store(true, ordering: .relaxed)
        gate.signal()
    }

    private func pass() {
        entered.add(1, ordering: .relaxed)
        if !open.load(ordering: .relaxed) { _ = gate.wait(timeout: .now() + 30) }
    }

    func stamp(at relative: String) -> FeedStamp? {
        pass()
        return base.stamp(at: relative)
    }

    func keyPath(_ relative: String, memo: ListingMemo?) -> String {
        pass()
        return base.keyPath(relative, memo: memo)
    }

    func isListedAlike(_ relative: String, memo: ListingMemo?) -> Bool {
        pass()
        return base.isListedAlike(relative, memo: memo)
    }

    func folderNames(in relative: String) -> [String]? {
        pass()
        return base.folderNames(in: relative)
    }
}

/// A count kept from callbacks on any thread.
nonisolated final class Counter: Sendable {
    private let count = Atomic<Int>(0)
    func add() { count.add(1, ordering: .relaxed) }
    var value: Int { count.load(ordering: .relaxed) }
}
