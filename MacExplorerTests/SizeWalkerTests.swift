import Darwin
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import MacExplorer

/// The folder-size walker on real trees in a scratch folder: what it counts, what it never
/// opens, how it stops. The privacy policy is built for a fake home inside the scratch folder.
@Suite("Size walker")
struct SizeWalkerTests {
    let scratch: Scratch
    let root: String

    init() throws {
        scratch = try Scratch()
        root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
    }

    private func job(_ relative: String, trace: WalkTrace? = nil) -> WalkJob {
        let path = root + "/" + relative
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: root + "/home"), context: path, grantedRoots: [])
        var job = WalkJob(root: path, policy: policy)
        job.trace = trace
        return job
    }

    private func walk(_ relative: String, walker: BulkWalker = BulkWalker(), configure: (inout WalkJob) -> Void = { _ in })
        -> WalkOutcome
    {
        var job = job(relative)
        configure(&job)
        return walker.walk(job)
    }

    private func size(_ outcome: WalkOutcome) -> FolderSize? {
        if case .completed(let size, _, _, _, _) = outcome { return size }
        return nil
    }

    private func write(_ relative: String, bytes: Int) throws {
        try scratch.makeFolder((relative as NSString).deletingLastPathComponent)
        try scratch.makeFile(relative, bytes: bytes)
    }

    @Test func logicalSizeCountsResourceForks() throws {
        try write("t/file", bytes: 1000)
        let fork = [UInt8](repeating: 7, count: 5000)
        #expect(setxattr(root + "/t/file", "com.apple.ResourceFork", fork, fork.count, 0, 0) == 0)
        #expect(size(walk("t"))?.logical == 6000)
    }

    /// Compressed files count at their uncompressed length. `ditto --hfsCompression` cannot
    /// compress inside every environment (a sandboxed run copies plainly), so the walk of a copy
    /// is checked either way, and the compressed binaries of `/bin` (read only) are checked
    /// against `lstat`.
    @Test func compressedCountsUncompressed() throws {
        try scratch.makeFolder("src")
        try scratch.makeFolder("t")
        try Data(repeating: UInt8(ascii: "a"), count: 200_000).write(to: scratch.url("src/big.txt"))
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["--hfsCompression", root + "/src/big.txt", root + "/t/big.txt"]
        try ditto.run()
        ditto.waitUntilExit()
        try #require(ditto.terminationStatus == 0)
        #expect(size(walk("t"))?.logical == 200_000)

        var expected: Int64 = 0
        var compressed = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: "/bin") {
            var info = stat()
            guard lstat("/bin/" + name, &info) == 0, (info.st_mode & S_IFMT) != S_IFDIR else { continue }
            expected += info.st_size
            if info.st_flags & UInt32(UF_COMPRESSED) != 0 { compressed += 1 }
        }
        try #require(compressed > 0)
        let bin = WalkJob(
            root: "/bin",
            policy: PrivacyPolicy(locations: ProtectedLocations(home: root + "/home"), context: "/bin", grantedRoots: []))
        #expect(size(BulkWalker().walk(bin))?.logical == expected)
    }

    @Test func sparseCloneAndSymlink() throws {
        try scratch.makeFolder("t")
        let sparse = open(root + "/t/sparse", O_WRONLY | O_CREAT, 0o644)
        try #require(sparse >= 0)
        lseek(sparse, 10_000_000, SEEK_SET)
        _ = Darwin.write(sparse, [UInt8(1)], 1)
        close(sparse)
        try scratch.makeFile("t/original", bytes: 4096)
        #expect(clonefile(root + "/t/original", root + "/t/clone", 0) == 0)
        try FileManager.default.createSymbolicLink(atPath: root + "/t/apps", withDestinationPath: "/Applications")
        let trace = WalkTrace()
        let outcome = BulkWalker().walk(job("t", trace: trace))
        // Logical sizes: the sparse file and the clone at their length, the link at its own.
        #expect(size(outcome)?.logical == 10_000_001 + 4096 + 4096 + Int64("/Applications".utf8.count))
        #expect(size(outcome)?.files == 4)
        #expect(trace.paths == [root + "/t"])
    }

    @Test func hardLinksCountEach() throws {
        try write("t/f", bytes: 1000)
        #expect(link(root + "/t/f", root + "/t/g") == 0)
        // Like the rows of the listing: each name counts.
        #expect(size(walk("t"))?.logical == 2000)
    }

    @Test func unreadableFoldersArePartial() throws {
        try write("t/u000/f", bytes: 10)
        try write("t/u300/f", bytes: 10)
        try write("t/ok/f", bytes: 10)
        #expect(chmod(root + "/t/u000", 0) == 0)
        #expect(chmod(root + "/t/u300", 0o300) == 0)
        defer {
            chmod(root + "/t/u000", 0o755)
            chmod(root + "/t/u300", 0o755)
        }
        let total = try #require(size(walk("t")))
        #expect(total.exclusions.unreadableFolders == 2)
        #expect(total.logical == 10)
        #expect(total.folders == 3)
    }

    @Test func cancelStopsWithinOneDirectoryRead() throws {
        try scratch.makeFolder("t")
        for index in 0..<3000 {
            FileManager.default.createFile(atPath: root + "/t/f\(index)", contents: nil)
        }
        let cancel = CancelFlag()
        var walker = BulkWalker()
        let hooks = BulkWalker.Hooks(didRead: { _ in cancel.set() })
        walker.hooks = hooks
        let outcome = walk("t", walker: walker) { $0.cancel = cancel }
        #expect(outcome == .cancelled(checkpoints: [], rootChildren: []))
        #expect(hooks.readCalls == 1)
        #expect(hooks.openDescriptors == 0)
    }

    @Test func cancelledWalkKeepsFinishedWork() throws {
        try write("t/c1/f", bytes: 100)
        try write("t/c2/f", bytes: 200)
        try write("t/c3/f", bytes: 300)
        let cold = try #require(size(walk("t")))
        let cancel = CancelFlag()
        let children = Locked<Set<String>>([])
        let base = root + "/t"
        var walker = BulkWalker()
        // Stopped while reading the second child: the first is finished.
        walker.hooks = BulkWalker.Hooks(didRead: { path in
            guard path != base else { return }
            let count = children.withLock { set in
                set.insert(path)
                return set.count
            }
            if count == 2 { cancel.set() }
        })
        let outcome = walk("t", walker: walker) { $0.cancel = cancel }
        guard case .cancelled(_, let rootChildren) = outcome else {
            Issue.record("not cancelled: \(outcome)")
            return
        }
        try #require(rootChildren.count == 1)
        let finished = rootChildren[0]
        #expect(finished.size.files == 1)

        // A restart composes from it: that child is not opened again, the total is the same.
        let trace = WalkTrace()
        var restart = job("t", trace: trace)
        restart.composable = [finished.path: Checkpoint(size: finished.size, fileID: finished.fileID)]
        let again = BulkWalker().walk(restart)
        #expect(size(again) == cold)
        #expect(!trace.paths.contains(finished.path))
        #expect(trace.paths.count == 3)
        if case .completed(_, _, _, let composed, _) = again { #expect(composed == [finished.path]) }
    }

    @Test func descriptorCeiling() throws {
        let deep = Array(repeating: "d", count: 40).joined(separator: "/")
        try write("t/" + deep + "/f", bytes: 1)
        var walker = BulkWalker()
        let hooks = BulkWalker.Hooks()
        walker.hooks = hooks
        let total = try #require(size(walk("t", walker: walker)))
        #expect(total.folders == 40)
        // One per level being listed, never one per folder waiting.
        #expect(hooks.peakDescriptors <= 41)
        #expect(hooks.openDescriptors == 0)
    }

    /// Debug builds: a recursive walk overflowed a Dispatch worker's stack at about 135 levels.
    @Test func deepTreeDoesNotOverflowTheStack() async throws {
        let deep = Array(repeating: "d", count: 300).joined(separator: "/")
        try scratch.makeFolder("t/" + deep)
        let trace = WalkTrace()
        let job = job("t", trace: trace)
        // On a Dispatch worker, as the service runs walks.
        let outcome = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: BulkWalker().walk(job))
            }
        }
        let total = try #require(size(outcome))
        // 256 levels below the root are listed; the next one is an entry error, not entered.
        #expect(trace.paths.count == 257)
        #expect(total.exclusions.entryErrors == 1)
    }

    @Test func emfileIsRetryNotPartial() throws {
        try scratch.makeFolder("t/a/b/c/d")
        var walker = BulkWalker()
        let hooks = BulkWalker.Hooks(openAt: { parent, name, flags, depth in
            if depth == 3 {
                errno = EMFILE
                return -1
            }
            return openat(parent, name, flags)
        })
        walker.hooks = hooks
        #expect(walk("t", walker: walker) == .retryLater)
        #expect(hooks.openDescriptors == 0)
    }

    @MainActor @Test func checkpointCompositionEqualsColdWalk() throws {
        for index in 0..<6 { try write("t/x/f\(index)", bytes: 10) }
        try write("t/x/sub/h", bytes: 5)
        try write("t/y/g1", bytes: 7)
        try write("t/y/g2", bytes: 8)
        try write("t/top", bytes: 3)
        let coldOutcome = walk("t") { $0.checkpointFiles = 3 }
        let cold = try #require(size(coldOutcome))
        guard case .completed(_, let checkpoints, _, _, _) = coldOutcome else { return }
        #expect(checkpoints.map(\.path) == [root + "/t/x"])

        // From the checkpoint.
        let trace = WalkTrace()
        var composed = job("t", trace: trace)
        composed.composable = Dictionary(
            uniqueKeysWithValues: checkpoints.map { ($0.path, Checkpoint(size: $0.size, fileID: $0.fileID)) })
        #expect(size(BulkWalker().walk(composed)) == cold)
        #expect(trace.paths(under: root + "/t/x").isEmpty)

        // From the cache, a clean role-0 row included; a dirty one is not used.
        let cache = MemorySizeCache()
        let y = root + "/t/y"
        let yID = SizeHarness.inode(y)
        cache.save(
            volume: "boot",
            rows: checkpoints.map {
                CachedSize(path: $0.path, fileID: $0.fileID, size: $0.size, eventID: 1, role: .checkpoint)
            } + [CachedSize(path: y, fileID: yID, size: FolderSize(logical: 15, files: 2), eventID: 1, role: .shown)])
        let fromCache = cache.composable(volume: "boot", under: root + "/t")
        #expect(Set(fromCache.keys) == [root + "/t/x", y])
        let cacheTrace = WalkTrace()
        var cached = job("t", trace: cacheTrace)
        cached.composable = fromCache
        #expect(size(BulkWalker().walk(cached)) == cold)
        #expect(cacheTrace.paths == [root + "/t"])

        cache.markDirty(volume: "boot", paths: [y])
        #expect(Set(cache.composable(volume: "boot", under: root + "/t").keys) == [root + "/t/x"])
    }

    /// A subtree composed from cached totals is known only as far as the oldest of them: each
    /// checkpoint says so (the service saves it with that ID), one that used none says nothing.
    @Test func composedCheckpointsCarryTheirOldestCheckedID() throws {
        for index in 0..<4 {
            try write("t/y/f\(index)", bytes: 1)
            try write("t/x/f\(index)", bytes: 1)
        }
        try scratch.makeFolder("t/y/z")
        try scratch.makeFolder("t/y/v")
        try scratch.makeFolder("t/w")
        let z = root + "/t/y/z"
        let v = root + "/t/y/v"
        let w = root + "/t/w"
        let outcome = walk("t") { job in
            job.checkpointFiles = 4
            job.composable = [
                z: Checkpoint(size: FolderSize(logical: 2, files: 1), fileID: nil, checkedThrough: 30),
                v: Checkpoint(size: FolderSize(logical: 5, files: 1), fileID: nil, checkedThrough: 70),
                w: Checkpoint(size: FolderSize(logical: 3, files: 1), fileID: nil, checkedThrough: 50),
            ]
        }
        guard case .completed(let size, let checkpoints, _, let composed, _) = outcome else {
            Issue.record("not completed: \(outcome)")
            return
        }
        #expect(size.logical == 18)
        #expect(Set(composed) == [z, v, w])
        #expect(checkpoints.first { $0.path == root + "/t/y" }?.composedThrough == 30)
        let x = try #require(checkpoints.first { $0.path == root + "/t/x" })
        #expect(x.composedThrough == nil)
    }

    /// String level: a row of "/" is "/Users", and the policy classifies below it correctly.
    @Test func rootContextPathsAreRootAware() {
        let rootIdentity = FolderIdentity(
            key: FolderKey(volume: "boot", path: ""), url: URL(fileURLWithPath: "/"), inode: 2, volumeRootPath: "/",
            supportsPersistentIDs: true)
        let entry = FileEntry(url: URL(fileURLWithPath: "/").appendingPathComponent("Users"), values: nil)
        let request = SizeRequest(entry: entry, context: rootIdentity, isNetwork: false)
        #expect(request.path == "/Users")
        #expect(FolderPath.child("/", "Users") == "/Users")
        let policy = PrivacyPolicy(
            locations: ProtectedLocations(home: "/Users/someone"), context: "/", grantedRoots: [])
        #expect(policy.decision(forFolder: "/Users") == .enter)
        #expect(policy.decision(forFolder: "/Users/someone/dev") == .enter)
        guard case .skip(let documents) = policy.decision(forFolder: "/Users/someone/Documents"),
            case .skip(let library) = policy.decision(forFolder: "/Users/someone/Library")
        else {
            Issue.record("protected places entered")
            return
        }
        #expect(documents.kind == .prompting)
        #expect(library.kind == .guarded)
    }

    /// Opt-in (`MX_VOLUME_TESTS=1`, `MX_VOLUME_DIR`, `MX_FAT_IMAGE`): a FAT image mounted inside
    /// the tree is neither counted nor entered, and is not an exclusion.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
    func mountPointsAreNotCrossed() throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = try #require(environment["MX_VOLUME_DIR"])
        let image = try #require(environment["MX_FAT_IMAGE"])
        let base = URL(fileURLWithPath: directory).appendingPathComponent("walk-\(UUID().uuidString)")
        let mountPoint = base.appendingPathComponent("src/fat")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("src/a"), withIntermediateDirectories: true)
        try Data(count: 50).write(to: base.appendingPathComponent("src/a/f"))
        defer { try? FileManager.default.removeItem(at: base) }
        let copy = base.appendingPathComponent("fat.dmg")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, copy.path]) == 0)
        defer { _ = hdiutil(["detach", mountPoint.path, "-force"]) }
        try FileManager.default.createDirectory(at: mountPoint.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data(count: 5000).write(to: mountPoint.appendingPathComponent("inner/big"))

        let source = try #require(FolderIdentity.canonicalPath(of: base.appendingPathComponent("src")))
        let trace = WalkTrace()
        var job = WalkJob(
            root: source,
            policy: PrivacyPolicy(locations: ProtectedLocations(home: root + "/home"), context: source, grantedRoots: []))
        job.trace = trace
        let total = try #require(size(BulkWalker().walk(job)))
        #expect(total.logical == 50)
        #expect(total.folders == 1)
        #expect(total.exclusions.isEmpty)
        #expect(trace.paths == [source, source + "/a"])
    }

    @Test func networkWalkStopsAtItsCap() throws {
        try scratch.makeFolder("t")
        for index in 0..<20 { FileManager.default.createFile(atPath: root + "/t/f\(index)", contents: nil) }
        let outcome = walk("t") {
            $0.isNetwork = true
            $0.networkMaxEntries = 5
        }
        #expect(outcome == .tooLarge)
        // The same tree on a local volume has no cap.
        #expect(size(walk("t") { $0.networkMaxEntries = 5 })?.files == 20)
    }
}

