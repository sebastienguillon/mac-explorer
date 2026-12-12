import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Apply to Subfolders' scan: which folders it gives the source's view options to, and what it
/// never opens. Every tree is in a scratch folder, with a fake home for the protected places.
@Suite("Subfolder scanner")
struct SubfolderScannerTests {
    let scratch: Scratch

    /// The fake home, canonical (/private/var/…), as the scanner's paths are.
    let home: String

    init() throws {
        scratch = try Scratch()
        home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
    }

    private func scan(
        _ relative: String, includeHidden: Bool, granted: Set<String> = []
    ) throws -> (SubfolderScan, FolderIdentity) {
        let source = try scratch.identity(relative)
        let policy = PrivacyPolicy(
            locations: ProtectedLocations(home: home), context: source.path, grantedRoots: granted)
        let scan = try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: includeHidden, policy: policy, cancel: CancelFlag(),
                found: ProgressCounter()))
        return (scan, source)
    }

    private func relativeTargets(_ scan: SubfolderScan, under source: FolderIdentity) -> [String] {
        let prefix = source.key.path + "/"
        return scan.targets.map { String($0.path.dropFirst(prefix.count)) }.sorted()
    }

    /// The fake home: folders the user sees, and what must be left out.
    private func makeTree() throws {
        try scratch.makeFolder("home/a/b")
        try scratch.makeFolder("home/x.app/Contents")  // a package (by its extension)
        try scratch.makeFolder("home/.Trash/t")
        try scratch.makeFolder("home/.hidden/h")
        try scratch.makeFolder("home/flagged")
        try scratch.makeFolder("home/Documents/d")  // privacy-protected (prompting)
        try scratch.makeFolder("home/Library/Containers/c")
        try scratch.makeFolder("home/Library/Caches/k")
        try scratch.makeFolder("elsewhere/e")
        try FileManager.default.createSymbolicLink(atPath: scratch.url("home/link").path, withDestinationPath: scratch.url("elsewhere").path)
        try scratch.makeFolder("home/locked")
        #expect(chmod(scratch.url("home/locked").path, 0) == 0)
        // UF_HIDDEN: hidden as a dot name is.
        #expect(chflags(scratch.url("home/flagged").path, UInt32(UF_HIDDEN)) == 0)
    }

    private func unlock() {
        chmod(scratch.url("home/locked").path, 0o755)
    }

    @Test func subfolderScannerSkips() throws {
        try makeTree()
        defer { unlock() }
        // The source is the fake home itself; its protected places are skipped from outside.
        let (visible, source) = try scan("home", includeHidden: false)
        #expect(relativeTargets(visible, under: source) == ["a", "a/b"])
        #expect(visible.skipped.map(\.path) == [home + "/Documents", home + "/Library"])
        #expect(visible.skipped.map(\.kind) == [.prompting, .guarded])
        #expect(visible.unreadable == 1)  // locked

        let (all, _) = try scan("home", includeHidden: true)
        // Hidden folders only when hidden files are shown; never the Trash.
        #expect(relativeTargets(all, under: source) == [".hidden", ".hidden/h", "a", "a/b", "flagged"])
        #expect(all.unreadable == 1)
    }

    /// Opt-in (`MX_VOLUME_TESTS=1`, with `MX_VOLUME_DIR` a folder under the session's scratch
    /// folder): a FAT image mounted inside the tree is another volume, left out with its contents.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
    func subfolderScannerSkipsAnotherVolume() throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = try #require(environment["MX_VOLUME_DIR"])
        let image = try #require(environment["MX_FAT_IMAGE"])
        let root = URL(fileURLWithPath: directory).appendingPathComponent("scan-\(UUID().uuidString)")
        let mountPoint = root.appendingPathComponent("src/fat")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/a"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = root.appendingPathComponent("fat.dmg")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)
        try hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, copy.path])
        defer { try? hdiutil(["detach", mountPoint.path, "-force"]) }
        try FileManager.default.createDirectory(at: mountPoint.appendingPathComponent("inner"), withIntermediateDirectories: true)

        let source = try #require(FolderIdentity.resolve(root.appendingPathComponent("src")))
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        let scan = try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: true, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
        #expect(scan.targets.map(\.name) == ["a"])
    }

    private func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    /// A protected folder the user opened in this session is entered; `~/Library` is not, even
    /// once opened, while the source is outside it (Apply writes rows, and Library is hidden).
    @Test func scannerUsesSessionGrants() throws {
        try scratch.makeFolder("home/a")
        try scratch.makeFolder("home/Documents/d/e")
        try scratch.makeFolder("home/Library/Fonts/k")
        try scratch.makeFolder("home/Library/Caches/app")
        let grants = PrivacyGrants(locations: ProtectedLocations(home: home))
        grants.recordListing(of: home + "/Documents", error: nil)
        grants.recordListing(of: home + "/Library", error: nil)
        #expect(grants.grantedRoots == [home + "/Documents", home + "/Library"])

        let (scan, source) = try scan("home", includeHidden: false, granted: grants.grantedRoots(ofKind: .prompting))
        #expect(relativeTargets(scan, under: source) == ["Documents", "Documents/d", "Documents/d/e", "a"])
        #expect(scan.skipped.map(\.path) == [home + "/Library"])

        // Inside Library, non-app-data subfolders (Fonts) are scanned, while app-data dirs (Caches) are skipped.
        let (inside, library) = try self.scan("home/Library", includeHidden: false)
        #expect(relativeTargets(inside, under: library) == ["Fonts", "Fonts/k"])
        #expect(inside.skipped.map(\.path) == [home + "/Library/Caches"])

        // A permission error on the root forgets it.
        grants.recordListing(of: home + "/Documents", error: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)))
        #expect(grants.grantedRoots(ofKind: .prompting).isEmpty)
    }

    /// Paths are joined and made volume-relative as strings, the volume root included: in "/"
    /// a folder is "/Users" and "Users", never "//Users" or "/Users".
    @Test func scannerRelativePathsAreRootAware() {
        let users = SubfolderScanner.childPaths(of: "Users", inAbsolute: "/", key: "")
        #expect(users.absolute == "/Users")
        #expect(users.relative == "Users")
        let x = SubfolderScanner.childPaths(of: "x", inAbsolute: users.absolute, key: users.relative)
        #expect(x.absolute == "/Users/x")
        #expect(x.relative == "Users/x")

        let dcim = SubfolderScanner.childPaths(of: "DCIM", inAbsolute: "/Volumes/Card", key: "")
        #expect(dcim.absolute == "/Volumes/Card/DCIM")
        #expect(dcim.relative == "DCIM")
    }

    /// Each target's inode is the folder's own (read from the open folder), its parent's the
    /// parent's, and its name the name on disk.
    @Test func scannerUsesCanonicalInodes() throws {
        try scratch.makeFolder("src/a/b")
        try scratch.makeFolder("src/Été/ﬁn")
        let (scan, source) = try scan("src", includeHidden: false)
        #expect(scan.targets.count == 4)
        for target in scan.targets {
            let absolute = source.absolutePath(forRelative: target.path)
            var info = stat()
            #expect(stat(absolute, &info) == 0)
            #expect(target.inode == UInt64(info.st_ino))
            var parent = stat()
            #expect(stat((absolute as NSString).deletingLastPathComponent, &parent) == 0)
            #expect(target.parentInode == UInt64(parent.st_ino))
            #expect(target.name == (absolute as NSString).lastPathComponent)
            // The same identity the folder gets when a window shows it.
            let identity = try #require(FolderIdentity.resolve(URL(fileURLWithPath: absolute)))
            #expect(identity.inode == target.inode)
            #expect(identity.key.path == target.path)
        }
    }

    /// A source named with a composed "é" (as Windows, Linux or Python write it; `URL` and
    /// `FileManager` decompose names) and a composed subfolder name: every target's path is, byte
    /// for byte, the key the folder gets when a window shows it, on a volume keyed by inode and on
    /// one keyed by path, where rows are found by those bytes. Before the fix the paths began with
    /// the source's decomposed `path` [fatfix round 3, `applynfc.sh`].
    @Test(arguments: [false, true])
    func scannerKeysAreSpelledAsOnDisk(keyedByPath: Bool) throws {
        let base = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("src")))
        for relative in ["P\u{E9}", "P\u{E9}/a", "P\u{E9}/\u{C9}t\u{E9}", "P\u{E9}/\u{C9}t\u{E9}/c"] {
            #expect(Darwin.mkdir(base + "/" + relative, 0o755) == 0)
        }
        let found = try scratch.identity("src/P\u{E9}")
        let source = FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: !keyedByPath)
        #expect(Array(source.key.path.utf8.suffix(3)) == [0x50, 0xC3, 0xA9])  // "Pé", composed
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        let scan = try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
        #expect(scan.targets.count == 3)
        for target in scan.targets {
            let shown = try #require(FolderIdentity.resolve(URL(fileURLWithPath: source.absolutePath(forRelative: target.path))))
            #expect(Array(target.path.utf8) == Array(shown.key.path.utf8), "\(target.path)")
            #expect(Array(target.name.utf8) == Array(FolderPath.lastComponent(of: shown.key.path).utf8))
        }
    }

    @Test func scanCanBeCancelled() throws {
        try scratch.makeFolder("src/a")
        let source = try scratch.identity("src")
        let cancel = CancelFlag()
        cancel.set()
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        #expect(
            SubfolderScanner.scan(
                source: source, includeHidden: false, policy: policy, cancel: cancel, found: ProgressCounter()) == nil)
    }

    /// The scan's threads never download a cloud placeholder: the policy is set for the thread
    /// while it works, then put back (GCD reuses its threads), also when calls nest.
    @Test func walkIOPolicyIsSetThenRestoredPerThread() {
        func materialize() -> Int32 { getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) }
        let before = materialize()
        #expect(before >= 0)
        #expect(WalkIOPolicy.run { materialize() } == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        #expect(materialize() == before)
        let nested = WalkIOPolicy.run {
            WalkIOPolicy.run {}
            return materialize()  // the inner call put back the outer one's value
        }
        #expect(nested == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        #expect(materialize() == before)

        // On Dispatch's threads, as the scanner's workers run.
        let results = Mutex<[(inside: Int32, after: Int32, before: Int32)]>([])
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let before = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            let inside = WalkIOPolicy.run {
                getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            }
            let after = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            results.withLock { $0.append((inside, after, before)) }
        }
        for result in results.withLock({ $0 }) {
            #expect(result.inside == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            #expect(result.after == result.before)
        }
    }
}
