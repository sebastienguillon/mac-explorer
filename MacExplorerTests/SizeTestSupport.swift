import CoreServices
import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// A walker that opens nothing: it records each job, answers what the test says, and can hold
/// a walk until the test releases it or the walk is cancelled.
nonisolated final class FakeWalker: DirectoryWalker {
    private struct State {
        var jobs: [WalkJob] = []
        var running = 0
        var holding = false
        var releases = 0
        var respond: @Sendable (WalkJob) -> WalkOutcome = { _ in FakeWalker.completed(100) }
    }

    private let state = Mutex(State())

    init() {}

    static func completed(
        _ bytes: Int64, files: Int = 1, milliseconds: Int = 10, exclusions: Exclusions = Exclusions(),
        checkpoints: [CheckpointRow] = []
    ) -> WalkOutcome {
        .completed(
            FolderSize(logical: bytes, files: files, exclusions: exclusions), checkpoints: checkpoints, negatives: [],
            composed: [], milliseconds: milliseconds)
    }

    func respond(_ answer: @escaping @Sendable (WalkJob) -> WalkOutcome) {
        state.withLock { $0.respond = answer }
    }

    /// Walks started from now on wait for `release()` (one walk each) or their cancel flag.
    func hold(_ holding: Bool) {
        state.withLock { $0.holding = holding }
    }

    func release() {
        state.withLock { $0.releases += 1 }
    }

    var jobs: [WalkJob] { state.withLock { $0.jobs } }
    var roots: [String] { jobs.map(\.root) }
    var running: Int { state.withLock { $0.running } }

    func walk(_ job: WalkJob) -> WalkOutcome {
        let holding = state.withLock { state in
            state.jobs.append(job)
            state.running += 1
            return state.holding
        }
        defer { state.withLock { $0.running -= 1 } }
        if holding {
            while true {
                if job.cancel.isSet { return .cancelled(checkpoints: [], rootChildren: []) }
                let released = state.withLock { state in
                    guard state.releases > 0 else { return false }
                    state.releases -= 1
                    return true
                }
                if released { break }
                usleep(1000)
            }
        }
        let respond = state.withLock { $0.respond }
        return respond(job)
    }
}

/// The FSEvents stand-in: records each stream asked for and delivers what the test sends.
@MainActor final class FakeFeed: ChangeFeed {
    struct Watch {
        let volume: String
        let paths: [String]
        let exclusions: [String]
        let since: UInt64?
    }

    var onEvents: (@MainActor (String, [ChangeEvent]) -> Void)?
    private(set) var watches: [Watch] = []
    var currentEventID: UInt64 = 1000
    /// The volume's event database; nil for one without history (FAT).
    var uuid: String? = "FAKE-HISTORY-1"
    var accepts = true

    func watch(volume: String, paths: [String], exclusions: [String], since: UInt64?) -> Bool {
        watches.append(Watch(volume: volume, paths: paths, exclusions: exclusions, since: since))
        return accepts
    }

    func historyUUID(forDevice device: dev_t) -> String? { uuid }

    /// (Step-2 review round 3) The folders above the stream's paths watched for moves, per
    /// volume, as last asked; those it cannot watch (as a folder that cannot be opened); the
    /// moves found and not delivered yet (`deliverPendingMoves`).
    private(set) var movesAsked: [String: Set<String>] = [:]
    private(set) var movesAskCount = 0
    var unwatchable: Set<String> = []
    var pendingMoves: [(volume: String, folder: String)] = []

    @discardableResult
    func watchMoves(volume: String, folders: Set<String>) -> Set<String> {
        movesAsked[volume] = folders
        movesAskCount += 1
        return folders.subtracting(unwatchable)
    }

    func deliverPendingMoves() {
        let moves = pendingMoves
        pendingMoves = []
        for move in moves { moveFound(move.folder, volume: move.volume) }
    }

    /// The feed's watch found `folder` (above the stream's paths) renamed, moved or removed.
    func moveFound(_ folder: String, volume: String = "boot") {
        onEvents?(volume, [ChangeEvent(path: folder, flags: .ancestorMoved, id: 0)])
    }

    /// A change in `path`, with a new event ID (also the feed's current one).
    @discardableResult
    func change(_ path: String, flags: ChangeFlags = [], volume: String = "boot") -> UInt64 {
        currentEventID += 1
        onEvents?(volume, [ChangeEvent(path: path, flags: flags, id: currentEventID)])
        return currentEventID
    }

    func send(_ events: [ChangeEvent], volume: String = "boot") {
        onEvents?(volume, events)
    }

    func historyDone(volume: String = "boot") {
        onEvents?(volume, [ChangeEvent(path: "", flags: .historyDone, id: currentEventID)])
    }
}

/// What FSEvents reports, item by item, for changes a test made (file-level stream), mapped to
/// folders as the feed maps them (`ChangeEvent.folderChanges`).
enum FileLevelEvents {
    static let created = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile
    static let removed = kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile
    static let dirCreated = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsDir
    static let dirRenamed = kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsDir
    static let dirRemoved = kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir

    /// Each item (a path relative to `root`, with its FSEvents flags) under a new event ID of
    /// `feed`, in order.
    @MainActor static func mapped(_ items: [(String, Int)], under root: String, feed: FakeFeed) -> [ChangeEvent] {
        items.flatMap { relative, flags in
            feed.currentEventID += 1
            let id = feed.currentEventID
            return ChangeEvent.folderChanges(path: root + "/" + relative, flags: UInt32(flags)).map {
                ChangeEvent(path: $0.path, flags: $0.flags, id: id)
            }
        }
    }
}

