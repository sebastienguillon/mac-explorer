import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// Tests `BulkWalker` on real scratch trees: resource forks, HFS compression, sparse files,
/// APFS clones, symlinks, hard links, unreadable folders, depth cap, cancellation, network caps,
/// and privacy exclusions.
@Suite("Size walker")
struct SizeWalkerTests {
    let scratch: Scratch
    let root: String

    init() throws {
        scratch = try Scratch()
        root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
    }

    private func policy(for relative: String, granted: Set<String> = []) -> PrivacyPolicy {
        let path = root + "/" + relative
        return PrivacyPolicy(locations: ProtectedLocations(home: root + "/home"), context: path, grantedRoots: granted)
    }

    private func walk(
        _ relative: String,
        cancel: CancelFlag = CancelFlag(),
        limits: BulkWalker.Limits = .local,
        trace: WalkTrace? = nil,
        granted: Set<String> = []
    ) -> WalkOutcome {
        let path = root + "/" + relative
        return BulkWalker.walk(root: path, policy: policy(for: relative, granted: granted), cancel: cancel, limits: limits, trace: trace)
    }

    private func size(_ outcome: WalkOutcome) -> FolderSize? {
        if case .completed(let size, _) = outcome { return size }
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
        let binPolicy = PrivacyPolicy(locations: ProtectedLocations(home: root + "/home"), context: "/bin", grantedRoots: [])
        let outcome = BulkWalker.walk(root: "/bin", policy: binPolicy, cancel: CancelFlag())
        #expect(size(outcome)?.logical == expected)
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
        let outcome = walk("t", trace: trace)
        #expect(size(outcome)?.logical == 10_000_001 + 4096 + 4096 + Int64("/Applications".utf8.count))
        #expect(size(outcome)?.files == 4)
        #expect(trace.paths == [root + "/t"])
    }

    @Test func hardLinksCountEach() throws {
        try write("t/f", bytes: 1000)
        #expect(link(root + "/t/f", root + "/t/g") == 0)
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

    @Test func preCancelledWalkReturnsCancelledImmediately() throws {
        try write("t/f", bytes: 10)
        let cancel = CancelFlag()
        cancel.set()
        #expect(walk("t", cancel: cancel) == .cancelled)
    }

    @Test func deepTreeDoesNotOverflowTheStack() async throws {
        let deep = Array(repeating: "d", count: 300).joined(separator: "/")
        try scratch.makeFolder("t/" + deep)
        let trace = WalkTrace()
        let path = root + "/t"
        let pol = policy(for: "t")
        let outcome = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: BulkWalker.walk(root: path, policy: pol, cancel: CancelFlag(), trace: trace))
            }
        }
        let total = try #require(size(outcome))
        #expect(trace.paths.count == 257)
        #expect(total.exclusions.entryErrors == 1)
    }

    @Test func networkWalkStopsAtEntryCap() throws {
        try scratch.makeFolder("t")
        for index in 0..<20 { FileManager.default.createFile(atPath: root + "/t/f\(index)", contents: nil) }
        let limited = BulkWalker.Limits(maxEntries: 5, maxSeconds: nil)
        #expect(walk("t", limits: limited) == .unavailable(.tooLarge))
        #expect(size(walk("t", limits: .local))?.files == 20)
    }

    @Test func returnsActualRootFileID() throws {
        try write("t/file", bytes: 123)
        var info = stat()
        try #require(lstat(root + "/t", &info) == 0)
        guard case .completed(let total, let walkedFileID) = walk("t") else {
            Issue.record("Expected completed walk")
            return
        }
        #expect(total.logical == 123)
        #expect(walkedFileID == UInt64(info.st_ino))
    }

    @Test func privacyPolicyProtectsRootAndAppDataFolders() {
        let locations = ProtectedLocations(home: "/Users/someone")
        let rootPolicy = PrivacyPolicy(locations: locations, context: "/", grantedRoots: [])
        #expect(rootPolicy.decision(forFolder: "/Users") == .enter)
        #expect(rootPolicy.decision(forFolder: "/Users/someone/dev") == .enter)

        guard case .skip(let documents) = rootPolicy.decision(forFolder: "/Users/someone/Documents"),
            case .skip(let library) = rootPolicy.decision(forFolder: "/Users/someone/Library")
        else {
            Issue.record("Protected places were entered")
            return
        }
        #expect(documents.kind == .prompting)
        #expect(library.kind == .guarded)

        // Opening ~/Library still must NOT enter per-app data or FDA roots.
        let libPolicy = PrivacyPolicy(
            locations: locations, context: "/Users/someone/Library", grantedRoots: ["/Users/someone/Library"])
        for protected in [
            "/Users/someone/Library/Application Support",
            "/Users/someone/Library/Caches",
            "/Users/someone/Library/Preferences",
            "/Users/someone/Library/Containers",
            "/Users/someone/Library/Group Containers",
            "/Users/someone/Library/Mail",
            "/Users/someone/Library/Weather",
            "/Users/someone/Library/ScreenTime",
        ] {
            guard case .skip(let root) = libPolicy.decision(forFolder: protected) else {
                Issue.record("Protected Library folder was entered: \(protected)")
                continue
            }
            #expect(root.kind == .appData || root.kind == .silent)
        }
    }
}