/// What a walk never opens: protected places and `~/Library` until the user opened them in this
/// session, other apps' data ever. All under a fake home in the scratch folder.
@Suite("Size privacy")
@MainActor struct SizePrivacyTests {
    let h: SizeHarness

    init() throws {
        h = try SizeHarness(realWalker: true)
        for folder in [
            "home/Desktop/a", "home/Documents/b", "home/Library/Containers/c/d", "home/Library/Group Containers/g/h",
            "home/Library/Mobile Documents/m/n", "home/Library/Mail/x", "home/Library/Caches/k", "home/dev/e",
        ] {
            try h.scratch.makeFolder(folder)
            try h.scratch.makeFile(folder + "/f", bytes: 10)
        }
    }

    private func opened(under relative: String) -> [String] { h.trace.paths(under: h.path(relative)) }

    @Test func walkOfHomeOpensNothingProtectedOrInLibrary() async throws {
        let home = try h.observe("home")
        await h.settle()
        let size = try #require(home.state.size)
        #expect(home.state.isStale == false)
        #expect(size.exclusions.skippedRoots == [h.home + "/Desktop", h.home + "/Documents", h.home + "/Library"])
        #expect(size.logical == 10)
        #expect(opened(under: "home/Desktop").isEmpty)
        #expect(opened(under: "home/Documents").isEmpty)
        #expect(opened(under: "home/Library").isEmpty)
        #expect(opened(under: "home/dev") == [h.home + "/dev", h.home + "/dev/e"])
    }

