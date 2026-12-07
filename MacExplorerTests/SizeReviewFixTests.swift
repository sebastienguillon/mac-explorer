import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// Step 2 review of the size engine: an eject that fails, a folder moved away and back, names
/// from inside protected places in the cache and in the event stream, network totals past their
/// lifetime, walks queued as a volume is unmounted, and what the main thread pays for a big
/// walk's taint and for eviction.
@Suite("Size engine: review fixes")
@MainActor struct SizeReviewFixTests {
    private func volumeRoot(_ h: SizeHarness, _ relative: String) throws -> String {
        try #require(FolderIdentity.resolve(URL(fileURLWithPath: h.path(relative), isDirectory: true))).volumeRootPath
    }

    private func policy(_ root: String) -> PrivacyPolicy {
        PrivacyPolicy(locations: ProtectedLocations(home: root + "/home"), context: root, grantedRoots: [])
    }

    // MARK: An eject that fails

    /// DiskArbitration asks for approval before it tries to unmount: an eject that then fails (a
    /// file open on the volume) leaves the volume mounted and shown. Its rows keep their sizes,
    /// nothing starts while it may still go, and the walk the approval stopped starts again once
    /// the volume plainly stayed. Forgetting the volume at the approval left every row at "--".
    @Test func failedEjectKeepsSizesAndRestartsTheWalksItStopped() async throws {
        let guardian = FakeEjectGuard()
        let h = try SizeHarness(uuid: nil, ejectGuard: guardian)
        h.service.isEnergyConstrained = { false }
        let a = try h.observe("v/a")
        await h.settle()
        #expect(a.state == SizeHarness.ready(100))
        h.fake.hold(true)
        let b = try h.observe("v/b")
        #expect(await eventually { h.fake.running == 1 })
        guardian.fire(try volumeRoot(h, "v"))
        #expect(await eventually { h.fake.jobs.last?.cancel.isSet == true })
        await h.settle()
        // Held: the stopped walk waits, the sizes stay.
        #expect(a.state == SizeHarness.ready(100))
        #expect(h.cached("v/a") != nil)
        #expect(h.fake.jobs.count == 2)
        #expect(h.service.hasPendingWork)
        // Still mounted, on the same device, once the hold is over: it starts again.
        h.fake.hold(false)
        await h.advance(6)
        #expect(await eventually { h.fake.jobs.count == 3 })
        await h.settle()
        #expect(b.state == SizeHarness.ready(100))
        #expect(a.state == SizeHarness.ready(100))
    }

    /// The same approval for a volume that does go: forgotten as soon as nothing is mounted at
    /// its root any more, and nothing is started there. A window showing that folder again (the
    /// volume came back) gets it decided again rather than left at "--".
    @Test func ejectedVolumeIsForgottenAndDecidedAgainWhenShownAgain() async throws {
        let guardian = FakeEjectGuard()
        let h = try SizeHarness(uuid: nil, ejectGuard: guardian)
        h.service.isEnergyConstrained = { false }
        h.service.mountedDevice = { _ in nil }
        let a = try h.observe("v/a")
        await h.settle()
        guardian.fire(try volumeRoot(h, "v"))
        #expect(await eventually { a.state == .unknown })
        #expect(h.cached("v/a") == nil)
        await h.advance(6)
        #expect(h.fake.jobs.count == 1)
        h.service.mountedDevice = { path in
            var info = stat()
            return stat(path, &info) == 0 ? info.st_dev : nil
        }
        let again = try h.observe("v/a")
        await h.settle()
        #expect(h.fake.jobs.count == 2)
        #expect(again.state == SizeHarness.ready(100))
        #expect(a.state == SizeHarness.ready(100))
    }

    // MARK: Walks queued as a volume is unmounted

    /// A walk queued before the approval looked for the walks to stop (or started by the service
    /// before it heard of the approval) registers after that list was taken: it is stopped as it
    /// registers, and the walker opens nothing. Once the volume is settled, walks run again.
    @Test func walkRegisteringOnAVolumeBeingUnmountedOpensNothing() throws {
        let scratch = try Scratch()
        let volume = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        try scratch.makeFolder("a")
        let registry = WalkRegistry()
        #expect(registry.cancelWalks(onVolumeAt: volume, waitingUpTo: .milliseconds(0)) == 0)
        let queued = CancelFlag()
        registry.leave(registry.enter(path: volume + "/a", cancel: queued))
        #expect(queued.isSet)
        // A sibling whose name only starts the same is another place.
        let elsewhere = CancelFlag()
        registry.leave(registry.enter(path: volume + "x/a", cancel: elsewhere))
        #expect(!elsewhere.isSet)

        var walker = BulkWalker()
        let hooks = BulkWalker.Hooks()
        walker.hooks = hooks
        var job = WalkJob(root: volume + "/a", policy: policy(volume))
        job.cancel = queued
        let trace = WalkTrace()
        job.trace = trace
        #expect(walker.walk(job) == .cancelled(checkpoints: [], rootChildren: []))
        #expect(trace.paths.isEmpty)
        #expect(hooks.peakDescriptors == 0)

        registry.volumeSettled(volume)
        let later = CancelFlag()
        registry.leave(registry.enter(path: volume + "/a", cancel: later))
        #expect(!later.isSet)
        #expect(!registry.isGoing(volume + "/a"))
    }

