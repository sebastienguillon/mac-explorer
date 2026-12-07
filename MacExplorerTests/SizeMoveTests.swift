import CoreServices
import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// Step 2, review round 2: a cached total is never composed or shown as current after its folder,
/// or a folder above it, moved away and back, whatever happened afterwards: in a session and
/// between sessions on APFS, on a volume without event history (FAT, exFAT), and while a walk
/// runs. The tree is the review's (`check/scripts/moveback.sh`), smaller: `t/proj` holds
/// `readme`, `nm/pkgA/lib` (10 files) and `nm/pkgB` (5 files), 10 bytes each, 160 bytes in all;
/// while `nm` (or `proj`) is elsewhere, 5 files of `lib` are removed: 110 bytes.
@Suite("Size engine: folders moved away and back")
@MainActor struct SizeMoveTests {
    /// Small checkpoints (5 files), and every shown row written down.
    static var limits: FolderSizeService.Limits {
        var limits = FolderSizeService.Limits.default
        limits.checkpointFiles = 5
        limits.persistFiles = 1
        return limits
    }

    static func makeProject(_ scratch: Scratch) throws {
        try scratch.makeFolder("t/proj/nm/pkgA/lib")
        try scratch.makeFolder("t/proj/nm/pkgB")
        try scratch.makeFile("t/proj/readme", bytes: 10)
        for index in 0..<10 { try scratch.makeFile("t/proj/nm/pkgA/lib/f\(index)", bytes: 10) }
        for index in 0..<5 { try scratch.makeFile("t/proj/nm/pkgB/f\(index)", bytes: 10) }
    }

    /// `folder` (`t/proj/nm` or `t/proj`) moved to `<folder>.bak`, 5 files of `lib` removed
    /// there, moved back; `mask`: then a file made in `t/proj/nm`, which gives it a change time
    /// equal to its modification time, as a change in place does.
    static func moveAwayAndBack(_ scratch: Scratch, _ folder: String, mask: Bool) throws {
        try scratch.move(folder, to: folder + ".bak")
        let lib = "t/proj/nm/pkgA/lib".replacingOccurrences(of: folder, with: folder + ".bak")
        for index in 0..<5 { try FileManager.default.removeItem(at: scratch.url(lib + "/f\(index)")) }
        try scratch.move(folder + ".bak", to: folder)
        if mask { try scratch.makeFile("t/proj/nm/.lock", bytes: 0) }
    }

    /// What a file-level stream reports for `moveAwayAndBack(_, "t/proj/nm", mask:)`.
    static func nmEvents(mask: Bool) -> [(String, Int)] {
        var events: [(String, Int)] = [("t/proj/nm", FileLevelEvents.dirRenamed), ("t/proj/nm.bak", FileLevelEvents.dirRenamed)]
        events += (0..<5).map { ("t/proj/nm.bak/pkgA/lib/f\($0)", FileLevelEvents.removed) }
        events += [("t/proj/nm.bak", FileLevelEvents.dirRenamed), ("t/proj/nm", FileLevelEvents.dirRenamed)]
        if mask { events.append(("t/proj/nm/.lock", FileLevelEvents.created)) }
        return events
    }

    // MARK: The feed

    /// An item that changed is a change of its folder; a folder renamed or removed is also named
    /// at its own path; what concerns the stream itself keeps its path.
    @Test func fileLevelEventsAreMappedToFolders() {
        func mapped(_ path: String, _ flags: Int) -> [String] {
            ChangeEvent.folderChanges(path: path, flags: UInt32(flags)).map {
                $0.path + ($0.flags.contains(.folderMoved) ? " moved" : "") + ($0.flags.contains(.mustScanSubDirs) ? " scan" : "")
            }
        }
        #expect(mapped("/a/b/f", FileLevelEvents.created) == ["/a/b"])
        #expect(mapped("/a/b/c", FileLevelEvents.dirCreated) == ["/a/b"])
        #expect(mapped("/a/b/c", FileLevelEvents.dirRenamed) == ["/a/b", "/a/b/c moved"])
        #expect(mapped("/a/b/c", FileLevelEvents.dirRemoved) == ["/a/b", "/a/b/c moved"])
        // A file renamed is a change of its folder only.
        #expect(mapped("/a/b/f", kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile) == ["/a/b"])
        // History coalesces a folder's events, flags included.
        let coalesced = kFSEventStreamEventFlagItemCreated | FileLevelEvents.dirRenamed | kFSEventStreamEventFlagItemXattrMod
        #expect(mapped("/a/nm", coalesced) == ["/a", "/a/nm moved"])
        #expect(mapped("/a/b/", kFSEventStreamEventFlagMustScanSubDirs) == ["/a/b scan"])
        #expect(mapped("/a/b", kFSEventStreamEventFlagRootChanged).count == 1)
        #expect(mapped("/a/b", 0) == ["/a/b"])
    }