    @Test func libraryIsEnteredAfterItsListing() async throws {
        let before = try h.observe("home/Library", context: "home")
        guard case .unavailable(.notGranted(let root)) = before.state else {
            Issue.record("Library not refused: \(before.state)")
            return
        }
        #expect(root.kind == .guarded)
        before.cancelNow()
        #expect(opened(under: "home/Library").isEmpty)

        h.grants.recordListing(of: h.home + "/Library", error: nil)
        let library = try h.observe("home/Library", context: "home")
        await h.settle()
        let size = try #require(library.state.size)
        #expect(opened(under: "home/Library/Caches/k") == [h.home + "/Library/Caches/k"])
        // The container folders are other apps' data as a whole, each container too.
        #expect(opened(under: "home/Library/Containers").isEmpty)
        #expect(opened(under: "home/Library/Group Containers").isEmpty)
        #expect(opened(under: "home/Library/Mobile Documents").isEmpty)
        #expect(opened(under: "home/Library/Mail").isEmpty)
        #expect(
            size.exclusions.skippedRoots == [
                h.home + "/Library/Containers", h.home + "/Library/Group Containers", h.home + "/Library/Mail",
                h.home + "/Library/Mobile Documents",
            ])
        #expect(size.logical == 10)
    }

    @Test func grantedRootIsEnteredAfterItsListing() async throws {
        let first = try h.observe("home")
        await h.settle()
        #expect(opened(under: "home/Documents").isEmpty)
        first.cancelNow()

        h.grants.recordListing(of: h.home + "/Documents", error: nil)
        let again = try h.observe("home")
        // The cached total left out a place the user has opened since: out of date.
        #expect(again.state.isStale)
        // Due at once, after the history since it was computed has been replayed.
        await h.startStream()
        await h.advance(0)
        #expect(opened(under: "home/Documents") == [h.home + "/Documents", h.home + "/Documents/b"])
        #expect(again.state.isStale == false)
        #expect(again.state.size?.exclusions.skippedRoots == [h.home + "/Desktop", h.home + "/Library"])
    }

    /// A grant that arrives while rows are shown (a window opened Library meanwhile) decides
    /// them again at once: nothing waits for them to be observed anew.
    @Test func grantDecidesObservedRowsAgain() async throws {
        let home = try h.observe("home")
        let library = try h.observe("home/Library", context: "home")
        await h.settle()
        guard case .unavailable(.notGranted) = library.state else {
            Issue.record("Library not refused: \(library.state)")
            return
        }
        #expect(home.state.size?.logical == 10)
        #expect(opened(under: "home/Library").isEmpty)

        h.grants.recordListing(of: h.home + "/Library", error: nil)
        // The total of home left Library out: stale, and due at once.
        #expect(home.state.isStale)
        await h.settle()
        #expect(library.state.size?.logical == 10)
        await h.startStream()
        await h.advance(0)
        #expect(home.state.isStale == false)
        #expect(home.state.size?.logical == 20)
        #expect(home.state.size?.exclusions.skippedRoots.contains(h.home + "/Library") == false)
        #expect(home.state.size?.exclusions.skippedRoots.contains(h.home + "/Library/Mail") == true)
        #expect(opened(under: "home/Library/Caches/k").isEmpty == false)
        #expect(opened(under: "home/Library/Containers").isEmpty)
        #expect(opened(under: "home/Library/Mail").isEmpty)
    }

    /// A cached total that left out a place the user has opened since is not composed: the
    /// walk goes in, so the place is counted (D15, Q8). Library's total, computed while iCloud
    /// Drive was not opened, left it out; once it is opened, home's walk enters Library
    /// instead of using that total. (The verifier's case, one level down: `top` composing
    /// home's total that left out Library.)
    @Test func totalThatLeftOutAnOpenedPlaceIsNotComposed() async throws {
        h.grants.recordListing(of: h.home + "/Library", error: nil)
        let library = try h.observe("home/Library", context: "home")
        await h.settle()
        #expect(library.state.size?.exclusions.skippedRoots.contains(h.home + "/Library/Mobile Documents") == true)
        library.cancelNow()
        #expect(opened(under: "home/Library/Caches/k").count == 1)

        h.grants.recordListing(of: h.home + "/Library/Mobile Documents", error: nil)
        let home = try h.observe("home")
        await h.settle()
        let size = try #require(home.state.size)
        // dev, Library/Caches and iCloud Drive: 10 bytes each.
        #expect(size.logical == 30)
        #expect(!size.exclusions.skippedRoots.contains(h.home + "/Library/Mobile Documents"))
        // Library entered again (Caches/k a second time), iCloud Drive for the first time.
        #expect(opened(under: "home/Library/Caches/k").count == 2)
        #expect(opened(under: "home/Library/Mobile Documents/m/n") == [h.home + "/Library/Mobile Documents/m/n"])
        #expect(opened(under: "home/Library/Containers").isEmpty)
    }

    @Test func contextInsideRootEntersIt() async throws {
        let inside = try h.observe("home/Documents/b", context: "home/Documents")
        let caches = try h.observe("home/Library/Caches/k", context: "home/Library/Caches")
        await h.settle()
        #expect(inside.state.size?.logical == 10)
        #expect(caches.state.size?.logical == 10)
        #expect(opened(under: "home/Documents") == [h.home + "/Documents/b"])
        #expect(opened(under: "home/Library") == [h.home + "/Library/Caches/k"])
    }

    @Test func containerRowsAreNeverWalked() async throws {
        h.grants.recordListing(of: h.home + "/Library", error: nil)
        let container = try h.observe("home/Library/Containers/c", context: "home/Library/Containers")
        let mail = try h.observe("home/Library/Mail", context: "home/Library")
        await h.settle()
        guard case .unavailable(.protectedData(let root)) = container.state,
            case .unavailable(.protectedData) = mail.state
        else {
            Issue.record("walked: \(container.state) \(mail.state)")
            return
        }
        #expect(root.kind == .appData)
        #expect(h.trace.paths.isEmpty)
    }
}