/// Time the test moves. `sleep` returns at once: the service then looks at the time, finds
/// nothing due, and the test calls `tick()` after moving the clock.
nonisolated final class ManualClock: SizeClock {
    private let current = Mutex<Duration>(.zero)

    init() {}

    var now: Duration { current.withLock { $0 } }

    func advance(_ duration: Duration) {
        current.withLock { $0 += duration }
    }

    func sleep(for duration: Duration) async throws {
        await Task.yield()
    }
}

/// A value shared with closures that run on other threads (a `Mutex` cannot be captured).
nonisolated final class Locked<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>

    init(_ value: Value) {
        mutex = Mutex(value)
    }

    func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
        mutex.withLock { body(&$0) }
    }

    var value: Value { mutex.withLock { $0 } }
}

/// Polls `condition` on the main actor until it holds or `seconds` pass.
@MainActor func eventually(within seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// The states one observer was given, in order.
@MainActor final class StateRecorder {
    private(set) var states: [SizeState] = []

    func record(_ state: SizeState) { states.append(state) }
}

/// A size service on a scratch tree with a fake feed, a manual clock, in-memory caches and a
/// fake home inside the scratch folder (never the real one).
@MainActor final class SizeHarness {
    let scratch: Scratch
    /// The scratch folder, canonical (/private/var/folders/…), as the service's paths are.
    let root: String
    let home: String
    let locations: ProtectedLocations
    let grants: PrivacyGrants
    let feed = FakeFeed()
    let clock = ManualClock()
    let cache = MemorySizeCache()
    let volatile = MemorySizeCache()
    let fake = FakeWalker()
    let trace = WalkTrace()
    let service: FolderSizeService
    /// Every observation made through `observe`, alive until the test ends (a discarded one
    /// would end at once); tests end them with `cancel` or `cancelNow`.
    private var kept: [SizeObservation] = []

    init(
        realWalker: Bool = false, limits: FolderSizeService.Limits = .default, uuid: String? = "FAKE-HISTORY-1",
        rowChecks: RowCheckQueue = RowCheckQueue(), ejectGuard: (any VolumeEjectGuarding)? = nil,
        prepare: (SizeHarness.Preparation) throws -> Void = { _ in }
    ) throws {
        scratch = try Scratch()
        root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        try scratch.makeFolder("home")
        home = root + "/home"
        locations = ProtectedLocations(home: home)
        grants = PrivacyGrants(locations: locations)
        feed.uuid = uuid
        try prepare(Preparation(root: root, cache: cache, volatile: volatile, scratch: scratch))
        service = FolderSizeService(
            cache: cache, volatileCache: volatile, feed: feed, walker: realWalker ? BulkWalker() : fake,
            ejectGuard: ejectGuard, locations: locations, grants: grants, clock: clock, limits: limits,
            rowChecks: rowChecks)
        service.trace = trace
    }

    /// What a test may set up before the service exists (cached rows, folders).
    struct Preparation {
        let root: String
        let cache: MemorySizeCache
        let volatile: MemorySizeCache
        let scratch: Scratch
    }

    func path(_ relative: String) -> String { root + "/" + relative }

    /// A folder (made if needed) observed as a row of `context` (its parent by default).
    func request(_ relative: String, context: String? = nil, fileID: UInt64? = nil, isNetwork: Bool = false) throws
        -> SizeRequest
    {
        try scratch.makeFolder(relative)
        let path = path(relative)
        let contextPath = context.map(self.path) ?? FolderPath.parent(of: path)!
        let identity = try #require(FolderIdentity.resolve(URL(fileURLWithPath: contextPath, isDirectory: true)))
        return SizeRequest(
            path: path, context: identity, fileID: fileID ?? Self.inode(path), isVolumeRoot: false, isNetwork: isNetwork)
    }

    @discardableResult
    func observe(
        _ relative: String, context: String? = nil, priority: SizePriority = .visible, isNetwork: Bool = false,
        recorder: StateRecorder? = nil
    ) throws -> SizeObservation {
        let observation = service.observe(
            try request(relative, context: context, isNetwork: isNetwork), priority: priority
        ) { recorder?.record($0) }
        kept.append(observation)
        return observation
    }

    static func inode(_ path: String) -> UInt64? {
        var info = stat()
        return lstat(path, &info) == 0 ? UInt64(info.st_ino) : nil
    }

    /// Until no walk runs (their results handled).
    func settle() async {
        _ = await eventually { service.runningWalkCount == 0 && fake.running == 0 }
    }

    /// Moves the clock, lets the service act on what came due, and waits for the walks.
    func advance(_ seconds: Double) async {
        clock.advance(.milliseconds(Int((seconds * 1000).rounded())))
        service.tick()
        await settle()
    }

    /// The stream is made (after its debounce) and its replay, if any, completes.
    func startStream() async {
        await advance(1)
        feed.historyDone()
    }

    /// The row at `relative` in either cache.
    func cached(_ relative: String) -> CachedSize? {
        volatile.row(volume: "boot", path: path(relative)) ?? cache.row(volume: "boot", path: path(relative))
    }

    static func ready(_ bytes: Int64, files: Int = 1, stale: Bool = false) -> SizeState {
        .ready(FolderSize(logical: bytes, files: files), stale: stale)
    }
}

extension SizeState {
    var isStale: Bool {
        if case .ready(_, let stale) = self { return stale }
        return false
    }

    var size: FolderSize? {
        if case .ready(let size, _) = self { return size }
        return nil
    }
}

/// Runs `hdiutil` (attach and detach only, `-nobrowse` under the scratch folder).
nonisolated func hdiutil(_ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return -1 }
    process.waitUntilExit()
    return process.terminationStatus
}
