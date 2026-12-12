import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Follow re-check 3: rule B9's gone rows (no mark, the gone folder's birth) still went to
/// folders that were not the gone folder.
/// - Sticks G1: two folders made in one FAT tick have one birth. The one moved onto the other's
///   name, after a window saw the other deleted, was taken for it (FAT32 12 of 12, FAT16 6 of 6,
///   exFAT 5 of 6). The row keeps the gone folder's inode too (schema 8).
/// - Code F1: an older folder moved onto the name while a window showed the gone folder, read
///   before fseventsd handed the rename over, took the row and was marked for it (3 of 3).
/// - Code F2, F3: the subfolders of a folder moved onto the name took the gone subfolders' rows
///   (3 of 3), after a whole second's wait on the main thread when young.
/// - Code F4: the gone folder put back once another folder had held its name lost its row.
/// - Sticks G2: a gone row moved with its parent lost its bound; with no feed, an older folder
///   moved onto its name later took it.
@Suite("Rows of gone folders and the folders that arrive at their keys")
@MainActor
struct GoneRowArrivalTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// The folder at `relative` as a window on a listed volume finds it, with its birth.
    private func found(_ rig: FeedRig, _ relative: String) throws -> FolderIdentity {
        var identity = try rig.listed(relative)
        identity.birth = try rig.stamp(relative).birth
        return identity
    }

    /// r/P/a with text 11, marked for it; a window on it sees it deleted, or put in a Trash
    /// (`trash`), at `seen` (now when nil).
    private func gone(
        _ rig: FeedRig, _ relative: String = "r/P/a", to trash: String? = nil, seen: Double? = nil, told: Double? = nil
    ) throws -> FolderIdentity {
        let a = try found(rig, relative)
        rig.store.update(a) { $0.textSize = 11 }
        #expect(try rig.rows()[relative]?.mark == Int64(a.inode))
        if let trash {
            try rig.rename(relative, trash)
        } else {
            try FileManager.default.removeItem(at: scratch.url(relative))
            rig.source.removed(a.inode, try rig.key(relative))
        }
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: seen ?? Date().timeIntervalSince1970,
                toldAt: told, deleted: trash == nil, birth: a.birth)
        ])
        return a
    }

    // MARK: Sticks G1: one birth, two folders

    /// The window's read: b, born in the same tick as a (here given a's birth), moved onto a's
    /// name, is refused: the feed heard the rename, and b is not a (another inode).
    @Test func aFolderBornWithTheGoneFolderAndMovedOntoItsNameIsRefused() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/P/b")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try gone(rig)
        try rig.rename("r/P/b", "r/P/a")
        var b = try found(rig, "r/P/a")
        b.birth = a.birth
        rig.store.discardCache()
        #expect(rig.store.overrides(for: b).textSize == nil)
    }

    /// The plan: the row at a's key where b arrived by a rename, b with a's birth (as FAT reads
    /// two folders made in one tick), is marked taken.
    @Test func aFolderBornWithTheGoneFolderIsSeenTakingItsKeyByThePlan() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/P/b")
        let probe = FakeFeedProbe()
        let rig = try await FeedRig(scratch, probe: probe, clock: FakeFeedClock())
        let a = try gone(rig)
        let b = try rig.inode("r/P/b")
        try scratch.move("r/P/b", to: "r/P/a")
        probe.set(try rig.key("r/P/a"), FeedStamp(inode: b, birth: try #require(a.birth)))
        rig.source.rename(b, try rig.key("r/P/b"), try rig.key("r/P/a"))
        await rig.settle()
        #expect(try rig.rows()["r/P/a"]?.mark == -1)
    }

    // MARK: Code F1: an older folder, its rename late

    /// The bound: the window read the note that told it a was deleted (`toldAt`), so a stood at
    /// its key until shortly before (the note is read within a second of the change). n, made
    /// 30 s ago, after the window last saw a (40 s ago), was elsewhere then, and was moved there.
    /// Refused with no feed, and without waiting.
    @Test func aFolderBornBeforeTheWindowWasToldOfTheDeletionIsRefusedWithoutAFeed() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/Q/n")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        let a = try lite.found("r/P/a")
        store.update(a) { $0.textSize = 11 }
        let now = Date().timeIntervalSince1970
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        try scratch.move("r/Q/n", to: "r/P/a")
        store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: now - 40, toldAt: now, deleted: true,
                birth: a.birth)
        ])
        var n = try lite.found("r/P/a")
        n.birth = now - 30
        #expect(store.overrides(for: n).textSize == nil)
    }

    /// From the re-checker (`MxRc3GoneRowFindingTests`): no note's time, n 20 s old (not young),
    /// its rename handed over at the third flush. a's key was seen gone a moment ago: n is given
    /// the feed's moment too, and refused, then and after the plan.
    @Test func anOlderFolderMovedOntoAGoneFoldersNameWhileTheRenameIsLateIsRefused() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/Q")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try found(rig, "r/P/a")
        rig.store.update(a) { $0.textSize = 11 }
        let now = Date().timeIntervalSince1970
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        rig.source.removed(a.inode, try rig.key("r/P/a"))
        // The window showing a last saw it there a minute ago; nothing told it anything since.
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: now - 60, deleted: true, birth: a.birth)
        ])
        try scratch.makeFolder("r/Q/n")
        let inode = try rig.inode("r/Q/n")
        try scratch.move("r/Q/n", to: "r/P/a")
        // fseventsd hands the rename over a few flushes after the window saw the folder.
        rig.source.renameHeldBack(inode, try rig.key("r/Q/n"), try rig.key("r/P/a"), later: 3)
        var n = try found(rig, "r/P/a")
        n.birth = now - 20  // made 40 s after the window last saw a, 20 s before the move
        rig.store.discardCache()
        #expect(rig.store.overrides(for: n).textSize == nil, "given at once")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: n).textSize == nil, "given after the plan")
    }

    /// Sticks G2, `young` with no feed (exFAT: 1 of 1 after the first change): the bound takes
    /// the volume's birth step (`FolderSpelling.birthTimeStep`: 2 s on FAT, here a fine one), not
    /// FAT's everywhere. n, made elsewhere 1.5 s before the window read the deletion's note and
    /// moved onto the name, was born before a left: refused. A folder born after a left (made
    /// there again, the note read 0.5 s later) is given the row.
    @Test func aFolderMadeElsewhereJustBeforeTheDeletionIsRefusedWhereBirthsAreFine() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/Q/n")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        let a = try lite.found("r/P/a")
        try #require(FolderSpelling.birthTimeStepForTesting(of: a.volumeRootPath) < 1)
        store.update(a) { $0.textSize = 11 }
        let now = Date().timeIntervalSince1970
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        try scratch.move("r/Q/n", to: "r/P/a")
        store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: now - 10, toldAt: now, deleted: true,
                birth: a.birth)
        ])
        var n = try lite.found("r/P/a")
        n.birth = now - 1.5
        #expect(store.overrides(for: n).textSize == nil)
        var again = n
        again.birth = now - 0.5
        store.discardCache()
        #expect(store.overrides(for: again).textSize == 11)
    }

    // MARK: Code F2, F3: the subfolders of a folder moved onto the name

    /// From the re-checker (`MxRc3GoneRowFindingTests`): after the plan.
    @Test func theSubfoldersOfAFolderMovedOntoAGoneFoldersNameTakeNoRow() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/Q")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try found(rig, "r/P/a")
        let sub = try found(rig, "r/P/a/sub")
        rig.store.update(a) { $0.textSize = 11 }
        rig.store.update(sub) { $0.textSize = 12 }
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        rig.source.removed(sub.inode, try rig.key("r/P/a/sub"))
        rig.source.removed(a.inode, try rig.key("r/P/a"))
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: Date().timeIntervalSince1970,
                deleted: true, birth: a.birth)
        ])
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/Q/n/sub")
        rig.source.made(try rig.inode("r/Q/n"), try rig.key("r/Q/n"))
        rig.source.made(try rig.inode("r/Q/n/sub"), try rig.key("r/Q/n/sub"))
        try rig.rename("r/Q/n", "r/P/a")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil, "n took a's row")
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == nil, "n/sub took a/sub's row")
        #expect(try rig.rows()["r/P/a/sub"]?.mark == -1)
    }

    /// The window's read, before the plan: n/sub (young, heard made at r/Q/n/sub) came with n,
    /// which the feed heard renamed onto a's name. Refused at once: one flush, not a second's.
    @Test func aSubfolderThatCameWithAFolderMovedOntoAGoneFoldersNameIsRefusedAtOnce() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/Q")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try found(rig, "r/P/a")
        let sub = try found(rig, "r/P/a/sub")
        rig.store.update(a) { $0.textSize = 11 }
        rig.store.update(sub) { $0.textSize = 12 }
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        rig.source.removed(sub.inode, try rig.key("r/P/a/sub"))
        rig.source.removed(a.inode, try rig.key("r/P/a"))
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: Date().timeIntervalSince1970,
                deleted: true, birth: a.birth)
        ])
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/Q/n/sub")
        rig.source.made(try rig.inode("r/Q/n"), try rig.key("r/Q/n"))
        rig.source.made(try rig.inode("r/Q/n/sub"), try rig.key("r/Q/n/sub"))
        try rig.rename("r/Q/n", "r/P/a")
        rig.store.discardCache()
        let before = rig.source.flushes.load(ordering: .relaxed)
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == nil)
        #expect(rig.source.flushes.load(ordering: .relaxed) - before == 1, "the feed waited for a rename of n/sub")
    }

    /// A guard: a tree made again at a gone folder's path (`rm -r a; mkdir -p a/sub`) takes the
    /// rows, the subfolder's too: nothing came by a rename.
    @Test func aTreeMadeAgainAtAGoneFoldersPathTakesItsRows() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try found(rig, "r/P/a")
        let sub = try found(rig, "r/P/a/sub")
        rig.store.update(a) { $0.textSize = 11 }
        rig.store.update(sub) { $0.textSize = 12 }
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
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == 11)
    }

    // MARK: Code F4: put back after another folder held the name

    /// a put in a Trash; n moved onto its name (the plan marks a's row taken); n renamed away;
    /// a put back. a is the gone folder (its inode and birth): it takes its row again.
    @Test func theGoneFolderPutBackAfterAnotherFolderHeldItsNameTakesItsRow() async throws {
        try scratch.makeFolder("r/Q/n")
        try scratch.makeFolder("r/.Trash")
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try gone(rig, to: "r/.Trash/a")
        try rig.rename("r/Q/n", "r/P/a")
        await rig.settle()
        #expect(try rig.rows()["r/P/a"]?.mark == -1)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil)
        try rig.rename("r/P/a", "r/P/z")
        await rig.settle()
        try rig.rename("r/.Trash/a", "r/P/a")
        await rig.settle()
        rig.store.discardCache()
        let back = try found(rig, "r/P/a")
        try #require(back.inode == a.inode)
        #expect(rig.store.overrides(for: back).textSize == 11)
        // Its own again.
        #expect(try rig.rows()["r/P/a"]?.mark == Int64(a.inode))
    }

    // MARK: Sticks G2: a gone row moved with its parent

    /// No feed. A window saw a deleted, then its parent P renamed P2: the row went to P2/a with
    /// its bound. x, born 3 s before the window last saw a, moved onto P2/a, is refused.
    @Test func aGoneFoldersRowMovedWithItsParentKeepsItsBound() async throws {
        try scratch.makeFolder("r/Q/x")
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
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
}