/// The SQLite size cache: eviction, and what happens when the file cannot be used.
@Suite("Size cache")
@MainActor struct SizeCacheTests {
    private func row(_ path: String, role: CachedSize.Role = .shown, lastUsed: Double) -> CachedSize {
        CachedSize(
            path: path, fileID: nil, size: FolderSize(logical: 1, files: 1), eventID: 1, computed: lastUsed,
            lastUsed: lastUsed, role: role)
    }

    @Test func evictionKeepsCheckpointsOfCachedRows() {
        let cache = MemorySizeCache()
        cache.save(
            volume: "v",
            rows: [
                row("/v/a", lastUsed: 5), row("/v/a/big", role: .checkpoint, lastUsed: 0), row("/v/b", lastUsed: 1),
                row("/v/c", lastUsed: 2),
            ])
        cache.evict(keepingAtMost: 3, keep: [])
        // The oldest row goes; the even older checkpoint stays while its row is cached.
        #expect(Set(cache.paths(volume: "v")) == ["/v/a", "/v/a/big", "/v/c"])

        // A row's checkpoints go with it when nothing else needs them; observed rows stay.
        cache.evict(keepingAtMost: 1, keep: ["/v/c"])
        #expect(cache.paths(volume: "v") == ["/v/c"])
    }

