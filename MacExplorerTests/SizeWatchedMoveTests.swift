import CoreServices
import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// Step 2, review round 3: rows the stream keeps watching while a folder above them moves away
/// and back. FSEvents tells of such a move with one `RootChanged`, for the last of the stream's
/// paths below the folder, and sometimes with none [measured: `r3-sizes/spike/rc.swift`]; nothing
/// in the history of those paths names it. The feed watches the folders above them for moves
/// (`FolderMoveWatch`, rule 6a), on every file system.
///
/// The tree: `<parent>/c1` holds `lib` (10 files) and `lib/old` (5 files), `<parent>/c2` 5 files,
/// 10 bytes each: c1 = 150, c2 = 50. While the folder above is elsewhere, `lib/old` is moved out:
/// c1 = 100.
@Suite("Size engine: watched rows below a folder moved away and back")
@MainActor struct SizeWatchedMoveTests {
    /// Which folder moves: the one holding the rows, or the one above it.
    enum Moved: String, CaseIterable, Sendable {
        case parent
        case twoAbove

        var rows: String { self == .parent ? "t/X" : "t/proj/nm" }
        var moved: String { self == .parent ? "t/X" : "t/proj" }
    }

    /// The tree, then a pause: a walk started at once may find the event IDs of the files just
    /// made later than its own, and its total stale.
    static func makeSettledRows(_ scratch: Scratch, under parent: String) async throws {
        try makeRows(scratch, under: parent)
        try await Task.sleep(for: .milliseconds(800))
    }

    static func makeRows(_ scratch: Scratch, under parent: String) throws {
        try scratch.makeFolder(parent + "/c1/lib/old")
        try scratch.makeFolder(parent + "/c2")
        try scratch.makeFolder("outside")
        for index in 0..<10 { try scratch.makeFile(parent + "/c1/lib/f\(index)", bytes: 10) }
        for index in 0..<5 { try scratch.makeFile(parent + "/c1/lib/old/g\(index)", bytes: 10) }
        for index in 0..<5 { try scratch.makeFile(parent + "/c2/f\(index)", bytes: 10) }
    }

    /// `moved` to `<moved>.bak`, `<rows>/c1/lib/old` moved out from there, `moved` moved back.
    static func moveAwayAndBack(_ scratch: Scratch, _ moved: String, rows: String) throws {
        try scratch.move(moved, to: moved + ".bak")
        let old = moved + ".bak" + String((rows + "/c1/lib/old").dropFirst(moved.count))
        try scratch.move(old, to: "outside/old-\(UUID().uuidString)")
        try scratch.move(moved + ".bak", to: moved)
    }

    // MARK: The feed