    // MARK: A folder moved away and back

    /// FSEvents reports what changed in a folder while it sat at another path under that path:
    /// a folder moved away, changed and moved back under its old name keeps its file ID, and
    /// its old total was composed as a current one. Its change time is later than the total:
    /// the walk goes in.
    @Test func walkGoesIntoAFolderMovedAwayAndBack() throws {
        let scratch = try Scratch()
        let root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        try scratch.makeFolder("p/nm/pkgA")
        try scratch.makeFolder("p/nm/pkgB")
        try scratch.makeFile("p/nm/pkgA/f", bytes: 10)
        try scratch.makeFile("p/nm/pkgB/f", bytes: 20)
        let nm = root + "/p/nm"
        let cached = Checkpoint(
            size: FolderSize(logical: 30, files: 2, folders: 2), fileID: SizeHarness.inode(nm), checkedThrough: 1,
            computed: Date().timeIntervalSinceReferenceDate)
        func walk() -> (FolderSize, [String])? {
            var job = WalkJob(root: root + "/p", policy: policy(root))
            job.composable = [nm: cached]
            guard case .completed(let size, _, _, let composed, _) = BulkWalker().walk(job) else { return nil }
            return (size, composed)
        }
        let before = try #require(walk())
        #expect(before.1 == [nm])
        #expect(before.0.logical == 30)

        try scratch.move("p/nm", to: "p/nm.bak")
        try FileManager.default.removeItem(at: scratch.url("p/nm.bak/pkgB"))
        try scratch.move("p/nm.bak", to: "p/nm")
        #expect(SizeHarness.inode(nm) == cached.fileID)
        let after = try #require(walk())
        #expect(after.1.isEmpty)
        #expect(after.0.logical == 10)
        #expect(after.0.files == 1)
    }

    /// A cached child moved away and back is dropped with its subtree: what changed while it was
    /// elsewhere never reached them. (Review round 2) The file-level stream names it at both
    /// paths (rule 4a); the child check of the parent's event (rule 4) no longer looks at its
    /// change time. A child changed in place keeps its subtree; its own events make it dirty.
    @Test func childMovedAwayAndBackIsDroppedWithItsSubtree() async throws {
        let h = try SizeHarness(rowChecks: RowCheckQueue()) { prepared in
            try prepared.scratch.makeFolder("ctx/a/nm/pkgA")
            try prepared.scratch.makeFolder("ctx/a/kept/sub")
            let rows = ["ctx/a/nm", "ctx/a/nm/pkgA", "ctx/a/kept", "ctx/a/kept/sub"].map { relative in
                let path = prepared.root + "/" + relative
                return CachedSize(
                    path: path, fileID: SizeHarness.inode(path), size: FolderSize(logical: 5, files: 2000), eventID: 1,
                    role: .checkpoint)
            }
            prepared.cache.save(volume: "boot", rows: rows)
        }
        try h.observe("ctx/a")
        await h.settle()
        await h.startStream()
        try h.scratch.makeFile("ctx/a/kept/new", bytes: 1)
        try h.scratch.move("ctx/a/nm", to: "ctx/a/nm.bak")
        try FileManager.default.removeItem(at: h.scratch.url("ctx/a/nm.bak/pkgA"))
        try h.scratch.move("ctx/a/nm.bak", to: "ctx/a/nm")
        h.feed.send(
            FileLevelEvents.mapped(
                [
                    ("ctx/a/kept/new", FileLevelEvents.created), ("ctx/a/nm.bak", FileLevelEvents.dirRenamed),
                    ("ctx/a/nm.bak/pkgA", FileLevelEvents.dirRemoved), ("ctx/a/nm", FileLevelEvents.dirRenamed),
                ], under: h.root, feed: h.feed))
        #expect(await eventually { h.cached("ctx/a/nm") == nil })
        #expect(h.cached("ctx/a/nm/pkgA") == nil)
        #expect(h.cached("ctx/a/kept") != nil)
        #expect(h.cached("ctx/a/kept/sub") != nil)
    }