    /// The real stream names a folder moved away and back at both paths, live and replayed from
    /// the history, with what changed deeper reported under the other path. A stream over a
    /// folder inside it replays nothing of it: why rows coming back into view are checked
    /// against the folders above them.
    @Test func feedNamesAFolderMovedAwayAndBack() async throws {
        let scratch = try Scratch()
        try scratch.makeFolder("w/proj/nm/pkgA/lib")
        try scratch.makeFile("w/proj/nm/pkgA/lib/f0", bytes: 1)
        try scratch.makeFile("w/proj/nm/pkgA/lib/f1", bytes: 1)
        let proj = try #require(FolderIdentity.canonicalPath(of: scratch.url("w/proj")))
        let nm = proj + "/nm"
        let bak = proj + "/nm.bak"
        let feed = FSEventsChangeFeed(latency: 0.1)
        var received: [ChangeEvent] = []
        feed.onEvents = { _, events in received += events }
        defer { feed.watch(volume: "boot", paths: [], exclusions: [], since: nil) }
        try await Task.sleep(for: .milliseconds(200))
        let before = feed.currentEventID
        #expect(feed.watch(volume: "boot", paths: [proj], exclusions: [], since: nil))
        try await Task.sleep(for: .milliseconds(300))
        try scratch.move("w/proj/nm", to: "w/proj/nm.bak")
        try FileManager.default.removeItem(at: scratch.url("w/proj/nm.bak/pkgA/lib/f0"))
        try scratch.move("w/proj/nm.bak", to: "w/proj/nm")
        try scratch.makeFile("w/proj/nm/.lock", bytes: 0)
        func moved(_ path: String) -> Bool { received.contains { $0.path == path && $0.flags.contains(.folderMoved) } }
        #expect(await eventually(within: 5) { moved(nm) && moved(bak) && received.contains { $0.path == bak + "/pkgA/lib" } })
        #expect(received.contains { $0.path == proj && $0.flags.isEmpty })

        received = []
        #expect(feed.watch(volume: "boot", paths: [proj], exclusions: [], since: before))
        #expect(await eventually(within: 5) { received.contains { $0.flags.contains(.historyDone) } })
        #expect(moved(nm))
        #expect(moved(bak))

        received = []
        #expect(feed.watch(volume: "boot", paths: [nm + "/pkgA"], exclusions: [], since: before))
        #expect(await eventually(within: 5) { received.contains { $0.flags.contains(.historyDone) } })
        #expect(received.allSatisfy { $0.flags.contains(.historyDone) })
    }

    // MARK: In a session