    /// Recording how far a subtree was watched raises only the rows checked through the start
    /// of that watch or later: an older row (a gap the watch never saw) keeps its ID, and the
    /// composable snapshot carries each row's checked ID.
    @Test func setCheckedLeavesRowsCheckedBeforeTheWatch() {
        let cache = MemorySizeCache()
        cache.save(
            volume: "v",
            rows: [
                CachedSize(path: "/v/a", fileID: nil, size: FolderSize(logical: 1), eventID: 500),
                CachedSize(path: "/v/a/old", fileID: nil, size: FolderSize(logical: 1), eventID: 100),
                CachedSize(path: "/v/a/new", fileID: nil, size: FolderSize(logical: 1), eventID: 600),
                CachedSize(path: "/v/b", fileID: nil, size: FolderSize(logical: 1), eventID: 500),
            ])
        cache.setChecked(volume: "v", at: "/v/a", through: 900, watchedFrom: 400, time: 0)
        #expect(cache.row(volume: "v", path: "/v/a")?.checkedID == 900)
        #expect(cache.row(volume: "v", path: "/v/a/old")?.checkedID == 100)
        #expect(cache.row(volume: "v", path: "/v/a/new")?.checkedID == 900)
        #expect(cache.row(volume: "v", path: "/v/b")?.checkedID == 500)
        #expect(cache.oldestChecked(volume: "v", under: "/v/a") == 100)
        let composable = cache.composable(volume: "v", under: "/v/a")
        #expect(composable["/v/a/old"]?.checkedThrough == 100)
        #expect(composable["/v/a/new"]?.checkedThrough == 900)
    }

