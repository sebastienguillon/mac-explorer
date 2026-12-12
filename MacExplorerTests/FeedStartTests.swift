import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Follow round, sticks F2 to F5 and code F3: how a feed starts, and what it does around an eject.
/// - F2: a stream made before fseventsd has the device's history UUID can hear nothing for the
///   whole mount. A feed started without one asks again, and starts again from the mount's
///   history once it has one.
/// - F3: the looks at the volume and the calls to fseventsd of a start, and of the check after a
///   wake, run off the main thread.
/// - F4, F5: after an eject's approval no plan opens the volume for a hold longer than an
///   unmount attempt; if the volume is still mounted then, what was put off runs.
@Suite("How a feed starts, and holds during an eject")
@MainActor
struct FeedStartTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func eventually(within seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Sticks F2: the history comes at the third ask (the start's, then two polls).
    @Test func aFeedStartedBeforeItsHistoryStartsAgainFromItOnceItComes() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        rig.source.keepsNoHistory()
        rig.source.historyComesAt.withLock { $0 = 3 }
        rig.feeds.start()
        #expect(await eventually { rig.source.starts.count == 2 && rig.source.running.count == 1 })
        #expect(rig.source.starts.map(\.since) == [0, 0])
        #expect(rig.source.stops == 1)
        _ = await rig.feeds.settle(timeout: 5)
        #expect(rig.status?.history == true)
        #expect(rig.store.feedFollows(rig.volume))
    }

    /// Code re-check N1: the start again from the history keeps the rows windows' moves
    /// displaced meanwhile (rule W2). The new stream's replay holds the rename, and its plan
    /// writes the row at its folder's key.
    @Test func aStartAgainFromTheHistoryKeepsTheDisplacedRows() async throws {
        try scratch.makeFolder("r/Photos")
        try scratch.makeFolder("r/Archive")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        rig.source.keepsNoHistory()
        rig.feeds.start()
        #expect(await eventually { rig.source.running.count == 1 })
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Archive")) { $0.textSize = 14 }
        // A window saw Photos go to Archive's name, not Archive's own rename: Archive's row is displaced.
        let photos = try rig.listed("r/Photos")
        let archive = try rig.inode("r/Archive")
        let (from, to) = (try rig.key("r/Archive"), try rig.key("r/Elsewhere"))
        try rig.rename("r/Archive", "r/Elsewhere", told: false)
        try rig.rename("r/Photos", "r/Archive", told: false)
        rig.store.foldersMoved([(photos, try rig.listed("r/Archive"))])
        #expect(rig.store.displacedRows(on: rig.volume).count == 1)
        // The history comes: the feed starts again from it.
        rig.source.keepsHistory()
        #expect(await eventually { rig.source.starts.count == 2 && rig.source.running.count == 1 })
        #expect(rig.store.displacedRows(on: rig.volume).count == 1, "the start again dropped the displaced row")
        // Its replay: Archive's rename, then the end of the history.
        rig.source.rename(archive, from, to)
        rig.source.historyDone()
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/Elsewhere"]?.textSize == 14, "rows \(rows.mapValues { $0.textSize ?? 0 })")
        #expect(rows["r/Archive"]?.textSize == 15)
    }

    /// Follow re-check R3: at an eject's approval the stream stops (fseventsd serves it no more
    /// during the unmount). The volume still mounted when the hold ends, it starts again from
    /// its latest event, and what came meanwhile (its replay) is planned.
    @Test func anEjectsApprovalStopsTheStreamUntilTheHoldEnds() async throws {
        try scratch.makeFolder("r/P")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        #expect(await eventually { rig.source.running.isEmpty })
        let paused = rig.source.currentEventID()
        // Delivered to no stream: fseventsd's history keeps it.
        try rig.rename("r/P", "r/Q")
        clock.advance(by: 1)
        _ = await rig.feeds.settle(timeout: 5)
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        #expect(await eventually { rig.source.running.count == 1 })
        #expect(rig.source.starts.last?.since == paused)
        #expect(await eventually { (try? rig.rows().keys.sorted()) == ["r/Q"] })
        _ = await rig.feeds.settle(timeout: 5)
    }

    /// Follow re-check R5, with the stream stopped at the approval (R3): after a failed eject
    /// fseventsd replayed nothing of what came meanwhile (`mxspike-fix2-histgap.sh`). When the
    /// hold ends the feed looks: a folder renamed in its parent is followed, with the rows
    /// below it. One moved to another folder is not found, and its row stays.
    @Test func renamesMadeWhileTheStreamWasStoppedAreFoundWhenTheHoldEnds() async throws {
        for path in ["r/B", "r/B/sub", "r/C", "r/D", "r/X"] { try scratch.makeFolder(path) }
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, rooted: true)
        rig.source.replaysNothing()
        for (index, path) in ["r/B", "r/B/sub", "r/C", "r/D"].enumerated() {
            let s = try rig.stamp(path)
            try rig.insert(path, textSize: 14 + index, mark: Int64(s.inode), birth: s.birth)
        }
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        #expect(await eventually { rig.source.running.isEmpty })
        try rig.rename("r/B", "r/B2", told: false)
        try rig.rename("r/C", "r/C2", told: false)
        try rig.rename("r/D", "r/X/D", told: false)
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        #expect(await eventually { rig.source.running.count == 1 })
        #expect(await eventually { (try? rig.rows().keys.sorted()) == ["r/B2", "r/B2/sub", "r/C2", "r/D"] })
        _ = await rig.feeds.settle(timeout: 5)
        #expect(try rig.rows()["r/B2/sub"]?.textSize == 15)
    }

    /// Re-check 3, code F6 (mutation R43): a plan on its way to the main thread when an eject is
    /// approved waits for the hold's end, also once the registry's 5 s window, which stops the
    /// plan's looks, has passed (the main thread busy meanwhile). The approval's hold is queued
    /// first, then the plan of the replay's end.
    @Test func aPlanQueuedBeforeAnApprovalWaitsForTheHold() async throws {
        try scratch.makeFolder("r/P")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, start: false, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        rig.feeds.start()
        try await rig.waitForStream()
        try rig.rename("r/P", "r/Q")
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        rig.source.historyDone()
        // The main thread busy: neither has run yet.
        usleep(5_300_000)
        #expect(await eventually { rig.source.running.isEmpty })
        _ = await rig.feeds.settle(timeout: 5)
        #expect(try rig.rows().keys.sorted() == ["r/P"], "a plan ran during the hold")
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        #expect(await eventually { (try? rig.rows().keys.sorted()) == ["r/Q"] })
        _ = await rig.feeds.settle(timeout: 5)
    }

    /// The volume gone when the hold ends: the stream is not started again.
    @Test func anEjectedVolumesStreamIsNotStartedAgain() async throws {
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, rooted: true)
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        #expect(await eventually { rig.source.running.isEmpty })
        rig.mounts.setMounted(false)
        rig.mounts.set([])
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        #expect(await eventually { rig.feeds.statuses.isEmpty })
        #expect(rig.source.starts.count == 1)
    }

    /// Follow re-check R6: a quit waits for the feed to place the rows windows' moves displaced
    /// (kept in memory only): the burst that came late is planned at once.
    @Test func aQuitWaitsForTheDisplacedRowsToBePlaced() async throws {
        try scratch.makeFolder("r/Photos")
        try scratch.makeFolder("r/Archive")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Archive")) { $0.textSize = 14 }
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Archive", "r/Elsewhere")
        try rig.rename("r/Photos", "r/Archive", told: false)
        rig.store.foldersMoved([(photos, try rig.listed("r/Archive"))])
        #expect(rig.feeds.hasPendingWork)
        // The quiet timer is armed on a clock that does not move: only the quit plans it.
        await rig.feeds.finish(within: 3)
        #expect(!rig.feeds.hasPendingWork)
        #expect(try rig.rows()["r/Elsewhere"]?.textSize == 14)
        #expect(rig.store.displacedRows(on: rig.volume).isEmpty)
    }

    /// Re-check 3, code F8: B deleted, then A renamed B; the window on A moves its row, which
    /// displaces B's (rule W2). The feed heard B removed and not renamed since: no plan can place
    /// its row, and the quit does not wait for it (it waited its whole 4 s: 4.07 s).
    @Test func aQuitDoesNotWaitForARowWhoseFolderWasDeleted() async throws {
        try scratch.makeFolder("r/A")
        try scratch.makeFolder("r/B")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/A")) { $0.textSize = 11 }
        rig.store.update(try rig.listed("r/B")) { $0.textSize = 12 }
        let a = try rig.listed("r/A")
        let b = try rig.inode("r/B")
        try FileManager.default.removeItem(at: scratch.url("r/B"))
        rig.source.removed(b, try rig.key("r/B"))
        try rig.rename("r/A", "r/B")
        rig.store.foldersMoved([(a, try rig.listed("r/B"))])
        try #require(!rig.store.displacedRows(on: rig.volume).isEmpty)
        let start = ContinuousClock.now
        await rig.feeds.finish(within: 3)
        #expect(ContinuousClock.now - start < .seconds(1.5))
        #expect(!rig.feeds.hasPendingWork)
        #expect(try rig.rows()["r/B"]?.textSize == 11)
    }

    /// Follow re-check R6: at load 29 the feed heard nothing for 9 s, and the app quit with the
    /// swap's renames still in fseventsd. A quit first has each stream hand over what it holds
    /// back, then plans it before the app goes.
    @Test func aQuitFlushesTheStreamsBeforeItLooksForWork() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        let old = try rig.key("r/P")
        try rig.rename("r/P", "r/Q", told: false)
        rig.source.renameHeldBack(p.inode, old, try rig.key("r/Q"), later: 1)
        #expect(!rig.feeds.hasPendingWork)
        #expect(rig.feeds.flushForQuit())
        await rig.feeds.finish(within: 3)
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
    }

    /// Follow re-check R5 (`ejfail.sh`): a quit more than 10 s after an eject's approval, the
    /// volume still mounted (the eject failed), ends the hold: the stream starts again, and the
    /// moves made meanwhile are planned before the app quits.
    @Test func aQuitAfterAFailedEjectPlansWhatTheHoldPutOff() async throws {
        try scratch.makeFolder("r/P")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        #expect(await eventually { rig.source.running.isEmpty })
        try rig.rename("r/P", "r/Q")
        // 5 s after the approval: the attempt may still run; the quit leaves the volume alone.
        clock.advance(by: 5)
        #expect(!rig.feeds.hasPendingWork)
        // 11 s after it: over.
        clock.advance(by: 6)
        #expect(rig.feeds.hasPendingWork)
        await rig.feeds.finish(within: 3)
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
        #expect(rig.source.running.count == 1)
    }

    /// Code F3: the start's looks at the volume, its stream and its asks for the history, and
    /// the check after a wake, never run on the main thread.
    @Test func startAndWakeLookAtNoVolumeOnTheMainThread() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.feeds.woke()
        _ = await rig.feeds.settle(timeout: 5)
        #expect(rig.mounts.onMain.load(ordering: .relaxed) == 0)
        #expect(rig.source.onMain.load(ordering: .relaxed) == 0)
        #expect(rig.source.running.count == 1)
    }

    /// Sticks F4: a plan put off by an eject's approval runs once the hold is over and the
    /// volume is still mounted (the unmount failed).
    @Test func aPlanPutOffByAnEjectRunsWhenTheVolumeStays() async throws {
        try scratch.makeFolder("r/P")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(100))
        try rig.rename("r/P", "r/Q")
        clock.advance(by: 1)
        _ = await rig.feeds.settle(timeout: 5)
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        #expect(await eventually { (try? rig.rows().keys.sorted()) == ["r/Q"] })
        _ = await rig.feeds.settle(timeout: 5)
    }

    /// Sticks F5: once the registry's 5 s window has passed, a burst during the unmount attempt
    /// still opens nothing on the volume until the hold is over.
    @Test func noPlanLooksAtTheVolumeDuringTheEjectHold() async throws {
        try scratch.makeFolder("r/P")
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        let slow = SlowProbe(VolumeFeedProbe(mount: mount, device: info.st_dev), delay: 0)
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, probe: slow, clock: clock, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        // hdiutil tried for about 10 s on a busy stick: past the registry's window.
        try await Task.sleep(for: .seconds(5.3))
        let before = slow.looks.load(ordering: .relaxed)
        try rig.rename("r/P", "r/Q")
        clock.advance(by: 1)
        _ = await rig.feeds.settle(timeout: 5)
        #expect(slow.looks.load(ordering: .relaxed) == before, "a plan looked at the volume during the hold")
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        #expect(await eventually { (try? rig.rows().keys.sorted()) == ["r/Q"] })
        _ = await rig.feeds.settle(timeout: 5)
    }
}