    // MARK: Taint

    /// The taint of a walk answers what the list of events did: a row at or above a change, or
    /// at or below a place where anything may have changed.
    @Test func taintMarksRowsAtOrAboveAChangeAndBelowAScan() {
        var taint = WalkTaint()
        #expect(taint.isEmpty)
        #expect(!taint.taints("/r"))
        taint.add("/r/a/b", recursive: false)
        taint.add("/r/a/b", recursive: false)
        taint.add("/r/m", recursive: true)
        #expect(!taint.isEmpty)
        for path in ["/r/a/b", "/r/a", "/r", "/", "/r/m", "/r/m/x/y"] { #expect(taint.taints(path), "\(path)") }
        for path in ["/r/a/b/c", "/r/a/bc", "/r/mm", "/q"] { #expect(!taint.taints(path), "\(path)") }
        var everything = WalkTaint()
        everything.add("/", recursive: true)
        #expect(everything.taints("/any/path"))
    }

    /// A build under a big tree while it is walked: 10,000 folders changed, 2,000 checkpoints
    /// found. Deciding which saved rows the changes reach is a lookup per level, not a pass over
    /// every event for each row (this test took 64 s in the Debug build before, on the main
    /// thread as the walk's result arrived).
    @Test func manyChangesDuringABigWalkAreCheapToApply() async throws {
        let h = try SizeHarness()
        let a = h.path("ctx/a")
        let checkpoints = (0..<2_000).map {
            CheckpointRow(path: a + "/c\($0)/d", fileID: nil, size: FolderSize(logical: 1, files: 1000))
        }
        h.fake.respond { _ in
            .completed(
                FolderSize(logical: 2000, files: 2_000_000), checkpoints: checkpoints, negatives: [], composed: [],
                milliseconds: 30_000)
        }
        h.fake.hold(true)
        let observation = try h.observe("ctx/a")
        #expect(await eventually { h.fake.running == 1 })
        let first = h.feed.currentEventID
        h.feed.currentEventID += 10_000
        h.feed.send((1...10_000).map { ChangeEvent(path: a + "/build/o\($0)", id: first + UInt64($0)) })
        let started = ContinuousClock.now
        h.fake.release()
        await h.settle()
        let elapsed = ContinuousClock.now - started
        #expect(observation.state.isStale)
        #expect(h.cached("ctx/a")?.dirty == true)
        #expect(h.cached("ctx/a/c0/d")?.dirty == false)
        #expect(elapsed < .seconds(2), "\(elapsed)")
    }

    // MARK: Network totals

    /// FSEvents never sees other computers' changes on a network volume: a total older than a
    /// network row's lifetime is not composed into its parent, even while it is watched.
    @Test func networkTotalPastItsLifetimeIsNotComposed() async throws {
        for aged in [false, true] {
            let h = try SizeHarness()
            let x = h.path("ctx/p/x")
            let child = try h.observe("ctx/p/x", isNetwork: true)
            await h.settle()
            #expect(child.state == SizeHarness.ready(100))
            if aged {
                var row = try #require(h.volatile.row(volume: "boot", path: x))
                row.computed -= h.service.limits.networkRowLifetime + 60
                h.volatile.save(volume: "boot", rows: [row])
            }
            try h.observe("ctx/p", context: "ctx", isNetwork: true)
            await h.settle()
            #expect(h.fake.jobs.last?.root == h.path("ctx/p"))
            #expect((h.fake.jobs.last?.composable[x] != nil) == !aged, "aged: \(aged)")
        }
    }

    // MARK: Names from inside protected places

    /// A walk that entered places the user opened (Desktop, Library, CloudStorage, a provider's
    /// folder) skips what is protected inside them. Those names (a Photos library on the
    /// Desktop, another provider's folder with its account) and the rows of places nested in a
    /// protected place stay in the session's memory: the file under Caches is readable by any
    /// process of the user (§4.5 rule 2). The totals themselves are unchanged.
    @Test func namesFromInsideProtectedPlacesStayOutOfTheFile() async throws {
        var limits = FolderSizeService.Limits()
        limits.persistMilliseconds = 0
        limits.checkpointFiles = 1
        let h = try SizeHarness(realWalker: true, limits: limits)
        try h.scratch.makeFolder("home/Desktop/Proj/Family.photoslibrary/inner")
        try h.scratch.makeFile("home/Desktop/note", bytes: 3)
        try h.scratch.makeFolder("home/dev")
        try h.scratch.makeFile("home/dev/f", bytes: 5)
        try h.scratch.makeFolder("home/Library/CloudStorage/GoogleDrive-jane@example.com")
        try h.scratch.makeFolder("home/Library/CloudStorage/Dropbox")
        try h.scratch.makeFile("home/Library/CloudStorage/Dropbox/f", bytes: 7)
        for place in ["Desktop", "Library", "Library/CloudStorage", "Library/CloudStorage/Dropbox"] {
            h.grants.recordListing(of: h.home + "/" + place, error: nil)
        }
        let home = try h.observe("home")
        await h.settle()
        let photos = h.home + "/Desktop/Proj/Family.photoslibrary"
        let drive = h.home + "/Library/CloudStorage/GoogleDrive-jane@example.com"
        #expect(home.state.size?.logical == 15)
        #expect(home.state.size?.exclusions.skippedRoots == [photos, drive])
        for relative in [
            "", "/Desktop", "/Library", "/Library/CloudStorage", "/Library/CloudStorage/Dropbox",
        ] {
            #expect(h.cache.row(volume: "boot", path: h.home + relative) == nil, "\(relative)")
            #expect(h.volatile.row(volume: "boot", path: h.home + relative) != nil, "\(relative)")
        }
        #expect(h.cache.row(volume: "boot", path: h.home + "/dev") != nil)
        for path in h.cache.paths(volume: "boot") {
            #expect(!path.contains("CloudStorage/") && !path.contains("Desktop/"), "\(path)")
        }
        #expect(h.cache.skippedRoots(volume: "boot").isEmpty)
    }

    /// Rows an earlier build wrote with such names are deleted from the file as the volume is
    /// first used in a session, before anything can use them; the others stay.
    @Test func rowsWrittenWithProtectedNamesAreDeleted() async throws {
        let h = try SizeHarness { prepared in
            let home = prepared.root + "/home"
            var leaking = Exclusions()
            leaking.addSkippedRoot(home + "/Desktop/Proj/Family.photoslibrary")
            var place = Exclusions()
            place.addSkippedRoot(home + "/Desktop")
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: home, fileID: nil, size: FolderSize(logical: 1, files: 2000, exclusions: leaking),
                        eventID: 1),
                    CachedSize(
                        path: home + "/Library/CloudStorage/Dropbox", fileID: nil,
                        size: FolderSize(logical: 1, files: 2000), eventID: 1, role: .checkpoint),
                    CachedSize(
                        path: prepared.root + "/dev", fileID: nil,
                        size: FolderSize(logical: 1, files: 2000, exclusions: place), eventID: 1, role: .checkpoint),
                ])
        }
        try h.observe("ctx/a")
        #expect(h.cache.row(volume: "boot", path: h.home) == nil)
        #expect(h.cache.row(volume: "boot", path: h.home + "/Library/CloudStorage/Dropbox") == nil)
        #expect(h.cache.row(volume: "boot", path: h.path("dev")) != nil)
    }

    /// FSEvents looks every path the stream leaves out up as it starts the stream: a skipped
    /// place inside a protected one (a Photos library on the Desktop) would be looked at there
    /// without the user opening anything. Only places of their own are left out.
    @Test func streamNeverLeavesOutAPathInsideAProtectedPlace() async throws {
        let h = try SizeHarness()
        let nested = h.home + "/Desktop/Proj/Family.photoslibrary"
        let library = h.home + "/Library"
        h.fake.respond { _ in
            var exclusions = Exclusions()
            exclusions.addSkippedRoot(nested)
            exclusions.addSkippedRoot(library)
            return FakeWalker.completed(100, exclusions: exclusions)
        }
        try h.observe("home")
        await h.settle()
        await h.startStream()
        #expect(h.feed.watches.last?.paths == [h.home])
        #expect(h.feed.watches.last?.exclusions == [library])
    }

    // MARK: Eviction

    /// Eviction as first written: every remaining checkpoint looked at again for each row it
    /// deleted. The reference the linear one must match.
    private static func referenceEviction(
        _ rows: [CachedSize], volume: String, keepingAtMost limit: Int, keep: Set<String>
    ) -> Set<String> {
        var count = rows.count
        guard count > limit else { return Set(rows.map(\.path)) }
        var shown = Set(rows.filter { $0.role == .shown }.map(\.path))
        func isServed(_ row: CachedSize) -> Bool { FolderPath.ancestors(of: row.path).contains(where: shown.contains) }
        var deleted: Set<String> = []
        var remaining = rows.filter { $0.role == .checkpoint }
        for row in remaining.filter({ !isServed($0) }).sorted(by: { $0.lastUsed < $1.lastUsed }) {
            guard count > limit else { break }
            deleted.insert(row.path)
            count -= 1
        }
        remaining.removeAll { deleted.contains($0.path) }
        for row in rows.filter({ $0.role == .shown && !keep.contains($0.path) }).sorted(by: { $0.lastUsed < $1.lastUsed }) {
            guard count > limit else { break }
            deleted.insert(row.path)
            count -= 1
            shown.remove(row.path)
            let orphaned = remaining.filter { FolderPath.isAtOrInside($0.path, row.path) && !isServed($0) }
            for checkpoint in orphaned {
                deleted.insert(checkpoint.path)
                count -= 1
            }
            let keys = Set(orphaned.map(\.path))
            remaining.removeAll { keys.contains($0.path) }
        }
        return Set(rows.map(\.path)).subtracting(deleted)
    }

    /// Random trees of shown rows and checkpoints, nested in every way: eviction keeps exactly
    /// what it kept before.
    @Test func evictionKeepsWhatItKeptBefore() {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        for round in 0..<40 {
            var paths: Set<String> = []
            while paths.count < 120 {
                let depth = 1 + next(5)
                paths.insert("/v" + (0..<depth).map { _ in "/" + ["a", "b", "c", "d"][next(4)] }.joined())
            }
            var generator = SeededGenerator(state: UInt64(round + 1))
            let order = paths.sorted().shuffled(using: &generator)
            let rows = order.enumerated().map { index, path in
                CachedSize(
                    path: path, fileID: nil, size: FolderSize(logical: 1, files: 1), eventID: 1, computed: 0,
                    lastUsed: Double(index), role: next(3) == 0 ? .shown : .checkpoint)
            }
            let keep = Set(rows.filter { $0.role == .shown && next(4) == 0 }.map(\.path))
            let limit = 10 + next(100)
            let cache = MemorySizeCache()
            cache.save(volume: "v", rows: rows)
            cache.evict(keepingAtMost: limit, keep: keep)
            let expected = Self.referenceEviction(rows, volume: "v", keepingAtMost: limit, keep: keep)
            #expect(Set(cache.paths(volume: "v")) == expected, "round \(round)")
        }
    }

    /// 30,000 rows, 18,000 over the cap: well under a second (seconds to a minute before, on
    /// the main thread, at launch and after walks).
    @Test func evictionStaysCheapOverTheCap() {
        let cache = MemorySizeCache()
        var rows: [CachedSize] = []
        for index in 0..<5_000 {
            let shown = "/v/p\(index)"
            rows.append(
                CachedSize(
                    path: shown, fileID: nil, size: FolderSize(logical: 1, files: 5000), eventID: 1, computed: 0,
                    lastUsed: Double(index)))
            for child in 0..<5 {
                rows.append(
                    CachedSize(
                        path: shown + "/c\(child)", fileID: nil, size: FolderSize(logical: 1, files: 1000), eventID: 1,
                        computed: 0, lastUsed: Double(index), role: .checkpoint))
            }
        }
        cache.save(volume: "v", rows: rows)
        let started = ContinuousClock.now
        cache.evict(keepingAtMost: 12_000, keep: [])
        let elapsed = ContinuousClock.now - started
        #expect(cache.rowCount == 12_000)
        #expect(cache.row(volume: "v", path: "/v/p2999/c0") == nil)
        #expect(cache.row(volume: "v", path: "/v/p3000/c0") != nil)
        #expect(elapsed < .seconds(2), "\(elapsed)")
    }

    /// A cache over its cap at launch is evicted once the app is up, not while the service is
    /// made (before the first window).
    @Test func cacheOverItsCapIsEvictedAfterLaunch() async throws {
        var limits = FolderSizeService.Limits()
        limits.cacheCap = 2
        limits.evictAbove = 3
        let h = try SizeHarness(limits: limits) { prepared in
            prepared.cache.save(
                volume: "boot",
                rows: (0..<5).map {
                    CachedSize(
                        path: prepared.root + "/r\($0)", fileID: nil, size: FolderSize(logical: 1, files: 2000),
                        eventID: 1, lastUsed: Double($0))
                })
        }
        #expect(h.cache.rowCount == 5)
        await h.advance(10)
        #expect(h.cache.rowCount == 2)
    }
}

/// A repeatable shuffle.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}