    @Test func evictionDropsOrphanCheckpointsFirst() {
        let cache = MemorySizeCache()
        cache.save(
            volume: "v",
            rows: [row("/v/a", lastUsed: 0), row("/v/x/big", role: .checkpoint, lastUsed: 9), row("/v/b", lastUsed: 1)])
        cache.evict(keepingAtMost: 2, keep: [])
        #expect(Set(cache.paths(volume: "v")) == ["/v/a", "/v/b"])
    }

    /// A walk of an ancestor saves a row that was shown as a checkpoint: the values are new,
    /// but it stays a shown row (role, walk time, last use), so eviction still ranks it as one.
    /// A shown row saved over a checkpoint makes it shown and used now.
    @Test func checkpointSavedOverAShownRowKeepsItShown() {
        let cache = MemorySizeCache()
        cache.save(
            volume: "v",
            rows: [
                CachedSize(
                    path: "/v/a", fileID: 1, size: FolderSize(logical: 1, files: 1), eventID: 10, computed: 5,
                    walkMilliseconds: 300, lastUsed: 5),
                CachedSize(
                    path: "/v/b", fileID: nil, size: FolderSize(logical: 1, files: 1000), eventID: 10, computed: 5,
                    lastUsed: 5, role: .checkpoint),
            ])
        cache.save(
            volume: "v",
            rows: [
                CachedSize(
                    path: "/v/a", fileID: 2, size: FolderSize(logical: 2, files: 1000), eventID: 20, checkedID: 25,
                    computed: 50, lastUsed: 50, role: .checkpoint, dirty: true),
                CachedSize(
                    path: "/v/b", fileID: nil, size: FolderSize(logical: 3, files: 1000), eventID: 20, computed: 50,
                    walkMilliseconds: 40, lastUsed: 50),
            ])
        let a = cache.row(volume: "v", path: "/v/a")
        #expect(a?.role == .shown)
        #expect(a?.lastUsed == 5)
        #expect(a?.walkMilliseconds == 300)
        #expect(a?.fileID == 2)
        #expect(a?.size == FolderSize(logical: 2, files: 1000))
        #expect(a?.eventID == 20)
        #expect(a?.checkedID == 25)
        #expect(a?.computed == 50)
        #expect(a?.dirty == true)
        let b = cache.row(volume: "v", path: "/v/b")
        #expect(b?.role == .shown)
        #expect(b?.lastUsed == 50)
        #expect(b?.walkMilliseconds == 40)
        #expect(b?.size.logical == 3)
    }