    /// The review's case: `nm` moved away, changed deeper, moved back, then a file made in it.
    /// Its change time then equals its modification time, as after a change in place, so the
    /// change times said nothing, and `pkgA`'s old total was composed into every recompute
    /// above it and saved clean. The folder's own events drop its rows, whatever followed.
    @Test func deeperTotalIsNotComposedAfterAMoveMaskedByALaterChange() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let proj = try h.observe("t/proj", context: "t")
        await h.settle()
        #expect(proj.state.size?.logical == 160)
        await h.startStream()
        #expect(h.cached("t/proj/nm/pkgA")?.size.logical == 100)
        try Self.moveAwayAndBack(h.scratch, "t/proj/nm", mask: true)
        h.feed.send(FileLevelEvents.mapped(Self.nmEvents(mask: true), under: h.root, feed: h.feed))
        #expect(proj.state.isStale)
        await h.advance(3)
        #expect(proj.state.size?.logical == 110)
        #expect(proj.state.size?.files == 12)
        #expect(!proj.state.isStale)
        // No clean row keeps an old total.
        for (relative, bytes) in [("t/proj/nm", 100), ("t/proj/nm/pkgA", 50), ("t/proj/nm/pkgA/lib", 50)] {
            let row = h.cached(relative)
            #expect(row == nil || row?.dirty == true || row?.size.logical == Int64(bytes), "\(relative)")
        }
    }

    /// On a volume without event history (FAT, exFAT): a rename there leaves the inode and the
    /// times alone [measured], and the child check never ran on such a volume. Its live events
    /// name the folder [measured on FAT].
    @Test func moveIsFoundInASessionOnAVolumeWithoutHistory() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits, uuid: nil) { try Self.makeProject($0.scratch) }
        let proj = try h.observe("t/proj", context: "t")
        await h.settle()
        #expect(proj.state.size?.logical == 160)
        try Self.moveAwayAndBack(h.scratch, "t/proj/nm", mask: false)
        h.feed.send(FileLevelEvents.mapped(Self.nmEvents(mask: false), under: h.root, feed: h.feed))
        await h.advance(3)
        #expect(proj.state.size?.logical == 110)
        #expect(!proj.state.isStale)
    }

    /// A file added inside a big folder keeps the rows next to it: the recompute composes them.
    @Test func changeInPlaceKeepsTheRowsBesideIt() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let proj = try h.observe("t/proj", context: "t")
        await h.settle()
        await h.startStream()
        try h.scratch.makeFile("t/proj/nm/pkgA/lib/new", bytes: 10)
        h.feed.send(
            FileLevelEvents.mapped([("t/proj/nm/pkgA/lib/new", FileLevelEvents.created)], under: h.root, feed: h.feed))
        let opened = h.trace.paths.count
        await h.advance(3)
        #expect(proj.state.size?.logical == 170)
        #expect(h.cached("t/proj/nm/pkgB") != nil)
        #expect(!h.trace.paths.dropFirst(opened).contains(h.path("t/proj/nm/pkgB")))
        #expect(h.trace.paths.dropFirst(opened).contains(h.path("t/proj/nm/pkgA/lib")))
    }

    /// A walk running while a folder below its root moves may have read or composed it before:
    /// what it saves there is dirty, not only its root.
    @Test func walkRunningWhileAFolderMovesSavesItsRowsDirty() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        h.fake.respond { job in
            FakeWalker.completed(
                160, files: 2000,
                checkpoints: [CheckpointRow(path: job.root + "/nm/pkgA", fileID: nil, size: FolderSize(logical: 100, files: 1500))])
        }
        let proj = try h.observe("t/proj", context: "t")
        #expect(await eventually { h.fake.running == 1 })
        h.feed.send([ChangeEvent(path: h.path("t/proj/nm"), flags: .folderMoved, id: h.feed.currentEventID + 1)])
        h.fake.release()
        await h.settle()
        #expect(h.cached("t/proj/nm/pkgA")?.dirty == true)
        #expect(proj.state.isStale)
    }

    /// The same when the walk's own root moves (`rootChanged`, which carries no event ID).
    @Test func walkRunningWhileItsRootMovesSavesItDirty() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        let pkgA = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        #expect(await eventually { h.fake.running == 1 })
        h.feed.send([ChangeEvent(path: h.path("t/proj/nm/pkgA"), flags: .rootChanged, id: 0)])
        h.fake.release()
        await h.settle()
        #expect(pkgA.state.isStale)
        #expect(h.cached("t/proj/nm/pkgA")?.dirty == true)
    }

    // MARK: Between sessions

    /// A second launch on the same file cache: new service, feed, clock and session memory.
    @MainActor final class Session {
        let feed = FakeFeed()
        let clock = ManualClock()
        let volatile = MemorySizeCache()
        let trace = WalkTrace()
        let service: FolderSizeService
        private var kept: [SizeObservation] = []

        init(after h: SizeHarness) {
            feed.currentEventID = h.feed.currentEventID
            service = FolderSizeService(
                cache: h.cache, volatileCache: volatile, feed: feed, walker: BulkWalker(), ejectGuard: nil,
                locations: h.locations, grants: h.grants, clock: clock, limits: SizeMoveTests.limits)
            service.trace = trace
        }

        func observe(_ request: SizeRequest) -> SizeObservation {
            let observation = service.observe(request, priority: .visible) { _ in }
            kept.append(observation)
            return observation
        }

        func advance(_ seconds: Double) async {
            clock.advance(.milliseconds(Int(seconds * 1000)))
            service.tick()
            _ = await eventually { service.runningWalkCount == 0 }
        }
    }

    /// Session 1 sizes `proj` and quits; `nm` is moved away, changed and moved back (then a file
    /// made in it) while the app is not running; session 2 replays the history from the rows'
    /// checked IDs. The replay names `nm` (moved) at its path, inside the watched `proj`.
    @Test func deeperTotalIsNotComposedAfterAMoveBetweenSessions() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let first = try h.observe("t/proj", context: "t")
        await h.settle()
        await h.startStream()
        first.cancelNow()
        h.service.flush()
        #expect(h.cache.row(volume: "boot", path: h.path("t/proj/nm/pkgA"))?.size.logical == 100)

        try Self.moveAwayAndBack(h.scratch, "t/proj/nm", mask: true)
        let session = Session(after: h)
        let proj = session.observe(try h.request("t/proj", context: "t"))
        #expect(proj.state.isStale)
        await session.advance(1)
        #expect(session.feed.watches.last?.since != nil)
        session.feed.send(FileLevelEvents.mapped(Self.nmEvents(mask: true), under: h.root, feed: session.feed))
        session.feed.historyDone()
        await session.advance(3)
        #expect(proj.state.size?.logical == 110)
        #expect(!proj.state.isStale)
        #expect(h.cache.row(volume: "boot", path: h.path("t/proj/nm/pkgA")).map { $0.size.logical == 50 } ?? true)
    }

    /// Session 1 shows `nm`'s rows (`pkgA`, `pkgB`): the stream watches those two only. `proj`,
    /// above them, is moved away, changed below and moved back while the app is not running: no
    /// event under the rows, nothing in their replay. The move set the change times of `proj`
    /// and of `t`: the stream also replays `proj`, whose history names the move at its own path
    /// (measured: "proj Renamed|IsDir"), and the rows are dropped and computed again.
    @Test(arguments: [false, true])
    func rowsBelowAFolderMovedUnseenAreDropped(mask: Bool) async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let firstA = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        let firstB = try h.observe("t/proj/nm/pkgB", context: "t/proj/nm")
        await h.settle()
        await h.startStream()
        #expect(firstA.state.size?.logical == 100)
        firstA.cancelNow()
        firstB.cancelNow()
        h.service.flush()

        try Self.moveAwayAndBack(h.scratch, "t/proj", mask: mask)
        let session = Session(after: h)
        let pkgA = session.observe(try h.request("t/proj/nm/pkgA", context: "t/proj/nm"))
        let pkgB = session.observe(try h.request("t/proj/nm/pkgB", context: "t/proj/nm"))
        await session.advance(1)
        #expect(pkgA.state.isStale)
        let watch = try #require(session.feed.watches.last)
        #expect(watch.paths == [h.path("t/proj")])
        #expect(watch.since == h.cache.oldestChecked(volume: "boot", under: h.path("t/proj/nm")))
        // What the history holds at and below `proj` (the changes made at `proj.bak` are not).
        session.feed.send(
            FileLevelEvents.mapped(
                [("t/proj", FileLevelEvents.dirRenamed)] + (mask ? [("t/proj/nm/.lock", FileLevelEvents.created)] : []),
                under: h.root, feed: session.feed))
        session.feed.historyDone()
        await session.advance(3)
        #expect(pkgA.state.size?.logical == 50)
        #expect(!pkgA.state.isStale)
        #expect(pkgB.state.size?.logical == 50)
        // Its replay done, the stream watches the rows again, not `proj`.
        await session.advance(1)
        #expect(session.feed.watches.last?.paths == [h.path("t/proj/nm/pkgA"), h.path("t/proj/nm/pkgB")])
    }

    /// Two folders above the rows changed in place while the app was not running (a file added
    /// in `nm`, and one in `proj`): their times look like a move. The replay of `nm` names none,
    /// and the rows are trusted: nothing is walked.
    @Test func rowsBelowFoldersChangedInPlaceAreKeptAfterTheirReplay() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let first = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        await h.settle()
        await h.startStream()
        first.cancelNow()
        h.service.flush()

        try h.scratch.makeFile("t/proj/nm/.lock", bytes: 0)
        try h.scratch.makeFile("t/proj/new", bytes: 0)
        let session = Session(after: h)
        let pkgA = session.observe(try h.request("t/proj/nm/pkgA", context: "t/proj/nm"))
        await session.advance(1)
        #expect(session.feed.watches.last?.paths == [h.path("t/proj/nm")])
        session.feed.send(
            FileLevelEvents.mapped([("t/proj/nm/.lock", FileLevelEvents.created)], under: h.root, feed: session.feed))
        session.feed.historyDone()
        await session.advance(3)
        #expect(pkgA.state == .ready(FolderSize(logical: 100, files: 10, folders: 1), stale: false))
        #expect(session.trace.paths.isEmpty)
        await session.advance(1)
        #expect(session.feed.watches.last?.paths == [h.path("t/proj/nm/pkgA")])
    }

    /// On HFS+ a rename leaves the moved folder's times alone and changes its parent's only
    /// [measured on a `-nobrowse` image]: there, a change of the parent is enough to replay the
    /// folder. On APFS the folder's own time must have changed too: a file added in `t` alone
    /// (the parent of `proj`) asks for no replay of `proj`. Either way nothing is walked.
    @Test(arguments: ["apfs", "hfs"])
    func folderAboveIsReplayedAfterItsParentChangedWhereRenamesLeaveTimesAlone(fileSystem: String) async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let first = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        await h.settle()
        await h.startStream()
        first.cancelNow()
        h.service.flush()

        try h.scratch.makeFile("t/new", bytes: 0)
        let session = Session(after: h)
        session.service.fileSystemType = { _ in fileSystem }
        let pkgA = session.observe(try h.request("t/proj/nm/pkgA", context: "t/proj/nm"))
        await session.advance(1)
        let paths = try #require(session.feed.watches.last?.paths)
        if fileSystem == "hfs" {
            // `proj`, or a folder above it whose parent changed too (the temporary folder holding
            // the scratch tree changes whenever another test makes one).
            #expect(paths.count == 1 && FolderPath.isAtOrInside(h.path("t/proj"), paths[0]))
        } else {
            #expect(paths == [h.path("t/proj/nm/pkgA")])
        }
        session.feed.historyDone()
        await session.advance(3)
        #expect(pkgA.state == .ready(FolderSize(logical: 100, files: 10, folders: 1), stale: false))
        #expect(session.trace.paths.isEmpty)
    }

    /// The same move when no stream can be made: no replay will tell, and what came back below
    /// the folder is dropped rather than composed (`nm`'s total would use `pkgA`'s).
    @Test func rowsBelowAFolderThatMayHaveMovedAreDroppedWithoutAStream() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let first = try h.observe("t/proj/nm", context: "t/proj")
        await h.settle()
        await h.startStream()
        #expect(first.state.size?.logical == 150)
        first.cancelNow()
        h.service.flush()

        try Self.moveAwayAndBack(h.scratch, "t/proj", mask: false)
        let session = Session(after: h)
        session.feed.accepts = false
        let nm = session.observe(try h.request("t/proj/nm", context: "t/proj"))
        await session.advance(1)
        await session.advance(3)
        #expect(nm.state.size?.logical == 100)
    }

    /// In one session: rows out of view (the stream no longer watches them) while a folder above
    /// them moves away and back are dropped when they come back, as between sessions.
    @Test func rowsComingBackIntoViewAfterAMoveAboveAreDropped() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let first = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        await h.settle()
        await h.startStream()
        #expect(first.state.size?.logical == 100)
        first.cancelNow()
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [])

        try Self.moveAwayAndBack(h.scratch, "t/proj", mask: true)
        let again = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [h.path("t/proj")])
        h.feed.send(
            FileLevelEvents.mapped(
                [("t/proj", FileLevelEvents.dirRenamed), ("t/proj/nm/.lock", FileLevelEvents.created)], under: h.root,
                feed: h.feed))
        h.feed.historyDone()
        await h.advance(3)
        #expect(again.state.size?.logical == 50)
        #expect(!again.state.isStale)
    }

    /// The control: a file added in the folder holding the rows changes its times only, not its
    /// parent's: the rows are trusted once replayed, and nothing is walked.
    @Test func rowsBelowAFolderChangedInPlaceAreKept() async throws {
        let h = try SizeHarness(realWalker: true, limits: Self.limits) { try Self.makeProject($0.scratch) }
        let first = try h.observe("t/proj/nm/pkgA", context: "t/proj/nm")
        await h.settle()
        await h.startStream()
        first.cancelNow()
        h.service.flush()

        try h.scratch.makeFile("t/proj/nm/.lock", bytes: 0)
        let session = Session(after: h)
        let pkgA = session.observe(try h.request("t/proj/nm/pkgA", context: "t/proj/nm"))
        #expect(pkgA.state.isStale)
        await session.advance(1)
        session.feed.historyDone()
        await session.advance(3)
        #expect(pkgA.state == .ready(FolderSize(logical: 100, files: 10, folders: 1), stale: false))
        #expect(session.trace.paths.isEmpty)
    }

    /// FAT and exFAT keep their totals in memory, even where the disk has an event history: a
    /// rename there changes neither its inode nor its times, and such a disk is also written by
    /// computers that keep no history.
    @Test func volumeWithoutPersistentIDsKeepsItsRowsInMemory() async throws {
        let h = try SizeHarness()
        h.fake.respond { _ in FakeWalker.completed(100, milliseconds: 500) }
        let request = try h.request("fat/a")
        let context = FolderIdentity(
            key: FolderKey(volume: "FAT-TEST", path: request.context.key.path), url: request.context.url,
            inode: request.context.inode, volumeRootPath: request.context.volumeRootPath, supportsPersistentIDs: false)
        let fat = SizeRequest(path: request.path, context: context, fileID: request.fileID)
        let observation = h.service.observe(fat, priority: .visible) { _ in }
        await h.settle()
        #expect(observation.state == SizeHarness.ready(100))
        #expect(h.cache.rowCount == 0)
        #expect(h.volatile.row(volume: "FAT-TEST", path: request.path) != nil)
        observation.cancelNow()
    }

    // MARK: The cache

    /// How long rows were watched follows how far they were checked: raised with their checked
    /// ID, kept by rows the watch did not cover from its start.
    @Test func checkedTimeFollowsTheWatch() {
        let cache = MemorySizeCache()
        cache.save(
            volume: "v",
            rows: [
                CachedSize(path: "/v/a", fileID: nil, size: FolderSize(logical: 1), eventID: 500, computed: 100),
                CachedSize(path: "/v/a/old", fileID: nil, size: FolderSize(logical: 1), eventID: 100, computed: 50),
                CachedSize(path: "/v/b", fileID: nil, size: FolderSize(logical: 1), eventID: 500, computed: 100),
            ])
        #expect(cache.oldestCheckedAt(volume: "v", under: "/v/a") == 50)
        cache.setChecked(volume: "v", at: "/v/a", through: 900, watchedFrom: 400, time: 700)
        #expect(cache.row(volume: "v", path: "/v/a")?.checkedAt == 700)
        #expect(cache.row(volume: "v", path: "/v/a/old")?.checkedAt == 50)
        #expect(cache.row(volume: "v", path: "/v/b")?.checkedAt == 100)
        #expect(cache.row(volume: "v", path: "/v/a")?.computed == 100)
        #expect(cache.oldestCheckedAt(volume: "v", under: "/v/a") == 50)
        #expect(cache.oldestCheckedAt(volume: "v", under: "/v/c") == nil)
    }

    // MARK: FAT, for real

    /// Opt-in (`MX_VOLUME_TESTS=1`, `MX_VOLUME_DIR`, `MX_FAT_IMAGE`): on a FAT image, with the
    /// real stream and walker, `nm` moved away, changed deeper and moved back. Nothing of it shows
    /// in the inode or the times there; the stream's events do.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
    func moveOnFATIsFoundInASession() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = try #require(environment["MX_VOLUME_DIR"])
        let image = try #require(environment["MX_FAT_IMAGE"])
        let base = URL(fileURLWithPath: directory).appendingPathComponent("move-\(UUID().uuidString)")
        let mountPoint = base.appendingPathComponent("fat")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let copy = base.appendingPathComponent("fat.dmg")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, copy.path]) == 0)
        defer { _ = hdiutil(["detach", mountPoint.path, "-force"]) }
        let volume = try #require(FolderIdentity.canonicalPath(of: mountPoint))
        let disk = FakeDisk(volume)
        try disk.makeProject()

        let feed = FSEventsChangeFeed(latency: 0.1)
        let clock = ManualClock()
        let cache = MemorySizeCache()
        let volatile = MemorySizeCache()
        let locations = ProtectedLocations(home: volume + "/home")
        let service = FolderSizeService(
            cache: cache, volatileCache: volatile, feed: feed, walker: BulkWalker(), ejectGuard: nil, locations: locations,
            grants: PrivacyGrants(locations: locations), clock: clock, limits: Self.limits)
        let context = try #require(FolderIdentity.resolve(URL(fileURLWithPath: volume + "/t", isDirectory: true)))
        #expect(!context.supportsPersistentIDs)
        let proj = volume + "/t/proj"
        let observation = service.observe(
            SizeRequest(path: proj, context: context, fileID: SizeHarness.inode(proj)), priority: .visible
        ) { _ in }
        defer {
            observation.cancelNow()
            feed.watch(volume: context.key.volume, paths: [], exclusions: [], since: nil)
        }
        #expect(await eventually { service.runningWalkCount == 0 && observation.state.size != nil })
        // FAT keeps extended attributes in "._" files, counted too: the truth is read here.
        let before = disk.total("t/proj")
        #expect(observation.state.size?.logical == before, "\(observation.state)")
        #expect(volatile.row(volume: context.key.volume, path: proj + "/nm/pkgA") != nil)
        try await Task.sleep(for: .milliseconds(500))

        let inode = SizeHarness.inode(proj + "/nm")
        try disk.moveAwayAndBack()
        #expect(SizeHarness.inode(proj + "/nm") == inode)
        #expect(await eventually(within: 5) { volatile.row(volume: context.key.volume, path: proj + "/nm/pkgA") == nil })
        // Every event delivered before the recompute starts.
        try await Task.sleep(for: .milliseconds(500))
        clock.advance(.seconds(3))
        service.tick()
        let after = disk.total("t/proj")
        #expect(after < before)
        #expect(await eventually { service.runningWalkCount == 0 && observation.state.size?.logical == after })
        #expect(!observation.state.isStale, "\(observation.state) \(after)")
    }

    /// The same tree on a mounted volume (FileManager only).
    struct FakeDisk {
        let root: String

        init(_ root: String) { self.root = root }

        private func url(_ relative: String) -> URL { URL(fileURLWithPath: root + "/" + relative) }

        func makeProject() throws {
            let manager = FileManager.default
            try manager.createDirectory(at: url("t/proj/nm/pkgA/lib"), withIntermediateDirectories: true)
            try manager.createDirectory(at: url("t/proj/nm/pkgB"), withIntermediateDirectories: true)
            try Data(count: 10).write(to: url("t/proj/readme"))
            for index in 0..<10 { try Data(count: 10).write(to: url("t/proj/nm/pkgA/lib/f\(index)")) }
            for index in 0..<5 { try Data(count: 10).write(to: url("t/proj/nm/pkgB/f\(index)")) }
        }

        /// The logical size of the regular files below `relative`, as `readdir` and `lstat` see
        /// them ("._" files included: FAT keeps extended attributes in them, and the walker
        /// counts them; FileManager's enumerator leaves them out).
        func total(_ relative: String) -> Int64 {
            func bytes(_ path: String) -> Int64 {
                guard let directory = opendir(path) else { return 0 }
                defer { closedir(directory) }
                var sum: Int64 = 0
                while let entry = readdir(directory) {
                    let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
                    guard name != ".", name != ".." else { continue }
                    var info = stat()
                    guard lstat(path + "/" + name, &info) == 0 else { continue }
                    switch info.st_mode & S_IFMT {
                    case S_IFDIR: sum += bytes(path + "/" + name)
                    case S_IFREG: sum += Int64(info.st_size)
                    default: break
                    }
                }
                return sum
            }
            return bytes(root + "/" + relative)
        }

        func moveAwayAndBack() throws {
            let manager = FileManager.default
            try manager.moveItem(at: url("t/proj/nm"), to: url("t/proj/nm.bak"))
            for index in 0..<5 { try manager.removeItem(at: url("t/proj/nm.bak/pkgA/lib/f\(index)")) }
            try manager.moveItem(at: url("t/proj/nm.bak"), to: url("t/proj/nm"))
        }
    }
}
