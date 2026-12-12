import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Code check T2 to T8 (follow round): tests for mutations of the round that no test of the round noticed.
@Suite("Feed rules the round's first tests did not pin down")
@MainActor
struct FeedGapTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func shown(_ rig: FeedRig, _ places: [String]) throws -> [Int?] {
        rig.store.discardCache()
        return try places.map { try rig.store.overrides(for: rig.listed($0)).textSize }
    }

    /// M27 (collision rule 2 off). A folder below a renamed one was given a new choice at its
    /// new place before the plan: its older row, which the plan moves there, must not replace
    /// it. Rule 3 does not cover it: the folder's own inode is not in the burst's events.
    @Test func newerChoiceAtTheNewPlaceIsNotReplacedByTheOldRow() async throws {
        try scratch.makeFolder("r/P/c")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 10 }
        rig.store.update(try rig.listed("r/P/c")) { $0.textSize = 11 }
        try rig.rename("r/P", "r/P2")
        // Shown at its new place before the quiet ends, and given a new choice there.
        rig.store.update(try rig.listed("r/P2/c")) { $0.textSize = 17 }
        await rig.settle()
        let got = try shown(rig, ["r/P2", "r/P2/c"])
        let rows = try rig.rows().sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.textSize ?? 0)" }
        #expect(got == [10, 17], "shown \(got); rows \(rows)")
    }

    /// M34 (relevance: past the position cap, nothing relevant). Past 100,000 positions every
    /// fileID counts as relevant, so a huge burst is still planned, never dropped.
    @Test func pastThePositionCapEveryFileIsRelevant() {
        var events: [FolderEvent] = []
        for step in 0..<50 { events += renamed(1, "d\(step)", "d\(step + 1)", id: UInt64(10 + 2 * step)) }
        events += renamed(2, "zz", "zy", id: 500)
        let keys = (0..<2000).map { "d0/k\($0)" }
        #expect(FeedFollowing.relevance(entries: events, keys: keys) == [1, 2])
    }

    private func planRow(_ rig: FeedRig, at relative: String) throws -> FeedRow {
        let key = try rig.key(relative)
        let rows = try FeedRowReader(path: FolderIdentity.fileSystemPath(scratch.databaseURL)).rows(on: rig.volume)
        return try #require(rows.first { $0.key == key })
    }

    private func rowID(_ rig: FeedRig, at relative: String) throws -> Int64 {
        try #require(Int64(try rig.sql("SELECT id FROM folder_views WHERE path = '\(try rig.key(relative))'").first?.first ?? ""))
    }

    /// M38 (write: target occupants not checked). A row written at the target after the plan
    /// (the folder there was given a choice) makes the write drop the move.
    @Test func writeDropsAMoveOntoARowMadeSinceThePlan() async throws {
        try scratch.makeFolder("r/Q")
        try scratch.makeFolder("r/R")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/Q")) { $0.textSize = 15 }
        let row = try planRow(rig, at: "r/Q")
        // After the plan: the folder at r/R is given a choice.
        rig.store.update(try rig.listed("r/R")) { $0.textSize = 16 }
        let outcome = rig.store.applyFeedPlan(
            FeedPlan(volume: rig.volume, mount: rig.mount, moves: [FeedMove(row: row, to: try rig.key("r/R"))], replaced: []))
        #expect(outcome == .written(moved: 0, restored: 0))
        let rows = try rig.rows()
        #expect(rows["r/R"]?.textSize == 16, "r/R's own row was overwritten")
        #expect(rows["r/Q"]?.textSize == 15)
    }

    /// M39 (write: replaced row's mark not checked). The plan replaces an unmarked row at the
    /// target (rule 5); the folder there marks it before the write: it is no longer replaced.
    @Test func writeKeepsAReplacedRowMarkedSinceThePlan() async throws {
        try scratch.makeFolder("r/Q")
        try scratch.makeFolder("r/R")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/Q")) { $0.textSize = 15 }
        try rig.insert("r/R", textSize: 16, mark: nil, birth: nil, updated: 2)
        let row = try planRow(rig, at: "r/Q")
        let occupant = FeedOccupant(id: try rowID(rig, at: "r/R"), mark: nil)
        // After the plan: r/R's folder is read and marks its row (B4).
        let r = try rig.listed("r/R")
        try rig.sql("UPDATE folder_views SET made_for = \(r.inode), made_for_birth = 1 WHERE path = '\(try rig.key("r/R"))'")
        rig.store.discardCache()
        let outcome = rig.store.applyFeedPlan(
            FeedPlan(volume: rig.volume, mount: rig.mount, moves: [FeedMove(row: row, to: try rig.key("r/R"))], replaced: [occupant]))
        #expect(outcome == .written(moved: 0, restored: 0))
        let rows = try rig.rows()
        #expect(rows["r/R"]?.textSize == 16, "r/R's own row was replaced")
        #expect(rows["r/Q"]?.textSize == 15)
    }

    /// M40 (write: expired displaced rows used). A displaced row that expired between the plan
    /// and the write is not written.
    @Test func writeLeavesADisplacedRowThatExpiredSinceThePlan() async throws {
        try scratch.makeFolder("r/Photos")
        try scratch.makeFolder("r/Archive")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let now = Keys.Clock(Date().timeIntervalSince1970)
        rig.store.clock = { now.value }
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Archive")) { $0.textSize = 14 }
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Archive", "r/Elsewhere", told: false)
        try rig.rename("r/Photos", "r/Archive", told: false)
        rig.store.foldersMoved([(photos, try rig.listed("r/Archive"))])
        let held = rig.store.displacedRows(on: rig.volume)
        try #require(held.count == 1)
        now.value += 61
        let outcome = rig.store.applyFeedPlan(
            FeedPlan(volume: rig.volume, mount: rig.mount, moves: [FeedMove(row: held[0], to: try rig.key("r/Elsewhere"))], replaced: []))
        #expect(outcome == .written(moved: 0, restored: 0))
        #expect(try rig.rows()["r/Elsewhere"] == nil, "an expired displaced row was written")
    }

    /// M43 (write: cache kept). A folder read before the feed's write shows the row the write
    /// brought, with no other call to empty the cache.
    @Test func feedWriteEmptiesTheCache() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        // A window reads Q before the plan: nothing there yet, and that is cached.
        #expect(rig.store.overrides(for: try rig.listed("r/Q")).textSize == nil)
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
        #expect(rig.store.overrides(for: try rig.listed("r/Q")).textSize == 15, "Q still shows what was cached")
    }

    /// M44 (lifecycle: plan not discarded after a drop). Events dropped while a plan runs: the
    /// plan is discarded, as the design says.
    @Test func dropDuringAPlanDiscardsIt() async throws {
        try scratch.makeFolder("r/P")
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let root = try scratch.identity("")
        let gated = GatedProbe(VolumeFeedProbe(mount: root.volumeRootPath, device: info.st_dev))
        let rig = try await FeedRig(scratch, probe: gated, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        (rig.clock as? FakeFeedClock)?.advance(by: 1)
        let end = Date().addingTimeInterval(10)
        while gated.entered.load(ordering: .relaxed) == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gated.entered.load(ordering: .relaxed) > 0, "the plan did not start")
        rig.source.mustScan()
        let drops = Date().addingTimeInterval(5)
        while (rig.status?.drops ?? 0) == 0, Date() < drops { try await Task.sleep(for: .milliseconds(5)) }
        gated.release()
        _ = await rig.feeds.settle(timeout: 10)
        #expect(rig.status?.drops == 1)
        #expect(try rig.rows().keys.sorted() == ["r/P"], "a plan made before the drop was written")
    }

    /// M54 (B17 write: path not checked). A row early marking read at A, moved to B by a
    /// window before the write, is not given A's mark.
    @Test func earlyMarkLeavesARowMovedSinceThePlan() async throws {
        try scratch.makeFolder("r/A")
        try scratch.makeFolder("r/B")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        try rig.insert("r/A", textSize: 15, mark: nil, birth: nil)
        let a = try rig.listed("r/A")
        let mark = EarlyMark(id: try rowID(rig, at: "r/A"), path: try rig.key("r/A"), mark: Int64(a.inode), birth: 1, unmarked: true)
        try rig.sql("UPDATE folder_views SET path = '\(try rig.key("r/B"))' WHERE path = '\(try rig.key("r/A"))'")
        #expect(rig.store.applyEarlyMarks([mark]) == 0)
        #expect(try rig.rows()["r/B"]?.mark == nil, "the row now at B got A's mark")
    }

    /// M67 (B17: non-real inodes marked). A folder whose inode identifies nothing (above
    /// UInt32.max, or 0) gives no early mark.
    @Test func earlyMarkingSkipsAnInodeThatIdentifiesNothing() throws {
        let probe = FakeFeedProbe(["A": FeedStamp(inode: 5_000_000_000, birth: 1), "B": FeedStamp(inode: 7, birth: 2)])
        let marks = try FeedFollowing.earlyMarks(
            unmarked: [(id: 1, path: "A"), (id: 2, path: "B")], probe: probe, memo: ListingMemo(), recent: [], cancel: CancelFlag())
        #expect(marks.map(\.path) == ["B"])
    }

    /// M70 (events during a plan do not set again). A rename that arrives while a plan runs is
    /// planned after it.
    @Test func renameDuringAPlanIsPlannedAfterIt() async throws {
        try scratch.makeFolder("r/P")
        try scratch.makeFolder("r/R")
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let root = try scratch.identity("")
        let gated = GatedProbe(VolumeFeedProbe(mount: root.volumeRootPath, device: info.st_dev))
        let rig = try await FeedRig(scratch, probe: gated, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/R")) { $0.textSize = 14 }
        try rig.rename("r/P", "r/Q")
        (rig.clock as? FakeFeedClock)?.advance(by: 1)
        let end = Date().addingTimeInterval(10)
        while gated.entered.load(ordering: .relaxed) == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gated.entered.load(ordering: .relaxed) > 0, "the plan did not start")
        try rig.rename("r/R", "r/S")
        try await Task.sleep(for: .milliseconds(200))
        gated.release()
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/Q", "r/S"])
    }

    /// M75 (window move arms a timer during the replay). The replay is planned whole at
    /// HistoryDone: a window's move during it arms no timer.
    @Test func windowMoveDuringTheReplayArmsNoTimer() async throws {
        try scratch.makeFolder("r/P")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, start: false)
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        rig.feeds.start()
        try await rig.waitForStream()
        let p = try rig.listed("r/P")
        try rig.rename("r/P", "r/Q")
        rig.store.foldersMoved([(p, try rig.listed("r/Q"))])
        try await Task.sleep(for: .milliseconds(300))
        #expect(clock.armed == 0, "a timer was armed during the replay")
        rig.source.historyDone()
        _ = await rig.feeds.settle(timeout: 20)
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
    }
}