    /// The case that matters: `t` was computed after `t/a`, which became its checkpoint. When
    /// `t` is evicted, `t/a` stays, as the shown row it is, instead of going with `t` as an
    /// orphan checkpoint.
    @Test func shownRowSavedAsACheckpointOutlivesItsAncestor() {
        let cache = MemorySizeCache()
        cache.save(volume: "v", rows: [row("/v/t/a", lastUsed: 5), row("/v/b", lastUsed: 3)])
        cache.save(volume: "v", rows: [row("/v/t", lastUsed: 1), row("/v/t/a", role: .checkpoint, lastUsed: 1)])
        cache.evict(keepingAtMost: 2, keep: [])
        #expect(Set(cache.paths(volume: "v")) == ["/v/t/a", "/v/b"])
    }

    @Test func cacheBusyAtOpenFallsBackToMemory() throws {
        let scratch = try Scratch()
        let url = scratch.root.appendingPathComponent(SQLiteSizeCache.fileName)
        do {
            let first = SQLiteSizeCache.open(in: scratch.root)
            #expect(first.fileURL == url)
            first.save(volume: "v", rows: [row("/v/a", lastUsed: 1)])
        }
        // Another process holds the file exclusively.
        var other: OpaquePointer?
        try #require(sqlite3_open_v2(url.path, &other, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close_v2(other) }
        try #require(
            sqlite3_exec(other, "PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; DELETE FROM volumes;", nil, nil, nil)
                == SQLITE_OK)
        let busy = SQLiteSizeCache.open(in: scratch.root)
        #expect(busy.fileURL == nil)
        busy.save(volume: "v", rows: [row("/v/b", lastUsed: 1)])
        #expect(busy.rowCount == 1)
        // The file is left alone: unlinking a database in use corrupts it.
        #expect(FileManager.default.fileExists(atPath: url.path))
        sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
    }

    @Test func corruptCacheIsRecreated() throws {
        let scratch = try Scratch()
        let url = scratch.root.appendingPathComponent(SQLiteSizeCache.fileName)
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: url)
        let cache = SQLiteSizeCache.open(in: scratch.root)
        #expect(cache.fileURL == url)
        #expect(cache.rowCount == 0)
        cache.save(volume: "v", rows: [row("/v/a", lastUsed: 1)])
        #expect(cache.row(volume: "v", path: "/v/a") != nil)
    }
}

