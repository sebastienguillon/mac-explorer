import Darwin
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import MacExplorer

/// Final re-check, RC4-2: checks that no test caught. Each test but the one marked a guard fails
/// with its mutation of the final fix pass (`follow/fix4/mut/mutations4.py`) applied alone, and
/// passes without it.
@Suite("Checks no test caught (final re-check)")
@MainActor
struct FinalCheckGapTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// Runs `query` on the settings file; the rows it returns, as text ("NULL" for none).
    @discardableResult
    private func sql(_ query: String) throws -> [[String]] {
        var connection: OpaquePointer?
        try #require(sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &connection) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 5000)
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            try #require(code == SQLITE_ROW)
            rows.append((0..<sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "NULL"
            })
        }
        return rows
    }

    /// The mark, and whether the gone folder's bound and inode are gone, of the row at `key`.
    private func markAndGone(_ key: String) throws -> [[String]] {
        try sql("SELECT made_for, made_for_gone IS NULL, made_for_gone_inode IS NULL FROM folder_views WHERE path = '\(key)'")
    }

    /// r/P/a (11), deleted, which a window sees; told with `mount` and when it was last seen.
    private func deleteA(
        _ store: FolderSettingsStore, _ lite: FeedRigLite, mount: String? = nil, seenThereAt: Double? = nil
    ) throws -> FolderIdentity {
        let a = try lite.found("r/P/a")
        store.update(a) { $0.textSize = 11 }
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: mount ?? a.volumeRootPath,
                seenThereAt: seenThereAt ?? Date().timeIntervalSince1970, deleted: true, birth: a.birth)
        ])
        return a
    }

    /// Q09: a folder renamed onto P/a, then away again, does not explain what stands at P/a/sub
    /// now: it left without it. Still there, it does.
    @Test func aFolderThatArrivedAboveAndLeftAgainExplainsNothingBelowIt() {
        let came = renamed(9, "r/Q/n", "r/P/a", id: 10)
        let left = FeedBuffer.renames(came + renamed(9, "r/P/a", "r/Z", id: 12), removed: [])
        #expect(!FeedBuffer.arrivedAbove("r/P/a/sub", rowWasAt: [], renames: left))
        #expect(FeedBuffer.arrivedAbove("r/P/a/sub", rowWasAt: [], renames: FeedBuffer.renames(came, removed: [])))
    }

    /// Q19: no feed. A window saw a deleted, then its parent P renamed P2, where a folder gone
    /// unseen had left a row at P2/a: a's row replaces it, with its bound. x, born 3 s before the
    /// window last saw a, moved onto P2/a, is refused.
    @Test func aGoneFoldersRowMovedOntoAnotherRowKeepsItsBound() async throws {
        try scratch.makeFolder("r/P2/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        store.update(try lite.found("r/P2/a")) { $0.textSize = 14 }
        try FileManager.default.removeItem(at: scratch.url("r/P2"))
        try scratch.makeFolder("r/Q/x")
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a")
        let a = try lite.found("r/P/a")
        store.update(a) { $0.textSize = 11 }
        let seen = try lite.stamp("r/Q/x").birth + 3
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: seen, deleted: true, birth: a.birth)
        ])
        let p = try lite.found("r/P")
        try scratch.move("r/P", to: "r/P2")
        store.foldersMoved([(p, try lite.found("r/P2"))])
        try scratch.move("r/Q/x", to: "r/P2/a")
        #expect(store.overrides(for: try lite.found("r/P2/a")).textSize == nil)
    }

    /// Q22: the windows are told of a gone folder's row the feed marks taken: one showing that
    /// folder's key gives its folder the defaults.
    @Test func aRowTheFeedMarksTakenIsToldToTheWindows() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let stamp = try rig.stamp("r/P/a")
        let key = try rig.key("r/P/a")
        try rig.insert("r/P/a", textSize: 11, mark: nil, birth: stamp.birth - 100)
        let id = try #require(Int64(try rig.sql("SELECT id FROM folder_views WHERE path = '\(key)'")[0][0]))
        let keys = Keys()
        let observer = NotificationCenter.default.addObserver(
            forName: FolderSettingsStore.didChangeNotification, object: rig.store, queue: nil
        ) { notification in
            keys.add((notification.userInfo?[FolderSettingsStore.keyUserInfoKey] as? FolderKey)?.path ?? "*")
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        #expect(rig.store.markGoneRowsTaken(on: rig.volume, [(id: id, key: key, birth: stamp.birth - 100)]) == 1)
        #expect(keys.all == [key])
    }

    /// Q27: B renamed C by another process, whose rename fseventsd hands over late (at the
    /// stream's second flush), then A renamed B, which a window tells: B's row is displaced (rule
    /// W2). The quit waits for the feed to hear B's rename and place B's row at C.
    @Test func aQuitWaitsForARowWhoseFoldersRenameComesLate() async throws {
        try scratch.makeFolder("r/A")
        try scratch.makeFolder("r/B")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/A")) { $0.textSize = 11 }
        rig.store.update(try rig.listed("r/B")) { $0.textSize = 12 }
        let a = try rig.listed("r/A")
        let b = try rig.inode("r/B")
        let oldB = try rig.key("r/B")
        try rig.rename("r/B", "r/C", told: false)
        rig.source.renameHeldBack(b, oldB, try rig.key("r/C"), later: 2)
        try rig.rename("r/A", "r/B")
        rig.store.foldersMoved([(a, try rig.listed("r/B"))])
        try #require(!rig.store.displacedRows(on: rig.volume).isEmpty)
        await rig.feeds.finish(within: 3)
        let rows = try rig.rows()
        #expect(rows["r/C"]?.textSize == 12)
        #expect(rows["r/B"]?.textSize == 11)
        #expect(rig.store.displacedRows(on: rig.volume).isEmpty)
    }

    /// Q29: a gone folder's row found at another spelling of a folder's key (`legacyRow`), with
    /// the folder's birth (two folders made in one FAT tick have one): given only when its gone
    /// inode is the folder's too.
    @Test(arguments: [0 as UInt64, 1])
    func aGoneFoldersRowAtAnotherSpellingNeedsItsInode(shift: UInt64) throws {
        let mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        let decomposed = "Cafe\u{301}"
        try #require(mkdir(mount + "/t", 0o755) == 0)
        try #require(mkdir(mount + "/t/" + decomposed, 0o755) == 0)
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let folder = try #require(
            FolderIdentity.resolve(URL(fileURLWithPath: mount + "/t/" + decomposed, isDirectory: true), keyedByPath: true))
        try #require(folder.keyedByListing && folder.madeFor != nil)
        let birth = try #require(folder.birth)
        let other = folder.key.path.precomposedStringWithCanonicalMapping
        try #require(other.utf8.count != folder.key.path.utf8.count, "the key is not spelled decomposed")
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth, made_for_offset,
                made_for_gone, made_for_gone_inode)
            VALUES ('\(folder.key.volume)', NULL, '\(other)', '{"textSize":15}', 1, NULL, \(birth),
                \(FolderIdentity.utcOffsetNow()), \(birth - 1000), \(Int64(folder.inode + shift)))
            """)
        store.discardCache()
        // Another folder (another inode, one birth): refused. The gone folder itself: given.
        #expect(store.overrides(for: folder).textSize == (shift == 0 ? 15 : nil))
    }

    // MARK: A row that gets a mark loses the gone folder's bound and inode

    // A schema 7 build (this round's only) that sees the row's folder go clears its mark and
    // writes a bound, but not the inode, which it does not know: a stale one left on the row
    // would refuse that folder its own row when it is put back (section 11, rows of schema 7
    // and 8 builds mixed).

    /// Q32: rule B4. The gone folder's row given to a folder made there again gets its mark,
    /// without the bound and inode.
    @Test func aGoneFoldersRowGivenToAFolderMadeThereAgainLosesTheBoundAndInode() async throws {
        try scratch.makeFolder("r/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        let a = try deleteA(store, lite)
        try await Task.sleep(for: .milliseconds(20))
        try scratch.makeFolder("r/P/a")
        let again = try lite.found("r/P/a")
        try #require(again.inode != a.inode)
        #expect(store.overrides(for: again).textSize == 11)
        #expect(try markAndGone(a.key.path) == [[String(Int64(again.inode)), "1", "1"]])
    }

    /// Rule B18, a guard (mutation Q33 changes a conflict clause that never runs: the plan clears
    /// each target before it writes, and drops a move whose target holds another row). The feed
    /// moves a folder's row onto a gone folder's key, where the plan just marked the gone row
    /// taken: the row it writes there has no bound and no inode.
    @Test func aRowTheFeedMovesOntoAGoneFoldersKeyHasNoBoundAndNoInode() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/Q/n")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try rig.listed("r/P/a")
        rig.store.update(a) { $0.textSize = 11 }
        rig.store.update(try rig.listed("r/Q/n")) { $0.textSize = 13 }
        let n = try rig.inode("r/Q/n")
        let born = try rig.stamp("r/P/a").birth
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        rig.source.removed(a.inode, try rig.key("r/P/a"))
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: Date().timeIntervalSince1970,
                deleted: true, birth: born)
        ])
        try rig.rename("r/Q/n", "r/P/a")
        await rig.settle()
        #expect(try rig.rows()["r/P/a"]?.textSize == 13)
        #expect(try markAndGone(try rig.key("r/P/a")) == [[String(Int64(n)), "1", "1"]])
    }

    /// Q35: rule B6. A folder refused the gone folder's row (born before the window last saw that
    /// one) gets view options of its own: its row, written over the gone one, has no bound and no
    /// inode.
    @Test func aRowWrittenOverAGoneFoldersRowHasNoBoundAndNoInode() async throws {
        try scratch.makeFolder("r/Q/x")
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        let a = try deleteA(store, lite, seenThereAt: try lite.stamp("r/Q/x").birth + 3)
        try scratch.move("r/Q/x", to: "r/P/a")
        let x = try lite.found("r/P/a")
        #expect(store.overrides(for: x).textSize == nil)
        store.update(x) { $0.textSize = 13 }
        #expect(try markAndGone(a.key.path) == [[String(Int64(x.inode)), "1", "1"]])
    }

    /// X15: an inode's entry heard twice at its new place (S, then S again) is one rename, P to
    /// S. Counted as a second rename, S to S, it hid that P's rename carried the gone row from
    /// P/a to S/a (`rowWasAt`), and the folder made again at P/a was taken for one that came
    /// with S.
    @Test func anEntryHeardTwiceAtOnePlaceIsNoRename() {
        let entries = renamed(7, "r/P", "r/S", id: 10) + [FolderEvent(id: 12, path: "r/S", fileID: 7, flags: 0, arrival: 0)]
        let renames = FeedBuffer.renames(entries, removed: [])
        #expect(renames.map { [$0.old?.string ?? "-", $0.new.string] } == [["r/P", "r/S"]])
        #expect(!FeedBuffer.arrivedAbove("r/S/a", rowWasAt: ["r/P/a"], renames: renames))
    }

    // MARK: The feed's answer and the plan (RC4-1, RC4-3)

    private func found(_ rig: FeedRig, _ relative: String) throws -> FolderIdentity {
        var identity = try rig.listed(relative)
        identity.birth = try rig.stamp(relative).birth
        return identity
    }

    /// X02: n renamed once (Q/n0 to Q/n, heard), then moved onto P/a, which fseventsd has not
    /// handed over. Its latest rename is elsewhere: it came to the key by a rename not heard yet.
    /// With no time to wait (a folder older than 10 s, at a key no window saw left in the last
    /// minute), the answer is "by a rename", never "not by a rename".
    @Test func aFolderWhoseLatestRenameIsElsewhereArrivedByARenameWithNoTimeToWait() async throws {
        try scratch.makeFolder("r/Q/n0")
        try scratch.makeFolder("r/P")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let n = try rig.inode("r/Q/n0")
        try rig.rename("r/Q/n0", "r/Q/n")
        try scratch.move("r/Q/n", to: "r/P/a")
        #expect(rig.feeds.arrivedByRename(rig.volume, inode: n, at: try rig.key("r/P/a"), waitingUpTo: 0) == true)
    }

    /// X01 and X06: RC4-3 with the parent's rename heard at its new path only (its old path not
    /// handed over). The tree made again at P/a, then P renamed S by a window's move, which
    /// carries the gone rows to S/a and S/a/sub. The tree was made where the rows stood before
    /// (`goneRowWasAt`): the plan leaves the rows, and the window's read gives them at once.
    @Test func aTreeMadeAgainThenItsParentRenamedHeardAtItsNewPathOnlyTakesItsRows() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        for (relative, size) in [("r/P/a", 11), ("r/P/a/sub", 12)] {
            rig.store.update(try found(rig, relative)) { $0.textSize = size }
        }
        let a = try found(rig, "r/P/a")
        let sub = try found(rig, "r/P/a/sub")
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        rig.source.removed(sub.inode, try rig.key("r/P/a/sub"))
        rig.source.removed(a.inode, try rig.key("r/P/a"))
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: Date().timeIntervalSince1970,
                deleted: true, birth: a.birth)
        ])
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a/sub")
        rig.source.made(try rig.inode("r/P/a"), try rig.key("r/P/a"))
        rig.source.made(try rig.inode("r/P/a/sub"), try rig.key("r/P/a/sub"))
        let p = try rig.listed("r/P")
        try scratch.move("r/P", to: "r/S")
        rig.source.renamedLone(p.inode, try rig.key("r/S"))
        rig.store.foldersMoved([(p, try rig.listed("r/S"))])
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/S/a"]?.mark == nil, "the plan leaves a's row")
        #expect(rows["r/S/a/sub"]?.mark == nil, "the plan leaves a/sub's row")
        rig.store.discardCache()
        let before = rig.source.flushes.load(ordering: .relaxed)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == 11)
        #expect(rig.source.flushes.load(ordering: .relaxed) - before == 2, "each answered at the first look")
    }
}
