import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// The size service with a fake walker, a fake event feed, a manual clock and in-memory
/// caches: sharing, grace, recompute policy, event mapping, persistence rules.
@Suite("Size service")
@MainActor struct SizeServiceTests {
    // MARK: Sharing, grace, cancellation

    @Test func twoObserversShareOneWalk() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        let first = StateRecorder()
        let second = StateRecorder()
        let a = try h.observe("ctx/a", recorder: first)
        let b = try h.observe("ctx/a", priority: .nearby, recorder: second)
        #expect(await eventually { h.fake.jobs.count == 1 })
        #expect(a.state == .computing)
        h.fake.release()
        await h.settle()
        #expect(a.state == SizeHarness.ready(100))
        #expect(b.state == a.state)
        #expect(h.fake.jobs.count == 1)
        #expect(first.states.last == a.state)
        #expect(second.states.last == a.state)
    }

    @Test func reobserveWithinGraceReusesTheWalk() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        var first: SizeObservation? = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        first?.cancel()
        first = nil
        await h.advance(2)
        let again = try h.observe("ctx/a")
        // Past the first observer's grace period: the walk is the new observer's.
        await h.advance(10)
        #expect(h.fake.jobs[0].cancel.isSet == false)
        h.fake.release()
        await h.settle()
        #expect(again.state == SizeHarness.ready(100))
        #expect(h.fake.jobs.count == 1)
    }

    @Test func graceEndsTheWalkAfter10s() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        let observation = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        observation.cancel()
        h.clock.advance(.milliseconds(9900))
        h.service.tick()
        #expect(h.fake.jobs[0].cancel.isSet == false)
        await h.advance(0.1)
        #expect(h.fake.jobs[0].cancel.isSet)
        #expect(h.service.runningWalkCount == 0)
        #expect(h.service.state(of: h.path("ctx/a")) == .unknown)
    }

    @Test func graceJobIsPreemptedByVisibleWork() async throws {
        var limits = FolderSizeService.Limits()
        limits.bootWalks = 1
        let h = try SizeHarness(limits: limits)
        h.fake.hold(true)
        let a = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        a.cancel()
        let b = try h.observe("ctx/b")
        // The only slot was the grace walk's: it gives way at once.
        #expect(h.fake.jobs[0].cancel.isSet)
        #expect(await eventually { h.fake.jobs.count == 2 })
        #expect(h.fake.roots[1] == h.path("ctx/b"))
        h.fake.release()
        await h.settle()
        #expect(b.state == SizeHarness.ready(100))
    }

    @Test func cancelNowStopsAtOnce() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        let observation = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        observation.cancelNow()
        #expect(h.fake.jobs[0].cancel.isSet)
        await h.settle()
        #expect(h.service.runningWalkCount == 0)
    }

    // MARK: Recompute policy

    @Test func dirtyRowShowsStaleThenRecomputesAfterQuiet() async throws {
        let h = try SizeHarness()
        let a = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        #expect(a.state == SizeHarness.ready(100))

        // 2 s of quiet.
        h.fake.respond { _ in FakeWalker.completed(101, milliseconds: 1500) }
        h.feed.change(h.path("ctx/a"))
        #expect(a.state == SizeHarness.ready(100, stale: true))
        await h.advance(1.9)
        #expect(h.fake.jobs.count == 1)
        await h.advance(0.1)
        #expect(h.fake.jobs.count == 2)
        #expect(a.state == SizeHarness.ready(101))

        // 5 s after a walk of over a second.
        await h.advance(20)
        h.fake.respond { _ in FakeWalker.completed(102) }
        h.feed.change(h.path("ctx/a/sub"))
        await h.advance(4.9)
        #expect(h.fake.jobs.count == 2)
        await h.advance(0.1)
        #expect(h.fake.jobs.count == 3)
        #expect(a.state == SizeHarness.ready(102))

        // At most 30 s after the first change, however busy.
        await h.advance(20)
        h.feed.change(h.path("ctx/a"))
        for _ in 0..<29 {
            await h.advance(1)
            h.feed.change(h.path("ctx/a"))
        }
        #expect(h.fake.jobs.count == 3)
        await h.advance(1)
        #expect(h.fake.jobs.count == 4)
    }

    @Test func busyTreeBacksOff() async throws {
        let h = try SizeHarness()
        let a = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        // A change under the row every 3 s for 10 minutes.
        for second in 1...600 {
            await h.advance(1)
            if second % 3 == 0 { h.feed.change(h.path("ctx/a/build")) }
        }
        let busy = h.fake.jobs.count
        #expect(busy <= 8)
        #expect(busy >= 3)

        // The feed stops: one clean recompute (after the backoff), then calm.
        var waited = 0
        while h.fake.jobs.count == busy && waited < 700 {
            await h.advance(1)
            waited += 1
        }
        #expect(h.fake.jobs.count == busy + 1)
        #expect(a.state.isStale == false)
        await h.advance(10)
        h.feed.change(h.path("ctx/a/build"))
        await h.advance(1.9)
        #expect(h.fake.jobs.count == busy + 1)
        await h.advance(0.1)
        #expect(h.fake.jobs.count == busy + 2)
    }

    @Test func hiddenWindowDefersRecompute() async throws {
        let h = try SizeHarness()
        let a = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        a.isActive = false
        h.feed.change(h.path("ctx/a"))
        await h.advance(60)
        #expect(h.fake.jobs.count == 1)
        #expect(a.state.isStale)
        // Seen again: due already, it is computed now.
        a.isActive = true
        await h.settle()
        #expect(h.fake.jobs.count == 2)
        #expect(a.state.isStale == false)
    }

    @Test func coldWalkThrottle() async throws {
        let h = try SizeHarness()
        h.fake.respond { _ in FakeWalker.completed(100, milliseconds: 20_000) }
        let a = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        // Started at 0 s, 20 s long, nothing to compose from: not again before 60 s.
        h.feed.change(h.path("ctx/a"))
        await h.advance(57.9)
        #expect(h.fake.jobs.count == 1)
        await h.advance(1.1)
        #expect(h.fake.jobs.count == 2)

        // With a clean checkpoint below, a recompute is cheap: 5 s of quiet only.
        h.cache.save(
            volume: "boot",
            rows: [
                CachedSize(
                    path: h.path("ctx/a/big"), fileID: nil, size: FolderSize(logical: 5, files: 2000), eventID: 1,
                    role: .checkpoint)
            ])
        await h.advance(100)
        h.feed.change(h.path("ctx/a"))
        await h.advance(5)
        #expect(h.fake.jobs.count == 3)
        _ = a
    }

    @Test func hasPendingWorkCoversTheQuietPeriod() async throws {
        let h = try SizeHarness()
        let a = try h.observe("ctx/a")
        #expect(h.service.hasPendingWork)
        await h.settle()
        await h.startStream()
        #expect(h.service.hasPendingWork == false)
        h.feed.change(h.path("ctx/a"))
        #expect(h.service.hasPendingWork)
        await h.advance(1)
        #expect(h.service.hasPendingWork)
        await h.advance(1)
        #expect(h.service.hasPendingWork == false)
        #expect(a.state.isStale == false)
    }

    // MARK: What is watched, and replay

    @Test func coverIsObservedRowsOnly() async throws {
        let h = try SizeHarness { prepared in
            prepared.cache.save(
                volume: "boot",
                rows: ["ctx/b", "ctx/c"].map {
                    CachedSize(
                        path: prepared.root + "/" + $0, fileID: nil, size: FolderSize(logical: 1), eventID: 1,
                        walkMilliseconds: 500)
                })
        }
        let a = try h.observe("ctx/a")
        await h.settle()
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [h.path("ctx/a")])
        let d = try h.observe("ctx/d")
        await h.settle()
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [h.path("ctx/a"), h.path("ctx/d")])
        a.cancelNow()
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [h.path("ctx/d")])
        d.cancelNow()
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [])
    }

    @Test func returningRowReplaysFromItsCheckedID() async throws {
        let h = try SizeHarness()
        h.feed.currentEventID = 50
        var first: SizeObservation? = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        #expect(first?.state == SizeHarness.ready(100))
        // Events up to 100 are processed, then the row leaves the screen.
        h.feed.currentEventID = 99
        h.feed.change(h.path("elsewhere"))
        first?.cancel()
        first = nil
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [])
        #expect(h.cached("ctx/a")?.checkedID == 100)

        // Something changed under it meanwhile (150); it comes back at 200.
        h.feed.currentEventID = 200
        let again = try h.observe("ctx/a")
        #expect(again.state == SizeHarness.ready(100, stale: true))
        await h.advance(1)
        let stream = try #require(h.feed.watches.last)
        #expect(stream.paths == [h.path("ctx/a")])
        #expect(try #require(stream.since) <= 100)
        #expect(h.fake.jobs.count == 1)
        h.feed.send([ChangeEvent(path: h.path("ctx/a/x"), id: 150)])
        #expect(again.state.isStale)
        h.feed.historyDone()
        // The replay found a change: dirty, computed again once quiet.
        #expect(again.state == SizeHarness.ready(100, stale: true))
        await h.advance(2)
        #expect(h.fake.jobs.count == 2)
        #expect(again.state == SizeHarness.ready(100))
    }

    @Test func returningRowWithoutChangesIsTrustedAfterReplay() async throws {
        let h = try SizeHarness()
        var first: SizeObservation? = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        first?.cancel()
        first = nil
        await h.advance(1)
        let again = try h.observe("ctx/a")
        #expect(again.state.isStale)
        await h.startStream()
        #expect(again.state == SizeHarness.ready(100))
        await h.advance(30)
        #expect(h.fake.jobs.count == 1)
    }

    /// A replay cut short by a change of what is watched (the feed never delivers the rest of
    /// a replaced stream): the row replays again from its own checked ID and is not trusted
    /// before that second replay ends.
    @Test func replayCutShortByACoverChangeIsReplayedAgain() async throws {
        let h = try SizeHarness { prepared in
            // The folder was there when its total was computed.
            try prepared.scratch.makeFolder("ctx/a")
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/ctx/a", fileID: nil, size: FolderSize(logical: 7), eventID: 100,
                        walkMilliseconds: 500)
                ])
        }
        // Another row is watched; the stream has mapped events up to 1001.
        try h.observe("ctx/b")
        await h.settle()
        await h.startStream()
        h.feed.change(h.path("elsewhere"))
        let a = try h.observe("ctx/a")
        #expect(a.state.isStale)
        await h.advance(1)
        #expect(try #require(h.feed.watches.last?.since) <= 100)
        // The replay has reached 300 when what is watched changes.
        h.feed.send([
            ChangeEvent(path: h.path("elsewhere"), id: 200), ChangeEvent(path: h.path("elsewhere"), id: 300),
        ])
        try h.observe("ctx/c")
        await h.settle()
        await h.advance(1)
        let second = try #require(h.feed.watches.last)
        #expect(second.paths.contains(h.path("ctx/c")))
        #expect(try #require(second.since) <= 100)
        #expect(a.state.isStale)
        #expect(h.cached("ctx/a")?.checkedID == 100)
        // The second replay finds a change: dirty, then computed again.
        h.feed.send([ChangeEvent(path: h.path("ctx/a/x"), id: 500)])
        h.feed.historyDone()
        #expect(a.state.isStale)
        await h.advance(2)
        #expect(a.state == SizeHarness.ready(100))
    }

    /// How far a row was replayed is unknown until its replay ends: leaving the watched set
    /// mid-replay, or quitting, records nothing for it. A row watched all along is recorded.
    @Test func rowLeavingMidReplayKeepsItsCheckedID() async throws {
        let h = try SizeHarness { prepared in
            // The folders were there when their totals were computed.
            try prepared.scratch.makeFolder("ctx/a")
            try prepared.scratch.makeFolder("ctx/d")
            prepared.cache.save(
                volume: "boot",
                rows: ["ctx/a", "ctx/d"].map {
                    CachedSize(
                        path: prepared.root + "/" + $0, fileID: nil, size: FolderSize(logical: 7), eventID: 100,
                        walkMilliseconds: 500)
                })
        }
        try h.observe("ctx/b")
        await h.settle()
        await h.startStream()
        h.feed.change(h.path("elsewhere"))
        var a: SizeObservation? = try h.observe("ctx/a")
        let d = try h.observe("ctx/d")
        await h.advance(1)
        a?.cancelNow()
        a = nil
        await h.advance(1)
        #expect(h.cached("ctx/a")?.checkedID == 100)
        h.service.flush()
        #expect(h.cached("ctx/d")?.checkedID == 100)
        #expect(h.cached("ctx/b")?.checkedID == 1001)
        #expect(d.state.isStale)
    }

    // MARK: Composing from cached totals

    /// What the real walker does with matching file IDs: every cached total offered is used
    /// (the tests offer one, so nothing is counted twice), plus one byte of the folder's own.
    nonisolated private static func composing(_ job: WalkJob) -> WalkOutcome {
        var total = FolderSize(logical: 1, files: 1)
        for checkpoint in job.composable.values { total.add(checkpoint.size) }
        return .completed(total, checkpoints: [], negatives: [], composed: Array(job.composable.keys), milliseconds: 10)
    }

    /// A first walk that uses a child's cached total knows the subtree only as far as the
    /// child's history: a change in the child found later by the replay makes the parent dirty
    /// too (the verifier's case X/Y, R8).
    @Test func composedTotalIsDirtiedByChangesReplayedInWhatItUsed() async throws {
        let h = try SizeHarness { prepared in
            try prepared.scratch.makeFolder("ctx/p/child")
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/ctx/p/child", fileID: nil, size: FolderSize(logical: 5, files: 2000),
                        eventID: 100, walkMilliseconds: 500)
                ])
        }
        h.feed.currentEventID = 200
        h.fake.respond(Self.composing)
        let p = try h.observe("ctx/p", context: "ctx")
        await h.settle()
        let child = h.path("ctx/p/child")
        #expect(h.fake.jobs.first?.composable[child] != nil)
        #expect(p.state.size?.logical == 6)
        // Stale until the history since the child was checked has been replayed.
        #expect(p.state.isStale)
        #expect(h.cached("ctx/p")?.eventID == 100)
        await h.advance(1)
        #expect(try #require(h.feed.watches.last?.since) <= 100)
        // The replay finds a change made in the child while nobody watched it.
        h.feed.send([ChangeEvent(path: child + "/x", id: 150)])
        h.feed.historyDone()
        #expect(h.cached("ctx/p")?.dirty == true)
        #expect(p.state.isStale)
        await h.advance(2)
        #expect(h.fake.jobs.count == 2)
        #expect(h.fake.jobs.last?.composable[child] == nil)
        #expect(p.state == SizeHarness.ready(1))
    }

    /// The child is watched, but a change in it is still on its way (FSEvents' latency) when
    /// the parent's first walk starts: when it arrives, it dirties the parent too (case Z).
    @Test func composedTotalIsDirtiedByLateEventsOfAWatchedChild() async throws {
        let h = try SizeHarness()
        h.feed.currentEventID = 100
        h.fake.respond(Self.composing)
        let child = try h.observe("ctx/p/child")
        await h.settle()
        await h.startStream()
        h.feed.currentEventID = 120
        let p = try h.observe("ctx/p", context: "ctx")
        await h.settle()
        #expect(h.fake.jobs.last?.composable[child.path] != nil)
        h.feed.send([ChangeEvent(path: child.path + "/x", id: 110)])
        #expect(child.state.isStale)
        #expect(h.cached("ctx/p")?.dirty == true)
        #expect(p.state.isStale)
        await h.startStream()
        await h.advance(2)
        #expect(h.fake.jobs.count == 4)
        #expect(h.fake.jobs.last?.composable[child.path] == nil)
        #expect(p.state.isStale == false)
    }

    /// A watched child's total is known as far as the stream has mapped its changes, not only
    /// as far as its stored checked ID: the parent's own replay re-delivers changes its walk
    /// already counted, and they do not dirty it again.
    @Test func composedTotalKnowsWhatTheStreamHasMapped() async throws {
        let h = try SizeHarness()
        h.feed.currentEventID = 100
        h.fake.respond(Self.composing)
        let child = try h.observe("ctx/p/child")
        await h.settle()
        await h.startStream()
        // Mapped while the child was watched: a change beside it (nothing cached there yet).
        h.feed.change(h.path("ctx/p/other"))
        h.feed.currentEventID = 120
        let p = try h.observe("ctx/p", context: "ctx")
        await h.settle()
        #expect(h.cached("ctx/p")?.eventID == 101)
        await h.advance(1)
        h.feed.send([ChangeEvent(path: h.path("ctx/p/other"), id: 101)])
        h.feed.historyDone()
        #expect(p.state.isStale == false)
        await h.advance(30)
        #expect(h.fake.jobs.count == 2)
        _ = child
    }

    /// `ctx` is observed and watched; its walk found the checkpoint `c` (`ctx/a/c` by default;
    /// 5 bytes, 2,000 files, checked through 1000). The tests below then size `ctx/a`, whose
    /// walk uses it (`answer`).
    private func watchedParentWithACheckpoint(
        at relative: String = "ctx/a/c",
        _ answer: @escaping @Sendable (WalkJob) -> WalkOutcome = { SizeServiceTests.composing($0) }
    ) async throws -> (h: SizeHarness, parent: SizeObservation, c: String) {
        let h = try SizeHarness()
        let ctx = h.path("ctx")
        let c = h.path(relative)
        try h.scratch.makeFolder(relative)
        h.fake.respond { job in
            job.root == ctx
                ? FakeWalker.completed(
                    100, files: 2001,
                    checkpoints: [CheckpointRow(path: c, fileID: nil, size: FolderSize(logical: 5, files: 2000))])
                : answer(job)
        }
        let parent = try h.observe("ctx")
        await h.settle()
        await h.startStream()
        #expect(h.cached(relative)?.dirty == false)
        #expect(h.cached(relative)?.checkedID == 1000)
        return (h, parent, c)
    }

    /// A change made just before a walk started (its ID is at most the walk's start ID) inside
    /// a cached total the walk uses arrives while the walk runs (FSEvents' latency). The walk
    /// took the total's old value, and the parent's watch makes its history known, so no
    /// replay would correct it: the result is saved dirty, shown stale and computed again
    /// without that total (the third verifier's REPRO1, R8).
    @Test func changeMadeBeforeAWalkInATotalItUsesTaintsIt() async throws {
        let (h, parent, c) = try await watchedParentWithACheckpoint()
        h.feed.currentEventID = 1010
        h.fake.hold(true)
        let a = try h.observe("ctx/a", context: "ctx")
        #expect(await eventually { h.fake.jobs.count == 2 })
        #expect(h.fake.jobs[1].composable[c]?.checkedThrough == 1000)
        // Made before the walk started (1005 <= 1010), delivered during it.
        h.feed.send([ChangeEvent(path: c + "/x", id: 1005)])
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        #expect(a.state == SizeHarness.ready(6, files: 2001, stale: true))
        #expect(h.cached("ctx/a")?.dirty == true)
        await h.advance(2)
        let walksOfA = h.fake.jobs.filter { $0.root == a.path }
        #expect(walksOfA.count == 2)
        #expect(walksOfA.last?.composable[c] == nil)
        #expect(a.state == SizeHarness.ready(1))
        _ = parent
    }

    /// The same during a recompute, and the user leaves before the next one: the cached row
    /// stays dirty, so the next observation shows it stale and computes it again, instead of
    /// trusting it once its replay ends (the third verifier's REPRO2).
    @Test func changeMadeBeforeARecomputeInATotalItUsesKeepsTheRowDirty() async throws {
        let h = try SizeHarness()
        let c = h.path("ctx/a/c")
        try h.scratch.makeFolder("ctx/a/c")
        h.fake.respond { job in
            job.composable[c] != nil
                ? Self.composing(job)
                : FakeWalker.completed(
                    6, files: 2001,
                    checkpoints: [CheckpointRow(path: c, fileID: nil, size: FolderSize(logical: 5, files: 2000))])
        }
        var a: SizeObservation? = try h.observe("ctx/a", context: "ctx")
        await h.settle()
        await h.startStream()
        #expect(a?.state == SizeHarness.ready(6, files: 2001))
        // A change in `a` itself (not in c): recomputed after 2 s of quiet.
        h.feed.change(h.path("ctx/a"))
        h.feed.currentEventID = 1010
        h.fake.hold(true)
        h.clock.advance(.seconds(2))
        h.service.tick()
        #expect(await eventually { h.fake.jobs.count == 2 })
        // c is known through the last mapped event (1001), the walk starts at 1010.
        #expect(h.fake.jobs[1].composable[c]?.checkedThrough == 1001)
        h.feed.send([ChangeEvent(path: c + "/x", id: 1005)])
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        #expect(a?.state.isStale == true)
        // The user leaves before the next recompute, then quits.
        a?.cancelNow()
        a = nil
        await h.advance(1)
        h.service.flush()
        #expect(h.cached("ctx/a")?.dirty == true)
        let again = try h.observe("ctx/a", context: "ctx")
        await h.startStream()
        #expect(again.state.isStale)
        await h.advance(0)
        // c is read again (dirty, so not offered).
        #expect(h.fake.jobs.last?.composable[c] == nil)
        #expect(again.state == SizeHarness.ready(6, files: 2001))
    }

    /// The checkpoints a walk saves follow the same rule: one holding the cached total that
    /// missed the change is saved dirty, one beside it is clean.
    @Test func changeMadeBeforeAWalkInATotalItUsesTaintsTheCheckpointsHoldingIt() async throws {
        let (h, parent, c) = try await watchedParentWithACheckpoint(at: "ctx/a/b/c") { job in
            let b = job.root + "/b"
            return .completed(
                FolderSize(logical: 16, files: 3002),
                checkpoints: [
                    CheckpointRow(
                        path: b, fileID: nil, size: FolderSize(logical: 10, files: 2001),
                        composedThrough: job.composable[b + "/c"]?.checkedThrough),
                    CheckpointRow(path: job.root + "/z", fileID: nil, size: FolderSize(logical: 5, files: 1000)),
                ], negatives: [], composed: Array(job.composable.keys), milliseconds: 10)
        }
        h.feed.currentEventID = 1010
        h.fake.hold(true)
        let a = try h.observe("ctx/a", context: "ctx")
        #expect(await eventually { h.fake.jobs.count == 2 })
        #expect(h.fake.jobs[1].composable[c]?.checkedThrough == 1000)
        h.feed.send([ChangeEvent(path: c + "/x", id: 1005)])
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        #expect(h.cached("ctx/a")?.dirty == true)
        #expect(h.cached("ctx/a/b")?.dirty == true)
        #expect(h.cached("ctx/a/z")?.dirty == false)
        #expect(a.state.isStale)
        _ = parent
    }

    /// A must-scan event at or above the walk's root, made before the walk started, means
    /// anything in the cached totals it used may have changed unseen: the result is saved
    /// dirty (the memory row alone was before, so leaving trusted the cached one).
    @Test func mustScanBeforeAWalkAboveATotalItUsesTaintsIt() async throws {
        let (h, parent, c) = try await watchedParentWithACheckpoint()
        h.feed.currentEventID = 1010
        h.fake.hold(true)
        let a = try h.observe("ctx/a", context: "ctx")
        #expect(await eventually { h.fake.jobs.count == 2 })
        #expect(h.fake.jobs[1].composable[c] != nil)
        h.feed.send([ChangeEvent(path: h.path("ctx"), flags: .mustScanSubDirs, id: 1005)])
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        #expect(h.cached("ctx/a")?.dirty == true)
        #expect(a.state.isStale)
        _ = parent
    }

    /// What does not taint a walk: a change made before it started in a part it reads itself
    /// (the replay of a stream made at its start re-delivers those), or inside a cached total
    /// that was known past it.
    @Test func changeMadeBeforeAWalkThatItCountsDoesNotTaintIt() async throws {
        let (h, parent, c) = try await watchedParentWithACheckpoint()
        h.feed.currentEventID = 1010
        h.fake.hold(true)
        let a = try h.observe("ctx/a", context: "ctx")
        #expect(await eventually { h.fake.jobs.count == 2 })
        h.feed.send([
            ChangeEvent(path: h.path("ctx/a/read"), id: 1005),
            ChangeEvent(path: c + "/known", id: 999),
            ChangeEvent(path: h.path("ctx"), id: 1006),
        ])
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        #expect(a.state == SizeHarness.ready(6, files: 2001))
        #expect(h.cached("ctx/a")?.dirty == false)
        _ = parent
    }

    /// On a volume without event history, a cached total not watched since it was computed can
    /// never be brought up to date: a walk of its parent goes in instead of using it.
    @Test func totalUnwatchedOnAVolumeWithoutHistoryIsNotComposed() async throws {
        let h = try SizeHarness(uuid: nil)
        h.fake.respond(Self.composing)
        var child: SizeObservation? = try h.observe("ctx/p/child")
        await h.settle()
        // Watched: the parent's first walk uses it.
        var p: SizeObservation? = try h.observe("ctx/p", context: "ctx")
        await h.settle()
        #expect(h.fake.jobs.last?.composable[h.path("ctx/p/child")] != nil)
        p?.cancelNow()
        child?.cancelNow()
        p = nil
        child = nil
        await h.advance(1)
        #expect(h.feed.watches.last?.paths == [])
        // Unwatched while things happened.
        h.feed.currentEventID += 50
        let again = try h.observe("ctx/p", context: "ctx")
        await h.advance(0.1)
        #expect(h.fake.jobs.count == 3)
        #expect(h.fake.jobs.last?.composable.isEmpty == true)
        #expect(again.state == SizeHarness.ready(1))
    }

    // MARK: Event mapping

    @Test func mustScanSubDirsDropsCheckpoints() async throws {
        let h = try SizeHarness { prepared in
            // The folder was there when its total was computed.
            try prepared.scratch.makeFolder("ctx/a/big")
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/ctx/a/big", fileID: nil, size: FolderSize(logical: 5, files: 2000),
                        eventID: 1, role: .checkpoint)
                ])
        }
        let a = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        #expect(h.cached("ctx/a/big") != nil)
        h.feed.change(h.path("ctx/a"), flags: .mustScanSubDirs)
        #expect(h.cached("ctx/a/big") == nil)
        #expect(h.cached("ctx/a")?.dirty == true)
        #expect(a.state.isStale)
    }

    @Test func renamedChildSubtreeIsDropped() async throws {
        let checks = Locked<[(path: String, onMain: Bool)]>([])
        let queue = RowCheckQueue(willCheck: { path in checks.withLock { $0.append((path, Thread.isMainThread)) } })
        let h = try SizeHarness(rowChecks: queue) { prepared in
            try prepared.scratch.makeFolder("ctx/a/child/sub")
            try prepared.scratch.makeFolder("ctx/a/kept")
            let child = prepared.root + "/ctx/a/child"
            let kept = prepared.root + "/ctx/a/kept"
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: child, fileID: SizeHarness.inode(child), size: FolderSize(logical: 5, files: 2000),
                        eventID: 1, role: .checkpoint),
                    CachedSize(
                        path: child + "/sub", fileID: nil, size: FolderSize(logical: 5, files: 1500), eventID: 1,
                        role: .checkpoint),
                    CachedSize(
                        path: kept, fileID: SizeHarness.inode(kept), size: FolderSize(logical: 1, files: 1000), eventID: 1,
                        role: .checkpoint),
                ])
        }
        try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        try h.scratch.move("ctx/a/child", to: "ctx/a/moved")
        h.feed.change(h.path("ctx/a"))
        #expect(await eventually { h.cached("ctx/a/child") == nil })
        #expect(h.cached("ctx/a/child/sub") == nil)
        #expect(h.cached("ctx/a/kept") != nil)
        let done = checks.value
        #expect(Set(done.map(\.path)) == [h.path("ctx/a/child"), h.path("ctx/a/kept")])
        #expect(done.allSatisfy { !$0.onMain })
    }

    @Test func childCheckSkippedInsideUngrantedRootsAndVolatileVolumes() async throws {
        let checks = Locked<[String]>([])
        let queue = RowCheckQueue(willCheck: { path in checks.withLock { $0.append(path) } })
        let h = try SizeHarness(rowChecks: queue) { prepared in
            try prepared.scratch.makeFolder("home/Documents/x")
            let x = prepared.root + "/home/Documents/x"
            // Rows inside a protected place live in the session's memory (§4.5 rule 2).
            prepared.volatile.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: x, fileID: SizeHarness.inode(x), size: FolderSize(logical: 5, files: 2000), eventID: 1,
                        role: .checkpoint)
                ])
        }
        try h.observe("home")
        await h.settle()
        await h.startStream()
        h.feed.change(h.home + "/Documents")
        try await Task.sleep(for: .milliseconds(200))
        #expect(checks.value.isEmpty)
        // Once the user opened Documents, its children are checked.
        h.grants.recordListing(of: h.home + "/Documents", error: nil)
        h.feed.change(h.home + "/Documents")
        #expect(await eventually { checks.value == [h.home + "/Documents/x"] })
        #expect(h.volatile.row(volume: "boot", path: h.home + "/Documents/x") != nil)

        // A volume without event history: no checks at all.
        let volatileChecks = Locked<[String]>([])
        let volatileQueue = RowCheckQueue(willCheck: { path in volatileChecks.withLock { $0.append(path) } })
        let v = try SizeHarness(uuid: nil, rowChecks: volatileQueue) { prepared in
            try prepared.scratch.makeFolder("ctx/a/child")
            prepared.volatile.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/ctx/a/child", fileID: 1, size: FolderSize(logical: 5, files: 2000),
                        eventID: 1, role: .checkpoint)
                ])
        }
        try v.observe("ctx/a")
        await v.settle()
        await v.advance(1)
        v.feed.change(v.path("ctx/a"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(volatileChecks.value.isEmpty)
    }

    @Test func eventDuringWalkTaintsResult() async throws {
        let h = try SizeHarness()
        h.fake.hold(true)
        let a = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        h.feed.change(h.path("ctx/a/x"))
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        // The change may or may not be counted: saved dirty, shown stale, computed again.
        #expect(a.state == SizeHarness.ready(100, stale: true))
        #expect(h.cached("ctx/a")?.dirty == true)
        await h.startStream()
        #expect(a.state.isStale)
        await h.advance(1)
        #expect(h.fake.jobs.count == 2)
        #expect(a.state == SizeHarness.ready(100))
    }

    @Test func uuidChangeDropsVolume() async throws {
        func prepare(_ prepared: SizeHarness.Preparation) {
            prepared.cache.save(
                volume: "boot",
                rows: ["ctx/a", "ctx/b"].map {
                    CachedSize(
                        path: prepared.root + "/" + $0, fileID: nil, size: FolderSize(logical: 7), eventID: 1,
                        walkMilliseconds: 500)
                })
            prepared.cache.setVolumeUUID("boot", "OLD-HISTORY")
        }
        // Another event database: nothing cached on the volume can be trusted.
        let changed = try SizeHarness(uuid: "NEW-HISTORY", prepare: prepare)
        let a = try changed.observe("ctx/a")
        #expect(a.state == .computing)
        #expect(changed.cache.row(volume: "boot", path: changed.path("ctx/b")) == nil)
        #expect(changed.cache.volumeUUID("boot") == "NEW-HISTORY")
        await changed.settle()
        #expect(changed.fake.jobs.count == 1)

        // The same one: the cached value is shown (stale until replayed), no walk.
        let same = try SizeHarness(uuid: "OLD-HISTORY", prepare: prepare)
        let b = try same.observe("ctx/a")
        #expect(b.state == .ready(FolderSize(logical: 7), stale: true))
        await same.settle()
        #expect(same.fake.jobs.isEmpty)
    }

    @Test func eventIdsWrappedDropsVolume() async throws {
        let h = try SizeHarness()
        let a = try h.observe("ctx/a")
        let b = try h.observe("ctx/b")
        await h.settle()
        await h.startStream()
        h.feed.change("/", flags: .eventIdsWrapped)
        #expect(h.cached("ctx/a") == nil)
        #expect(h.cached("ctx/b") == nil)
        #expect(a.state.isStale)
        #expect(b.state.isStale)
        await h.advance(2)
        #expect(h.fake.jobs.count == 4)
    }

    // MARK: Walks that outlive their volume's rows

    /// A forced unplug: one walk finds the volume gone, and the walks still running on it stop
    /// (one with a finished child) or finish just then. Nothing they found is saved: the file's
    /// rows stay as they were (still right if the volume comes back with the same event
    /// database), nothing goes to memory, and when the volume comes back with another database
    /// none of it is used (§4.6 Activation, §4.7). The fourth verifier's probe.
    @Test func walksOnAVolumeThatWentAwaySaveNothing() async throws {
        let h = try SizeHarness { prepared in
            try prepared.scratch.makeFolder("ctx/b/x")
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/ctx/b/x", fileID: nil, size: FolderSize(logical: 7, files: 2000),
                        eventID: 900, role: .checkpoint)
                ])
        }
        let a = h.path("ctx/a")
        let b = h.path("ctx/b")
        let x = h.path("ctx/b/x")
        h.fake.respond { job in
            switch job.root {
            case a:
                return .volumeGone
            case b:
                while !job.cancel.isSet { usleep(1000) }
                return .cancelled(
                    checkpoints: [],
                    rootChildren: [CheckpointRow(path: x, fileID: nil, size: FolderSize(logical: 8, files: 2000))])
            default:
                // Done just as it was stopped.
                while !job.cancel.isSet { usleep(1000) }
                return FakeWalker.completed(9, files: 1500, milliseconds: 500)
            }
        }
        let ob = try h.observe("ctx/b")
        let od = try h.observe("ctx/d")
        #expect(await eventually { h.fake.jobs.count == 2 })
        let oa = try h.observe("ctx/a")
        await h.settle()
        #expect(h.fake.jobs.count == 3)
        let kept = try #require(h.cache.row(volume: "boot", path: x))
        #expect(kept.size == FolderSize(logical: 7, files: 2000))
        #expect(kept.eventID == 900)
        #expect(h.volatile.row(volume: "boot", path: x) == nil)
        #expect(h.cached("ctx/d") == nil)
        #expect(ob.state == .unknown)
        #expect(od.state == .unknown)

        // Back in the same session with another event database: nothing of it is offered.
        for observation in [oa, ob, od] { observation.cancelNow() }
        h.feed.uuid = "FAKE-HISTORY-2"
        h.fake.respond { job in
            var total = FolderSize(logical: 1, files: 1)
            for checkpoint in job.composable.values { total.add(checkpoint.size) }
            return .completed(
                total, checkpoints: [], negatives: [], composed: Array(job.composable.keys), milliseconds: 10)
        }
        let again = try h.observe("ctx/b")
        await h.settle()
        #expect(h.fake.jobs.last?.root == b)
        #expect(h.fake.jobs.last?.composable.isEmpty == true)
        #expect(again.state == SizeHarness.ready(1))
    }

    /// A walk waiting for a slot when its volume goes away never starts: it would walk a volume
    /// that is gone (or another one mounted in its place) for a row whose state was dropped.
    @Test func walkWaitingWhenItsVolumeGoesAwayNeverStarts() async throws {
        var limits = FolderSizeService.Limits()
        limits.bootWalks = 1
        let h = try SizeHarness(limits: limits)
        let a = h.path("ctx/a")
        h.fake.respond { job in job.root == a ? .volumeGone : FakeWalker.completed(100) }
        h.fake.hold(true)
        try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        h.fake.hold(false)
        let b = try h.observe("ctx/b")
        h.fake.release()
        await h.settle()
        #expect(h.fake.roots == [a])
        #expect(b.state == .unknown)
        #expect(h.cached("ctx/b") == nil)
    }

    /// A walk of the volume's earlier mount that reports it gone after the volume came back
    /// leaves the new mount's state alone.
    @Test func walkOfAnEarlierMountLeavesTheNewMountAlone() async throws {
        let h = try SizeHarness()
        let a = h.path("ctx/a")
        let b = h.path("ctx/b")
        let late = Locked(false)
        h.fake.respond { job in
            switch job.root {
            case a:
                return .volumeGone
            case b:
                // Reports the volume gone only once the test lets it, stopped or not.
                while !late.value { usleep(1000) }
                return .volumeGone
            default:
                return FakeWalker.completed(100)
            }
        }
        let ob = try h.observe("ctx/b")
        #expect(await eventually { h.fake.jobs.count == 1 })
        let oa = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 2 && h.service.runningWalkCount == 1 })
        oa.cancelNow()
        ob.cancelNow()
        // Back again: a new state for the volume.
        let c = try h.observe("ctx/c")
        #expect(await eventually { c.state == SizeHarness.ready(100) })
        late.withLock { $0 = true }
        await h.settle()
        #expect(c.state == SizeHarness.ready(100))
        #expect(h.cached("ctx/c") != nil)
    }

    /// No row in memory outlives its volume's state (`dropStates` drops them), but if one did,
    /// a volume coming back with another event database, or none, would not use it: the memory
    /// cache records the database its rows were computed under, as the file does (§4.6
    /// Activation).
    @Test func sessionRowsOfAnEarlierMountNeedTheSameHistory() async throws {
        let h = try SizeHarness()
        let a = h.path("ctx/a")
        let gone = h.path("ctx/gone")
        h.fake.respond { job in job.root == gone ? .volumeGone : FakeWalker.completed(5) }
        // Mounted, sized, gone, and a row of that mount left in memory.
        func mountGoesAway() async throws {
            let observation = try h.observe("ctx/gone")
            await h.settle()
            h.volatile.save(
                volume: "boot", rows: [CachedSize(path: a, fileID: nil, size: FolderSize(logical: 7), eventID: 900)])
            observation.cancelNow()
        }
        try await mountGoesAway()
        h.feed.uuid = "FAKE-HISTORY-2"
        let first = try h.observe("ctx/a")
        #expect(first.state == .computing)
        #expect(h.volatile.row(volume: "boot", path: a) == nil)
        await h.settle()
        #expect(first.state == SizeHarness.ready(5))
        first.cancelNow()

        // Without event history.
        try await mountGoesAway()
        h.feed.uuid = nil
        let second = try h.observe("ctx/a")
        #expect(second.state == .computing)
        await h.settle()
        #expect(second.state == SizeHarness.ready(5))
    }

    /// The event IDs wrap while a walk runs: it is stopped and started again, and what it had
    /// found is not saved under its start ID from before the wrap, which no later event could
    /// exceed (rules 2–3 would never dirty it). The fourth verifier's probe.
    @Test func walkStoppedByWrappedEventIDsSavesNothing() async throws {
        let h = try SizeHarness()
        let a = h.path("ctx/a")
        let x = h.path("ctx/a/x")
        let first = Locked(true)
        h.fake.respond { job in
            if first.withLock({ was in
                defer { was = false }
                return was
            }) {
                while !job.cancel.isSet { usleep(1000) }
                return .cancelled(
                    checkpoints: [],
                    rootChildren: [CheckpointRow(path: x, fileID: nil, size: FolderSize(logical: 7, files: 2000))])
            }
            var total = FolderSize(logical: 1, files: 1)
            for checkpoint in job.composable.values { total.add(checkpoint.size) }
            return .completed(
                total, checkpoints: [], negatives: [], composed: Array(job.composable.keys), milliseconds: 10)
        }
        h.feed.currentEventID = 5000
        let observation = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        h.feed.currentEventID = 3
        h.feed.send([ChangeEvent(path: "/", flags: .eventIdsWrapped, id: 3)])
        await h.settle()
        #expect(h.cached("ctx/a/x") == nil)
        // Started again at once, with nothing from before the wrap to compose from.
        #expect(h.fake.roots == [a, a])
        #expect(h.fake.jobs.last?.composable.isEmpty == true)
        #expect(h.cached("ctx/a")?.eventID == 3)
        #expect(observation.state.size == FolderSize(logical: 1, files: 1))
    }

    /// The same when the walk is done just as it is stopped: its total, counted under a start ID
    /// from before the wrap, is neither saved nor shown, and the folder is walked again.
    @Test func walkEndingAfterTheEventIDsWrappedSavesNothing() async throws {
        let h = try SizeHarness()
        let a = h.path("ctx/a")
        let x = h.path("ctx/a/x")
        let first = Locked(true)
        h.fake.respond { job in
            if first.withLock({ was in
                defer { was = false }
                return was
            }) {
                while !job.cancel.isSet { usleep(1000) }
                return FakeWalker.completed(
                    9, files: 2001,
                    checkpoints: [CheckpointRow(path: x, fileID: nil, size: FolderSize(logical: 8, files: 2000))])
            }
            return FakeWalker.completed(1)
        }
        h.feed.currentEventID = 5000
        let observation = try h.observe("ctx/a")
        #expect(await eventually { h.fake.jobs.count == 1 })
        h.feed.currentEventID = 3
        h.feed.send([ChangeEvent(path: "/", flags: .eventIdsWrapped, id: 3)])
        await h.settle()
        #expect(h.cached("ctx/a/x") == nil)
        #expect(h.fake.roots == [a, a])
        #expect(h.cached("ctx/a")?.eventID == 3)
        #expect(observation.state.size == FolderSize(logical: 1, files: 1))
        // A change after the wrap reaches it.
        h.feed.change(x + "/new")
        #expect(h.cached("ctx/a")?.dirty == true)
    }

    /// After a wrap, how far the stream has delivered is counted again in the new IDs: a row
    /// computed after the wrap, left, and replayed when it is observed again, is recorded as
    /// checked through a new ID, not through the last one before the wrap, which would hide
    /// every later change from it.
    @Test func changesAfterTheEventIDsWrapStillDirtyRows() async throws {
        let h = try SizeHarness()
        h.feed.currentEventID = 5000
        let first = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        h.feed.currentEventID = 3
        h.feed.send([ChangeEvent(path: "/", flags: .eventIdsWrapped, id: 3)])
        await h.advance(2)
        #expect(h.fake.jobs.count == 2)
        #expect(h.cached("ctx/a")?.eventID == 3)
        first.cancel()
        await h.advance(1)
        let again = try h.observe("ctx/a")
        #expect(again.state.isStale)
        await h.startStream()
        #expect(again.state == SizeHarness.ready(100))
        #expect((h.cached("ctx/a")?.checkedID ?? .max) <= 3)
        h.feed.change(h.path("ctx/a/new"))
        #expect(again.state.isStale)
        #expect(h.cached("ctx/a")?.dirty == true)
    }

    @Test func protectedRootEventsDoNotDirtyAncestorsThatExcludeIt() async throws {
        let h = try SizeHarness { prepared in
            var exclusions = Exclusions()
            exclusions.addSkippedRoot(prepared.root + "/home/Documents")
            exclusions.addSkippedRoot(prepared.root + "/home/Library")
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/home", fileID: nil,
                        size: FolderSize(logical: 10, files: 1, exclusions: exclusions), eventID: 10, walkMilliseconds: 500)
                ])
        }
        let home = try h.observe("home")
        #expect(home.state.isStale)
        await h.startStream()
        #expect(h.feed.watches.last?.since == 10)
        #expect(home.state.isStale == false)
        // Not in its total: changes there cannot change it.
        h.feed.change(h.home + "/Documents/b")
        h.feed.change(h.home + "/Library/Caches/k")
        h.feed.change(h.home + "/Library")
        h.feed.change(h.home + "/Library/Containers/c")
        #expect(home.state.isStale == false)
        h.feed.change(h.home + "/dev")
        #expect(home.state.isStale)
    }

    /// The stream leaves out at most 8 places the cached totals skipped: the busiest kinds
    /// first (app data and Full Disk Access places, never walked and so never sized, before
    /// the user's own folders), then the places that delivered the most events so far.
    @Test func streamExclusionsPreferTheBusiestPlaces() async throws {
        let skipped = [
            "Desktop", "Documents", "Downloads", "Library/Application Support/AddressBook",
            "Library/Application Support/CallHistoryDB", "Library/Application Support/FileProvider",
            "Library/Application Support/Knowledge", "Library/Biome", "Library/Calendars", "Library/Containers",
            "Library/Group Containers", "Library/Mail", "Library/Metadata/CoreSpotlight",
        ]
        let h = try SizeHarness { prepared in
            var exclusions = Exclusions()
            for relative in skipped { exclusions.addSkippedRoot(prepared.root + "/home/" + relative) }
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/home", fileID: nil,
                        size: FolderSize(logical: 10, files: 1, exclusions: exclusions), eventID: 10, walkMilliseconds: 500)
                ])
        }
        try h.observe("home")
        await h.advance(1)
        let first = try #require(h.feed.watches.last?.exclusions)
        #expect(first.count == 8)
        #expect(first.contains(h.home + "/Library/Containers"))
        #expect(first.contains(h.home + "/Library/Group Containers"))
        #expect(!first.contains(h.home + "/Desktop"))
        #expect(!first.contains(h.home + "/Documents"))
        // Mail and Spotlight's index turn out to be busy.
        for _ in 0..<3 {
            h.feed.change(h.home + "/Library/Mail/V10/x")
            h.feed.change(h.home + "/Library/Metadata/CoreSpotlight/index")
        }
        try h.observe("ctx/z")
        await h.settle()
        await h.advance(1)
        let second = try #require(h.feed.watches.last?.exclusions)
        #expect(second.count == 8)
        #expect(second.contains(h.home + "/Library/Mail"))
        #expect(second.contains(h.home + "/Library/Metadata/CoreSpotlight"))
        #expect(second.contains(h.home + "/Library/Containers"))
    }

    /// The stream leaves out only places that hold nothing cached (R8). Here `~/Library` holds
    /// a cached total (`Caches/k`, from a session where Library was opened) while home's total
    /// leaves Library out. Were Library left out, k's changes would never arrive, while the
    /// replay's HistoryDone, leaving and quitting recorded home's subtree as checked: k would
    /// be trusted, stale, even in later sessions. Library stays watched, so the replay brings
    /// k's change; the busy places inside Library, which hold nothing, are still left out.
    @Test func placesHoldingCachedRowsAreNotLeftOut() async throws {
        let h = try SizeHarness { prepared in
            try prepared.scratch.makeFolder("home/Library/Caches/k")
            var exclusions = Exclusions()
            exclusions.addSkippedRoot(prepared.root + "/home/Library")
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/home", fileID: nil,
                        size: FolderSize(logical: 10, files: 1, exclusions: exclusions), eventID: 200,
                        walkMilliseconds: 500),
                    CachedSize(
                        path: prepared.root + "/home/Library/Caches/k", fileID: nil,
                        size: FolderSize(logical: 5, files: 2000), eventID: 100, walkMilliseconds: 500),
                ])
        }
        h.feed.currentEventID = 300
        var home: SizeObservation? = try h.observe("home")
        await h.advance(1)
        let stream = try #require(h.feed.watches.last)
        #expect(stream.paths == [h.home])
        #expect(!stream.exclusions.contains(h.home + "/Library"))
        #expect(stream.exclusions.contains(h.home + "/Library/Containers"))
        #expect(stream.exclusions.contains(h.home + "/Library/Group Containers"))
        #expect(try #require(stream.since) <= 100)
        // The replay brings a change made in k while the app was not running.
        h.feed.send([ChangeEvent(path: h.home + "/Library/Caches/k", id: 150)])
        h.feed.historyDone()
        #expect(home?.state.isStale == false)
        #expect(h.cached("home/Library/Caches/k")?.dirty == true)
        // Leaving and quitting record home as checked: k stays dirty.
        home?.cancelNow()
        home = nil
        await h.advance(1)
        h.service.flush()
        #expect(h.cached("home/Library/Caches/k")?.dirty == true)
        // Library opened: k shows stale and is computed again.
        h.grants.recordListing(of: h.home + "/Library", error: nil)
        let k = try h.observe("home/Library/Caches/k", context: "home/Library/Caches")
        #expect(k.state == SizeHarness.ready(5, files: 2000, stale: true))
        await h.startStream()
        await h.advance(0)
        #expect(h.fake.roots == [h.home + "/Library/Caches/k"])
        #expect(k.state == SizeHarness.ready(100))
    }

    /// A walk that needs a place the stream leaves out has the stream made again first, before
    /// its start ID is taken: its changes there taint it and dirty what it saves. Two cases:
    /// a folder sized inside a container left out of Library's total, and that container
    /// holding its row afterwards, so it is no longer left out (a change in it is mapped).
    @Test func walkInsideALeftOutPlaceWatchesItFirst() async throws {
        let h = try SizeHarness()
        let library = h.home + "/Library"
        let containers = library + "/Containers"
        let skipped: Exclusions = {
            var exclusions = Exclusions()
            exclusions.addSkippedRoot(containers)
            exclusions.addSkippedRoot(library + "/Mail")
            return exclusions
        }()
        h.fake.respond { job in
            job.root == library ? FakeWalker.completed(100, exclusions: skipped) : FakeWalker.completed(7)
        }
        h.grants.recordListing(of: library, error: nil)
        let lib = try h.observe("home/Library", context: "home")
        await h.settle()
        await h.startStream()
        #expect(h.feed.watches.last?.exclusions == [containers, library + "/Mail"])
        let streams = h.feed.watches.count

        // A folder inside a container the user browses: its walk waits for a new stream.
        h.fake.hold(true)
        let data = "home/Library/Containers/c"
        var d: SizeObservation? = try h.observe(data + "/d", context: data)
        #expect(await eventually { h.fake.jobs.count == 2 })
        #expect(h.feed.watches.count == streams + 1)
        let stream = try #require(h.feed.watches.last)
        #expect(stream.exclusions == [library + "/Mail"])
        let start = h.feed.currentEventID
        #expect(try #require(stream.since) <= start)
        // A change in it during the walk: the result is not trusted.
        h.feed.change(h.path(data + "/d/x"))
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        #expect(d?.state == SizeHarness.ready(7, stale: true))
        #expect(h.cached(data + "/d")?.dirty == true)
        d?.cancelNow()
        d = nil
        await h.advance(1)

        // The container holds a cached row now: no longer left out, its changes map.
        #expect(h.feed.watches.last?.paths == [library])
        #expect(h.feed.watches.last?.exclusions == [library + "/Mail"])
        h.service.flush()
        h.feed.change(h.path(data + "/d"))
        #expect(lib.state.isStale == false)
        #expect(h.cached(data + "/d")?.dirty == true)
    }

    /// The same for a walk that may go into a place left out because the user opened it since:
    /// home's total left Library out, Library is opened, and home's walk into it starts after
    /// the new stream, which watches Library.
    @Test func walkIntoAnOpenedPlaceWatchesItFirst() async throws {
        let h = try SizeHarness()
        let library = h.home + "/Library"
        let skipped: Exclusions = {
            var exclusions = Exclusions()
            exclusions.addSkippedRoot(library)
            return exclusions
        }()
        h.fake.respond { job in
            job.policy.decision(forFolder: library) == .enter
                ? FakeWalker.completed(200) : FakeWalker.completed(100, exclusions: skipped)
        }
        let home = try h.observe("home")
        await h.settle()
        await h.startStream()
        #expect(h.feed.watches.last?.exclusions == [library])
        let streams = h.feed.watches.count
        h.fake.hold(true)
        h.grants.recordListing(of: library, error: nil)
        #expect(await eventually { h.fake.jobs.count == 2 })
        #expect(h.feed.watches.count == streams + 1)
        let stream = try #require(h.feed.watches.last)
        #expect(!stream.exclusions.contains(library))
        // The places inside Library it never enters are still left out.
        #expect(stream.exclusions.contains(library + "/Containers"))
        h.feed.change(library + "/Caches/k")
        h.fake.hold(false)
        h.fake.release()
        await h.settle()
        #expect(home.state == SizeHarness.ready(200, stale: true))
        #expect(h.cached("home")?.dirty == true)
    }

    /// A place left out of a total is opened while that total's walk runs (a grant leaves
    /// running walks alone): the result is out of date as soon as it arrives, and computed
    /// again at once, into the place (D15, Q8).
    @Test func placeOpenedDuringAWalkMakesItsResultOutOfDate() async throws {
        let h = try SizeHarness()
        let library = h.home + "/Library"
        let skipped: Exclusions = {
            var exclusions = Exclusions()
            exclusions.addSkippedRoot(library)
            return exclusions
        }()
        h.fake.respond { job in
            job.policy.decision(forFolder: library) == .enter
                ? FakeWalker.completed(200) : FakeWalker.completed(100, exclusions: skipped)
        }
        h.fake.hold(true)
        let home = try h.observe("home")
        #expect(await eventually { h.fake.jobs.count == 1 })
        h.grants.recordListing(of: library, error: nil)
        h.fake.hold(false)
        h.fake.release()
        #expect(await eventually { h.fake.jobs.count == 2 })
        await h.settle()
        #expect(home.state.size?.logical == 200)
        #expect(home.state.size?.exclusions.skippedRoots.isEmpty == true)
        await h.startStream()
        #expect(home.state == SizeHarness.ready(200))
    }

    /// The cover (the folders not inside another watched one) is worked out from a sort,
    /// whatever bytes sort between a folder and its subtree ("a b", "a!b" and "a-b" sort
    /// between "a" and "a/c"); it agrees with comparing every pair.
    @Test func minimalCoverKeepsOnlyOutermostFolders() {
        let paths = ["/a/c", "/a b", "/a!b/x", "/a", "/a!b", "/ab", "/a b/c", "/z/y", "/z/y/x", "/q", "/a-b/c"]
        #expect(FolderSizeService.minimalCover(paths) == ["/a", "/a b", "/a!b", "/a-b/c", "/ab", "/q", "/z/y"])
        #expect(FolderSizeService.minimalCover(["/a", "/", "/b"]) == ["/"])
        #expect(FolderSizeService.minimalCover([String]()).isEmpty)
        // Random trees, against the pairwise definition.
        var generator = SystemRandomNumberGenerator()
        let names = ["a", "b", "a b", "a!", "a-", "a.", "ab", "é"]
        for _ in 0..<50 {
            var set: Set<String> = []
            for _ in 0..<40 {
                let depth = Int.random(in: 1...4, using: &generator)
                set.insert("/" + (0..<depth).map { _ in names.randomElement(using: &generator)! }.joined(separator: "/"))
            }
            let expected = set.filter { path in
                !set.contains { $0 != path && FolderPath.isAtOrInside(path, $0) }
            }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            #expect(FolderSizeService.minimalCover(set) == expected)
        }
    }

    /// A listing of hundreds of folder rows (a `node_modules`, Calculate all sizes on) is
    /// observed and walked without the main thread working out the cover or the queue again
    /// for every row: each observation, walk start and walk end stays cheap. (Before, the
    /// cover was redone in O(n²) at every walk start and end: about 190 s of main-thread work
    /// for 500 rows in a Debug build.)
    @Test func manySiblingRowsStayCheap() async throws {
        let h = try SizeHarness()
        let count = 500
        let clock = ContinuousClock()
        let began = clock.now
        h.fake.hold(true)
        var observations: [SizeObservation] = []
        for index in 0..<count {
            observations.append(try h.observe("big/row\(index)", context: "big"))
        }
        let observed = clock.now - began
        // The stream is made while the first walks run: from then on, no change of the cover is
        // pending, and each walk start and end asks whether the cover changed.
        #expect(await eventually { h.fake.running == 4 })
        h.clock.advance(.seconds(1))
        h.service.tick()
        #expect(h.feed.watches.last?.paths.count == count)
        let walking = clock.now
        h.fake.hold(false)
        for _ in 0..<4 { h.fake.release() }
        #expect(await eventually(within: 60) { observations.allSatisfy { $0.state.size != nil } })
        let walked = clock.now - walking
        #expect(h.fake.jobs.count == count)
        #expect(h.feed.watches.count == 1)
        #expect(observed < .seconds(10), "observing \(count) rows took \(observed)")
        #expect(walked < .seconds(20), "walking \(count) rows took \(walked)")
        print("manySiblingRowsStayCheap: \(count) rows observed in \(observed), walked in \(walked)")
    }

    /// Inside an app's container the user browsed (rows kept in memory only), events still map.
    @Test func eventsInsideABrowsedContainerStillMap() async throws {
        let h = try SizeHarness()
        let data = "home/Library/Containers/com.example/Data"
        let a = try h.observe(data + "/a", context: data)
        await h.settle()
        await h.startStream()
        #expect(h.volatile.row(volume: "boot", path: h.path(data + "/a")) != nil)
        #expect(h.cache.row(volume: "boot", path: h.path(data + "/a")) == nil)
        h.feed.change(h.path(data + "/a/x"))
        #expect(a.state.isStale)
    }

    @Test func trailingSlashEventPathsMap() async throws {
        let h = try SizeHarness()
        let a = try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        h.feed.currentEventID += 1
        h.feed.send([ChangeEvent(path: h.path("ctx/a") + "/", id: h.feed.currentEventID)])
        #expect(a.state.isStale)
    }

    @Test func fileIDMismatchRejectsRow() async throws {
        let h = try SizeHarness { prepared in
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/ctx/a", fileID: 1, size: FolderSize(logical: 7), eventID: 1,
                        walkMilliseconds: 500),
                    CachedSize(
                        path: prepared.root + "/ctx/a/sub", fileID: 2, size: FolderSize(logical: 5, files: 2000),
                        eventID: 1, role: .checkpoint),
                ])
        }
        // Another folder stands at that path now.
        let a = try h.observe("ctx/a")
        #expect(a.state == .computing)
        #expect(h.cached("ctx/a/sub") == nil)
        await h.settle()
        #expect(a.state == SizeHarness.ready(100))
        #expect(h.fake.jobs.first?.composable.isEmpty == true)
    }

    // MARK: Persistence

    @Test func rowsInsideProtectedRootsAreNotPersisted() async throws {
        let h = try SizeHarness()
        let documents = h.home + "/Documents"
        h.fake.respond { job in
            FakeWalker.completed(
                100, milliseconds: 500,
                checkpoints: job.root == documents + "/b"
                    ? [CheckpointRow(path: documents + "/b/big", fileID: nil, size: FolderSize(logical: 9, files: 5000))]
                    : [])
        }
        h.grants.recordListing(of: documents, error: nil)
        try h.observe("home/Documents", context: "home")
        try h.observe("home/Documents/b", context: "home/Documents")
        try h.observe("home/Library/Caches/k", context: "home/Library")
        await h.settle()
        // The place itself is named in its parent's listing anyway; nothing inside it is written.
        #expect(h.cache.row(volume: "boot", path: documents) != nil)
        #expect(h.cache.row(volume: "boot", path: documents + "/b") == nil)
        #expect(h.volatile.row(volume: "boot", path: documents + "/b") != nil)
        #expect(h.cache.row(volume: "boot", path: documents + "/b/big") == nil)
        #expect(h.volatile.row(volume: "boot", path: documents + "/b/big") != nil)
        // ~/Library is guarded, not protected: its caches are written like any folder.
        #expect(h.cache.row(volume: "boot", path: h.home + "/Library/Caches/k") != nil)
    }

    @Test func cheapRowsStayVolatile() async throws {
        let h = try SizeHarness()
        let root = h.root
        h.fake.respond { job in
            switch job.root {
            case root + "/ctx/cheap": FakeWalker.completed(1, files: 10, milliseconds: 5)
            case root + "/ctx/slow": FakeWalker.completed(1, files: 10, milliseconds: 150)
            default: FakeWalker.completed(1, files: 1500, milliseconds: 5)
            }
        }
        for name in ["cheap", "slow", "many"] { try h.observe("ctx/" + name) }
        await h.settle()
        #expect(h.cache.row(volume: "boot", path: h.path("ctx/cheap")) == nil)
        #expect(h.volatile.row(volume: "boot", path: h.path("ctx/cheap")) != nil)
        #expect(h.cache.row(volume: "boot", path: h.path("ctx/slow")) != nil)
        #expect(h.cache.row(volume: "boot", path: h.path("ctx/many")) != nil)

        // Without event history, nothing is written.
        let v = try SizeHarness(uuid: nil)
        v.fake.respond { _ in FakeWalker.completed(1, files: 1500, milliseconds: 500) }
        try v.observe("ctx/slow")
        await v.settle()
        #expect(v.cache.rowCount == 0)
        #expect(v.volatile.row(volume: "boot", path: v.path("ctx/slow")) != nil)
    }

    /// A parent's walk finds rows that were shown: one as a checkpoint (big), one as a finished
    /// child of a stopped walk (small but slow, so written down). Both keep their role, walk
    /// time and last use with the new values, and the small one stays in the file instead of
    /// moving to memory as a checkpoint (the third verifier's case X).
    @Test func parentWalkKeepsShownRowsShown() async throws {
        let h = try SizeHarness()
        let big = h.path("ctx/t/big")
        let slow = h.path("ctx/t/slow")
        let stopped = Locked(false)
        h.fake.respond { job in
            switch job.root {
            case big: return FakeWalker.completed(1, files: 1500, milliseconds: 500)
            case slow: return FakeWalker.completed(1, files: 10, milliseconds: 300)
            default:
                // The parent: stopped once with its finished children, then completed.
                if stopped.withLock({ was in defer { was = true }; return !was }) {
                    return .cancelled(
                        checkpoints: [],
                        rootChildren: [CheckpointRow(path: slow, fileID: nil, size: FolderSize(logical: 2, files: 11))])
                }
                return FakeWalker.completed(
                    3, files: 1512,
                    checkpoints: [CheckpointRow(path: big, fileID: nil, size: FolderSize(logical: 2, files: 1501))])
            }
        }
        try h.observe("ctx/t/big")
        try h.observe("ctx/t/slow")
        await h.settle()
        let shownBig = try #require(h.cache.row(volume: "boot", path: big))
        let shownSlow = try #require(h.cache.row(volume: "boot", path: slow))
        #expect(shownBig.role == .shown && shownSlow.role == .shown)

        try h.observe("ctx/t", context: "ctx")
        await h.settle()
        #expect(h.fake.roots.filter { $0 == h.path("ctx/t") }.count == 2)
        let bigRow = try #require(h.cache.row(volume: "boot", path: big))
        #expect(bigRow.size == FolderSize(logical: 2, files: 1501))
        #expect(bigRow.role == .shown)
        #expect(bigRow.walkMilliseconds == 500)
        #expect(bigRow.lastUsed == shownBig.lastUsed)
        #expect(h.volatile.row(volume: "boot", path: slow) == nil)
        let slowRow = try #require(h.cache.row(volume: "boot", path: slow))
        #expect(slowRow.size == FolderSize(logical: 2, files: 11))
        #expect(slowRow.role == .shown)
        #expect(slowRow.walkMilliseconds == 300)
        #expect(slowRow.lastUsed == shownSlow.lastUsed)
    }

    // MARK: Network

    @Test func networkCapGivesTooLarge() async throws {
        let h = try SizeHarness()
        h.fake.respond { _ in .tooLarge }
        // On a network volume only visible rows start.
        let a = try h.observe("ctx/a", priority: .nearby, isNetwork: true)
        await h.advance(1)
        #expect(h.fake.jobs.isEmpty)
        a.priority = .visible
        await h.settle()
        #expect(h.fake.jobs.count == 1)
        #expect(h.fake.jobs[0].isNetwork)
        #expect(a.state == .unavailable(.tooLarge))
    }
}