/// FSEvents and DiskArbitration for real (scratch folders, an opt-in FAT image).
@Suite("Size integration")
@MainActor struct SizeIntegrationTests {
    @Test func fseventsFeedDeliversHistoryAndLive() async throws {
        let scratch = try Scratch()
        let folder = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("w")))
        let feed = FSEventsChangeFeed(latency: 0.1)
        var received: [ChangeEvent] = []
        feed.onEvents = { _, events in received += events }
        defer { feed.watch(volume: "boot", paths: [], exclusions: [], since: nil) }
        let before = feed.currentEventID
        #expect(feed.watch(volume: "boot", paths: [folder], exclusions: [], since: nil))
        try await Task.sleep(for: .milliseconds(300))
        try scratch.makeFile("w/f", bytes: 1)
        #expect(await eventually(within: 3) { received.contains { $0.path == folder } })
        let live = try #require(received.first { $0.path == folder })
        #expect(live.id > before)

        // A stream from before the write replays it, then says the replay is complete.
        received = []
        #expect(feed.watch(volume: "boot", paths: [folder], exclusions: [], since: before))
        #expect(await eventually(within: 3) { received.contains { $0.flags.contains(.historyDone) } })
        #expect(received.contains { $0.path == folder && $0.id >= live.id })
        #expect(received.last?.flags.contains(.historyDone) == true)
    }

    /// Opt-in (`MX_VOLUME_TESTS=1`): `hdiutil detach` (not forced) succeeds while a slow walk
    /// runs on the volume: the guard stops the walk before the unmount.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
    func ejectGuardCancelsWalk() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = try #require(environment["MX_VOLUME_DIR"])
        let image = try #require(environment["MX_FAT_IMAGE"])
        let base = URL(fileURLWithPath: directory).appendingPathComponent("eject-\(UUID().uuidString)")
        let mountPoint = base.appendingPathComponent("fat")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let copy = base.appendingPathComponent("fat.dmg")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, copy.path]) == 0)
        var mounted = true
        defer { if mounted { _ = hdiutil(["detach", mountPoint.path, "-force"]) } }
        // In a folder, not at the root: on a FAT16 image mounted under a "/Users/" path (fseventsd
        // keeps a history there, as for a stick), the 44th folder made at the root read back as a
        // regular file and nothing could be made in it ("Not a directory"), while 379 of the
        // root's 512 slots were never used. Inside a folder all 100 were made [follow fix pass,
        // `mxspike-fat16root.py`].
        for index in 0..<100 {
            try FileManager.default.createDirectory(
                at: mountPoint.appendingPathComponent("w/d\(index)/e"), withIntermediateDirectories: true)
        }
        let mountPath = try #require(FolderIdentity.canonicalPath(of: mountPoint))
        let guardian = DiskArbitrationEjectGuard()
        let gone = Locked<[String]>([])
        guardian.setVolumeGoneHandler { path in gone.withLock { $0.append(path) } }

        // A walk slowed to 20 ms per listing (about 4 s in all), registered as the service does.
        var walker = BulkWalker()
        walker.hooks = BulkWalker.Hooks(didRead: { _ in usleep(20_000) })
        var job = WalkJob(
            root: mountPath,
            policy: PrivacyPolicy(
                locations: ProtectedLocations(home: directory + "/home"), context: mountPath, grantedRoots: []))
        let cancel = CancelFlag()
        job.cancel = cancel
        let finished = Locked<WalkOutcome?>(nil)
        let started = Date()
        DispatchQueue.global(qos: .utility).async { [walker, job] in
            let token = WalkRegistry.shared.enter(path: job.root, cancel: job.cancel)
            let outcome = walker.walk(job)
            WalkRegistry.shared.leave(token)
            finished.withLock { $0 = outcome }
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(finished.value == nil)
        let status = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: hdiutil(["detach", mountPoint.path])) }
        }
        #expect(status == 0)
        if status == 0 { mounted = false }
        #expect(cancel.isSet)
        #expect(await eventually { finished.value != nil })
        switch finished.value {
        case .cancelled?, .volumeGone?: break
        case let other: Issue.record("walk not stopped: \(String(describing: other))")
        }
        #expect(Date().timeIntervalSince(started) < 3.5)
        #expect(gone.value.contains(mountPath))
        withExtendedLifetime(guardian) {}
    }
}