    /// The real watch names the folder that moved, each time, and nothing for a change in place;
    /// a folder that cannot be opened is not watched.
    @Test func feedFindsTheFolderAboveItsPathsThatMoved() async throws {
        let scratch = try Scratch()
        try Self.makeRows(scratch, under: "t/X")
        let t = try #require(FolderIdentity.canonicalPath(of: scratch.url("t")))
        let x = t + "/X"
        let feed = FSEventsChangeFeed(latency: 0.1)
        var found: [String] = []
        feed.onEvents = { _, events in
            found += events.filter { $0.flags.contains(.ancestorMoved) }.map(\.path)
        }
        defer { feed.watchMoves(volume: "boot", folders: []) }
        #expect(feed.watchMoves(volume: "boot", folders: [t, x, t + "/missing"]) == [t, x])

        try scratch.makeFile("t/X/new", bytes: 1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(found.isEmpty)

        try Self.moveAwayAndBack(scratch, "t/X", rows: "t/X")
        #expect(await eventually { found.contains(x) })
        #expect(!found.contains(t))
        // Watched again where it came back (by the time the event was handled, or the next time
        // the service asks, as it does when the stream changes after such a move).
        #expect(feed.watchMoves(volume: "boot", folders: [t, x]) == [t, x])
        found = []
        try scratch.move("t/X", to: "outside/X")
        try scratch.move("outside/X", to: "t/X")
        #expect(await eventually { found.contains(x) })
        #expect(found.allSatisfy { $0 == x })
        found = []
        try scratch.move("t", to: "t.bak")
        try scratch.move("t.bak", to: "t")
        #expect(await eventually { found.contains(t) })

        // No longer asked: no longer watched.
        #expect(feed.watchMoves(volume: "boot", folders: []) == [])
        found = []
        try scratch.move("t/X", to: "t/Y")
        try await Task.sleep(for: .milliseconds(300))
        feed.deliverPendingMoves()
        #expect(found.isEmpty)

        // A folder found moved took the watched ones below it along: each is opened again at its
        // path, where another folder is now, and that one is watched, not the one that left.
        let y = t + "/Y"
        #expect(feed.watchMoves(volume: "boot", folders: [t, y]) == [t, y])
        try scratch.move("t", to: "t.old")
        try scratch.makeFolder("t/Y")
        #expect(await eventually { found.contains(t) })
        #expect(feed.watchMoves(volume: "boot", folders: [t, y]) == [t, y])
        found = []
        try scratch.move("t/Y", to: "t/Z")
        #expect(await eventually { found.contains(y) })
        #expect(!found.contains(t))
    }

    /// A stream replaced within its latency still hands over what it had not delivered: a change
    /// made before the next stream starts, whether that one starts from now (a volume without
    /// history) or replays from now (a change it would not replay, as a `RootChanged` is never
    /// replayed). A replay replaced before it ends does not end the next one's. (`RootChanged`
    /// itself is not asserted: FSEvents does not always send it [measured: 2 runs of 245].)
    @Test func replacedStreamStillDeliversWhatItHadNotYet() async throws {
        let scratch = try Scratch()
        try Self.makeRows(scratch, under: "t/X")
        let x = try #require(FolderIdentity.canonicalPath(of: scratch.url("t/X")))
        // Older than the streams: a stream from now may still be told of changes made just before.
        try await Task.sleep(for: .seconds(1))
        let feed = FSEventsChangeFeed(latency: 1)
        var received: [ChangeEvent] = []
        feed.onEvents = { _, events in received += events }
        defer { feed.watch(volume: "boot", paths: [], exclusions: [], since: nil) }

        #expect(feed.watch(volume: "boot", paths: [x + "/c1"], exclusions: [], since: nil))
        try await Task.sleep(for: .milliseconds(500))
        received = []
        try scratch.makeFile("t/X/c1/new", bytes: 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(feed.watch(volume: "boot", paths: [x + "/c1", x + "/c2"], exclusions: [], since: nil))
        // Marked as the replaced stream's: it says nothing of how far the new one has delivered.
        #expect(await eventually(within: 3) { received.contains { $0.path == x + "/c1" && $0.flags.contains(.replacedStream) } })

        try await Task.sleep(for: .milliseconds(2000))
        received = []
        try scratch.makeFile("t/X/c2/newer", bytes: 1)
        // Logged (its ID below `now`, so neither replay below gives it), not delivered yet.
        try await Task.sleep(for: .milliseconds(300))
        let now = feed.currentEventID
        #expect(feed.watch(volume: "boot", paths: [x + "/c1", x + "/c2"], exclusions: [], since: now))
        #expect(feed.watch(volume: "boot", paths: [x + "/c2"], exclusions: [], since: now))
        #expect(await eventually(within: 3) { received.contains { $0.path == x + "/c2" } })
        // Only the last stream's own replay ends, though the one it replaced ends its own too.
        #expect(await eventually(within: 3) { received.contains { $0.flags.contains(.historyDone) } })
        try await Task.sleep(for: .milliseconds(1700))
        #expect(received.filter { $0.flags.contains(.historyDone) }.count == 1)
    }

    // MARK: The engine, with the real stream

    /// The size service on a scratch tree with the real stream (0.1 s latency), the real walker,
    /// a manual clock and caches in memory (`cache` standing for the file).
    @MainActor final class LiveEngine {
        let scratch: Scratch
        let root: String
        let feed = FSEventsChangeFeed(latency: 0.1)
        let clock = ManualClock()
        let cache: MemorySizeCache
        let volatile = MemorySizeCache()
        let trace = WalkTrace()
        let locations: ProtectedLocations
        let service: FolderSizeService
        private var kept: [SizeObservation] = []

        init(scratch: Scratch, cache: MemorySizeCache = MemorySizeCache(), limits: FolderSizeService.Limits) throws {
            self.scratch = scratch
            self.cache = cache
            root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
            try scratch.makeFolder("home")
            locations = ProtectedLocations(home: root + "/home")
            service = FolderSizeService(
                cache: cache, volatileCache: volatile, feed: feed, walker: BulkWalker(), ejectGuard: nil,
                locations: locations, grants: PrivacyGrants(locations: locations), clock: clock, limits: limits)
            service.trace = trace
        }

        func path(_ relative: String) -> String { root + "/" + relative }

        /// `relative` observed as a row of the folder holding it.
        func observe(_ relative: String) throws -> SizeObservation {
            let path = path(relative)
            let context = try #require(FolderIdentity.resolve(URL(fileURLWithPath: FolderPath.parent(of: path)!)))
            let request = SizeRequest(path: path, context: context, fileID: SizeHarness.inode(path))
            let observation = service.observe(request, priority: .visible) { _ in }
            kept.append(observation)
            return observation
        }

        func advance(_ seconds: Double) async {
            clock.advance(.milliseconds(Int(seconds * 1000)))
            service.tick()
            _ = await eventually { service.runningWalkCount == 0 }
        }

        /// The stream and the watch of the folders above are made, and the stream's replay ends.
        /// A row the replay found changed (the tree was just made: its events can get their IDs
        /// after a walk began) is computed again.
        func startStream(_ observations: [SizeObservation]) async -> Bool {
            await advance(1)
            _ = await eventually { !service.hasPendingWork || observations.allSatisfy { !$0.state.isStale } }
            await advance(5)
            return await eventually { observations.allSatisfy { $0.state.size != nil && !$0.state.isStale } }
        }

        func cached(_ relative: String) -> CachedSize? {
            volatile.row(volume: "boot", path: path(relative)) ?? cache.row(volume: "boot", path: path(relative))
        }

        /// Ends the observations and the stream (a quit).
        func quit() {
            service.flush()
            for observation in kept { observation.cancelNow() }
            kept = []
            feed.watch(volume: "boot", paths: [], exclusions: [], since: nil)
            feed.watchMoves(volume: "boot", folders: [])
        }
    }

    /// In a session: the rows of a window (`c1`, `c2`) are watched, and the folder holding them,
    /// or the one above it, moves away and back with a change below `c1` made at the other path.
    /// FSEvents' `RootChanged` named `c2` only, and `c1`'s old total stayed, shown as current
    /// (the review's `engine-above3.sh` and `lostrootc-ctl.sh`).
    @Test(arguments: Moved.allCases)
    func rowsBelowAFolderMovedAwayAndBackWhileWatchedAreComputedAgain(_ moved: Moved) async throws {
        let scratch = try Scratch()
        try await Self.makeSettledRows(scratch, under: moved.rows)
        let engine = try LiveEngine(scratch: scratch, limits: SizeMoveTests.limits)
        defer { engine.quit() }
        let c1 = try engine.observe(moved.rows + "/c1")
        let c2 = try engine.observe(moved.rows + "/c2")
        _ = await eventually { engine.service.runningWalkCount == 0 && c1.state.size != nil && c2.state.size != nil }
        #expect(c1.state.size?.logical == 150)
        #expect(await engine.startStream([c1, c2]))
        try await Task.sleep(for: .milliseconds(200))

        try Self.moveAwayAndBack(scratch, moved.moved, rows: moved.rows)
        #expect(await eventually(within: 3) { engine.cached(moved.rows + "/c1") == nil || engine.cached(moved.rows + "/c1")?.dirty == true })
        #expect(c1.state.isStale)
        try await Task.sleep(for: .milliseconds(300))
        await engine.advance(3)
        #expect(c1.state == .ready(FolderSize(logical: 100, files: 10, folders: 1), stale: false))
        #expect(c2.state.size?.logical == 50)
    }

    /// The same move, then the session goes on past it and quits: the rows were recorded as
    /// watched through the move, and the next session trusted `c1`'s old total for good (the
    /// review's `lostrootc-ctl.sh`, next session). `watchedMargin` 0: as if the move were more
    /// than 10 s older than the quit.
    @Test func rowsBelowAFolderMovedWhileWatchedAreNotTrustedNextSession() async throws {
        let scratch = try Scratch()
        try await Self.makeSettledRows(scratch, under: "t/X")
        var limits = SizeMoveTests.limits
        limits.watchedMargin = 0
        let first = try LiveEngine(scratch: scratch, limits: limits)
        let c1 = try first.observe("t/X/c1")
        let c2 = try first.observe("t/X/c2")
        _ = await eventually { first.service.runningWalkCount == 0 && c1.state.size != nil && c2.state.size != nil }
        #expect(await first.startStream([c1, c2]))
        try await Task.sleep(for: .milliseconds(200))
        try Self.moveAwayAndBack(scratch, "t/X", rows: "t/X")
        // What the stream and the watch had to say is delivered; then a quit, nothing recomputed.
        try await Task.sleep(for: .milliseconds(800))
        first.quit()

        let second = try LiveEngine(scratch: scratch, cache: first.cache, limits: limits)
        defer { second.quit() }
        let again = try second.observe("t/X/c1")
        await second.advance(1)
        _ = await eventually(within: 3) { second.service.runningWalkCount == 0 && !again.state.isStale && again.state.size != nil }
        await second.advance(3)
        #expect(again.state == .ready(FolderSize(logical: 100, files: 10, folders: 1), stale: false))
    }

    // MARK: The engine, with the fake stream

    /// Rule 6a: the feed asks to watch the folders above the observed rows (up to the volume's
    /// root, excluded), and a move found there drops every row below it, computed again.
    @Test func folderAboveMovedDropsTheRowsBelowIt() async throws {
        let h = try SizeHarness()
        let c1 = try h.observe("t/X/c1", context: "t/X")
        let c2 = try h.observe("t/X/c2", context: "t/X")
        await h.settle()
        await h.startStream()
        let asked = try #require(h.feed.movesAsked["boot"])
        #expect(asked.contains(h.path("t/X")) && asked.contains(h.path("t")) && asked.contains(h.root))
        #expect(!asked.contains(h.path("t/X/c1")) && !asked.contains("/"))
        h.fake.respond { _ in FakeWalker.completed(70) }

        h.feed.moveFound(h.path("t/X"))
        #expect(h.cached("t/X/c1") == nil && h.cached("t/X/c2") == nil)
        #expect(c1.state == SizeHarness.ready(100, stale: true))
        await h.advance(3)
        #expect(c1.state == SizeHarness.ready(70))
        #expect(c2.state == SizeHarness.ready(70))
    }

    /// A folder found moved may not be watched any more (the feed opens it again at its path,
    /// where nothing may be): it no longer counts as watched (for rule 6 too), and the service
    /// asks for it again with the cover.
    @Test func folderFoundMovedIsAskedForAgain() async throws {
        let h = try SizeHarness()
        _ = try h.observe("t/X/c1", context: "t/X")
        _ = try h.observe("t/X/c2", context: "t/X")
        await h.settle()
        await h.startStream()
        #expect(h.feed.movesAsked["boot"]?.contains(h.path("t/X")) == true)
        let asks = h.feed.movesAskCount
        h.feed.moveFound(h.path("t/X"))
        await h.advance(3)
        #expect(h.feed.movesAskCount > asks)
        #expect(h.feed.movesAsked["boot"]?.contains(h.path("t/X")) == true)
    }

    /// A walk starting below a folder watches that folder's moves at once, not after the
    /// stream's debounce; one running when it moves saves its total dirty.
    @Test func walkBelowAFolderThatMovesSavesItsTotalDirty() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        let c1 = try h.observe("t/X/c1", context: "t/X")
        #expect(await eventually { h.fake.running == 1 })
        #expect(h.feed.movesAsked["boot"]?.contains(h.path("t/X")) == true)
        #expect(h.feed.watches.isEmpty)
        h.feed.moveFound(h.path("t/X"))
        h.fake.release()
        await h.settle()
        #expect(c1.state.isStale)
        #expect(h.cached("t/X/c1")?.dirty == true)
    }

    /// Where a folder above cannot be watched (a network volume, a folder that cannot be
    /// opened), a `RootChanged` for one row drops the rows beside it below that folder: FSEvents
    /// names only one of them.
    @Test func rootChangedDropsTheRowsBesideItBelowAFolderNotWatched() async throws {
        let h = try SizeHarness()
        h.feed.unwatchable = Set([h.path("t/X")])
        let c1 = try h.observe("t/X/c1", context: "t/X")
        let c2 = try h.observe("t/X/c2", context: "t/X")
        await h.settle()
        await h.startStream()
        h.fake.respond { _ in FakeWalker.completed(70) }
        h.feed.send([ChangeEvent(path: h.path("t/X/c2"), flags: .rootChanged, id: 0)])
        #expect(h.cached("t/X/c1") == nil)
        #expect(c1.state.isStale)
        await h.advance(3)
        #expect(c1.state == SizeHarness.ready(70))
        #expect(c2.state == SizeHarness.ready(70))
    }

    /// The control: where the folders above are watched, a `RootChanged` for one row is that
    /// row's own move (a move above is named by the watch), and the rows beside it are kept.
    @Test func rootChangedKeepsTheRowsBesideItBelowFoldersWatched() async throws {
        let h = try SizeHarness()
        let c1 = try h.observe("t/X/c1", context: "t/X")
        _ = try h.observe("t/X/c2", context: "t/X")
        await h.settle()
        await h.startStream()
        h.fake.respond { _ in FakeWalker.completed(70) }
        h.feed.send([ChangeEvent(path: h.path("t/X/c2"), flags: .rootChanged, id: 0)])
        #expect(h.cached("t/X/c1") != nil)
        await h.advance(3)
        #expect(c1.state == SizeHarness.ready(100))
        #expect(h.fake.roots.filter { $0 == h.path("t/X/c1") }.count == 1)
    }

    /// A replaced stream's late event is mapped, but rows are not recorded as checked through it:
    /// the current stream may still deliver a change of theirs with a lower ID (its live events
    /// come a latency after its replay), which would then be ignored, there and next session.
    @Test func replacedStreamsLateEventDoesNotRaiseCheckedIDs() async throws {
        let h = try SizeHarness()
        h.fake.respond { _ in FakeWalker.completed(100, milliseconds: 500) }
        let a = try h.observe("t/a", context: "t")
        await h.settle()
        await h.startStream()
        #expect(h.cached("t/a") != nil)
        h.feed.send([ChangeEvent(path: h.path("elsewhere"), flags: .replacedStream, id: 5000)])
        h.service.flush()
        #expect((h.cached("t/a")?.checkedID ?? .max) < 3000)
        // The current stream's own change in a, older than the replaced stream's event.
        h.feed.send([ChangeEvent(path: h.path("t/a"), id: 3000)])
        #expect(h.cached("t/a")?.dirty == true)
        #expect(a.state.isStale)
    }

    /// A move found just before quitting drops the rows below it before they are recorded as
    /// watched: written down as checked, they would be trusted next time.
    @Test func moveFoundJustBeforeQuitIsNotRecordedAsWatched() async throws {
        let h = try SizeHarness()
        h.fake.respond { _ in FakeWalker.completed(100, milliseconds: 500) }
        _ = try h.observe("t/X/c1", context: "t/X")
        await h.settle()
        await h.startStream()
        h.feed.change(h.path("elsewhere"))
        #expect(h.cache.row(volume: "boot", path: h.path("t/X/c1")) != nil)
        h.feed.pendingMoves = [("boot", h.path("t/X"))]
        h.service.flush()
        #expect(h.cache.row(volume: "boot", path: h.path("t/X/c1")) == nil)
    }

    // MARK: Rule 4a and event IDs

    /// A replay starts at the oldest checked ID of the rows it vouches for: a folder renamed away
    /// and back before its own row was computed is named again, and that row was dropped and
    /// walked again (the review's `VerifyR2ExtraTests`). Rules 2–3 compare IDs; rule 4a now does.
    @Test func replayedMoveOlderThanTheRowDoesNotWalkItAgain() async throws {
        let h = try SizeHarness(realWalker: true, limits: SizeMoveTests.limits) { try SizeMoveTests.makeProject($0.scratch) }
        // pkgB is watched, then leaves the stream: its rows are checked through an older ID.
        let b = try h.observe("t/proj/nm/pkgB", context: "t/proj/nm")
        await h.settle()
        await h.startStream()
        #expect(b.state.size?.logical == 50)
        b.cancelNow()
        await h.advance(1)
        let bChecked = try #require(h.cache.oldestChecked(volume: "boot", under: h.path("t/proj/nm/pkgB")))
        // pkgA is renamed away and back while nothing watches it, then computed.
        try h.scratch.move("t/proj/nm/pkgA", to: "t/proj/nm/pkgA.bak")
        try h.scratch.move("t/proj/nm/pkgA.bak", to: "t/proj/nm/pkgA")
        let move = FileLevelEvents.mapped(
            [
                ("t/proj/nm/pkgA", FileLevelEvents.dirRenamed), ("t/proj/nm/pkgA.bak", FileLevelEvents.dirRenamed),
                ("t/proj/nm/pkgA.bak", FileLevelEvents.dirRenamed), ("t/proj/nm/pkgA", FileLevelEvents.dirRenamed),
            ], under: h.root, feed: h.feed)
        let a = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        await h.settle()
        await h.startStream()
        #expect(a.state.size?.logical == 100)
        #expect(try #require(h.cache.row(volume: "boot", path: h.path("t/proj/nm/pkgA"))).eventID >= move.map(\.id).max()!)
        a.cancelNow()
        h.service.flush()

        // Next session shows both: its replay starts at pkgB's older checked ID and holds pkgA's
        // move, which pkgA's row already reflects.
        let session = SizeMoveTests.Session(after: h)
        let a2 = session.observe(try h.request("t/proj/nm/pkgA", context: "t/proj/nm"))
        let b2 = session.observe(try h.request("t/proj/nm/pkgB", context: "t/proj/nm"))
        await session.advance(1)
        #expect(try #require(session.feed.watches.last?.since) <= bChecked)
        session.feed.send(move)
        session.feed.historyDone()
        await session.advance(3)
        #expect(a2.state.size?.logical == 100)
        #expect(!a2.state.isStale)
        #expect(b2.state.size?.logical == 50)
        #expect(session.trace.paths.isEmpty, "walked again: \(session.trace.paths)")
    }

    /// The cache side of rule 4a: only rows computed and checked before the move go.
    @Test func cacheDeletesOnlyRowsOlderThanTheMove() {
        let cache = MemorySizeCache()
        cache.save(
            volume: "v",
            rows: [
                CachedSize(path: "/v/a", fileID: nil, size: FolderSize(logical: 1), eventID: 100),
                CachedSize(path: "/v/a/old", fileID: nil, size: FolderSize(logical: 1), eventID: 100, checkedID: 300),
                CachedSize(path: "/v/a/new", fileID: nil, size: FolderSize(logical: 1), eventID: 300),
                CachedSize(path: "/v/a/older", fileID: nil, size: FolderSize(logical: 1), eventID: 50),
                CachedSize(path: "/v/ab", fileID: nil, size: FolderSize(logical: 1), eventID: 50),
            ])
        #expect(Set(cache.deleteSubtree(volume: "v", root: "/v/a", before: 200)) == ["/v/a", "/v/a/older"])
        #expect(Set(cache.paths(volume: "v")) == ["/v/a/old", "/v/a/new", "/v/ab"])
    }

    // MARK: FAT, for real

    /// Opt-in (`MX_VOLUME_TESTS=1`, `MX_VOLUME_DIR`, `MX_FAT_IMAGE`): the in-session case on a FAT
    /// image, where a rename changes neither inodes nor times. Mounted `-nobrowse` outside a path
    /// holding "/Users/", the volume keeps no event history (`FSEventsCopyUUIDForDevice` is NULL
    /// [measured]); under one it keeps one, as a stick mounted the usual way does (follow round,
    /// m1), and FAT is still never trusted with totals (`FolderSizeService.volumeState`). Either
    /// way nothing is written down, so the next session walks again.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
    func rowsBelowAFolderMovedAwayAndBackOnFATAreComputedAgain() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = try #require(environment["MX_VOLUME_DIR"])
        let image = try #require(environment["MX_FAT_IMAGE"])
        let base = URL(fileURLWithPath: directory).appendingPathComponent("watched-\(UUID().uuidString)")
        let mountPoint = base.appendingPathComponent("fat")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let copy = base.appendingPathComponent("fat.dmg")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, copy.path]) == 0)
        defer { _ = hdiutil(["detach", mountPoint.path, "-force"]) }
        let volume = try #require(FolderIdentity.canonicalPath(of: mountPoint))
        let disk = SizeMoveTests.FakeDisk(volume)
        let manager = FileManager.default
        for folder in ["t/X/c1/lib/old", "t/X/c2", "outside"] {
            try manager.createDirectory(atPath: volume + "/" + folder, withIntermediateDirectories: true)
        }
        for index in 0..<10 { try Data(count: 10).write(to: URL(fileURLWithPath: volume + "/t/X/c1/lib/f\(index)")) }
        for index in 0..<5 { try Data(count: 10).write(to: URL(fileURLWithPath: volume + "/t/X/c1/lib/old/g\(index)")) }
        for index in 0..<5 { try Data(count: 10).write(to: URL(fileURLWithPath: volume + "/t/X/c2/f\(index)")) }

        let feed = FSEventsChangeFeed(latency: 0.1)
        var info = stat()
        #expect(stat(volume, &info) == 0)
        if !mountPoint.path.contains("/Users/") { #expect(feed.historyUUID(forDevice: info.st_dev) == nil) }
        let clock = ManualClock()
        let cache = MemorySizeCache()
        let volatile = MemorySizeCache()
        let locations = ProtectedLocations(home: volume + "/home")
        let service = FolderSizeService(
            cache: cache, volatileCache: volatile, feed: feed, walker: BulkWalker(), ejectGuard: nil, locations: locations,
            grants: PrivacyGrants(locations: locations), clock: clock, limits: SizeMoveTests.limits)
        let context = try #require(FolderIdentity.resolve(URL(fileURLWithPath: volume + "/t/X", isDirectory: true)))
        #expect(!context.supportsPersistentIDs)
        let observations = ["c1", "c2"].map { name in
            let path = volume + "/t/X/" + name
            return service.observe(SizeRequest(path: path, context: context, fileID: SizeHarness.inode(path)), priority: .visible) { _ in }
        }
        defer {
            for observation in observations { observation.cancelNow() }
            feed.watch(volume: context.key.volume, paths: [], exclusions: [], since: nil)
            feed.watchMoves(volume: context.key.volume, folders: [])
        }
        let c1 = observations[0]
        #expect(await eventually { service.runningWalkCount == 0 && observations.allSatisfy { $0.state.size != nil } })
        let before = disk.total("t/X/c1")
        #expect(c1.state.size?.logical == before)
        clock.advance(.seconds(1))
        service.tick()
        try await Task.sleep(for: .milliseconds(500))

        try manager.moveItem(atPath: volume + "/t/X", toPath: volume + "/t/X.bak")
        try manager.moveItem(atPath: volume + "/t/X.bak/c1/lib/old", toPath: volume + "/outside/old")
        try manager.moveItem(atPath: volume + "/t/X.bak", toPath: volume + "/t/X")
        #expect(await eventually(within: 3) { c1.state.isStale })
        try await Task.sleep(for: .milliseconds(500))
        clock.advance(.seconds(3))
        service.tick()
        let after = disk.total("t/X/c1")
        #expect(after < before)
        #expect(await eventually { service.runningWalkCount == 0 && c1.state.size?.logical == after })
        #expect(!c1.state.isStale, "\(c1.state) \(after)")
        #expect(cache.rowCount == 0)
    }
}
