import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Final re-check:
/// - RC4-3: a tree made again at a gone folder's path, its parent then renamed by a window's
///   move (which carries the gone rows), lost its rows: the parent's rename was taken for the
///   tree's arrival ("came with a folder renamed above it", re-check 3 F2), by the window's read
///   and by the plan.
/// - RC4-2: the third pass's checks of the rows below an arrival that no test caught: the gone
///   inode on the rows below (mutation Q03), a subfolder made at its key inside a folder moved
///   onto a gone folder's name (Q06), and the gone folder itself standing below an arrival (Q07).
@Suite("Rows of gone folders below a folder that arrived by a rename")
@MainActor
struct GoneRowTreeMovedTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func found(_ rig: FeedRig, _ relative: String) throws -> FolderIdentity {
        var identity = try rig.listed(relative)
        identity.birth = try rig.stamp(relative).birth
        return identity
    }

    /// r/P/a (11) and r/P/a/sub (12); a deleted, which a window sees.
    private func deleteA(_ rig: FeedRig) throws -> (a: FolderIdentity, sub: FolderIdentity) {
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
        return (a, sub)
    }

    /// `rm -r a; mkdir -p a/sub` (heard made), then P renamed S, told by a window on P: its move
    /// carries the gone rows to S/a and S/a/sub.
    private func remadeThenParentRenamed(_ rig: FeedRig) async throws {
        _ = try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a/sub")
        rig.source.made(try rig.inode("r/P/a"), try rig.key("r/P/a"))
        rig.source.made(try rig.inode("r/P/a/sub"), try rig.key("r/P/a/sub"))
        let p = try rig.listed("r/P")
        try rig.rename("r/P", "r/S")
        rig.store.foldersMoved([(p, try rig.listed("r/S"))])
        #expect(try rig.rows()["r/S/a/sub"]?.textSize == 12, "the window's move carries the gone rows")
    }

    // MARK: RC4-3: a tree made again, its parent renamed

    /// The window's read, before the plan: the tree was made where the gone rows stood.
    @Test func aTreeMadeAgainThenItsParentRenamedTakesItsRowsWhenRead() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        try await remadeThenParentRenamed(rig)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == 11)
    }

    /// After the plan of the parent's rename: the rows are not marked taken.
    @Test func aTreeMadeAgainThenItsParentRenamedKeepsItsRowsAfterThePlan() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        try await remadeThenParentRenamed(rig)
        await rig.settle()
        // Another burst within the minute plans the buffer again.
        try scratch.makeFolder("r/X")
        try rig.rename("r/X", "r/Y")
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/S/a"]?.mark != -1)
        #expect(rows["r/S/a/sub"]?.mark != -1)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == 11)
    }

    /// The tree's making is older than the feed's minute when the parent is renamed: the
    /// parent's rename, which carried the rows, is still not the tree's arrival.
    @Test func aTreeMadeAgainLongBeforeItsParentWasRenamedTakesItsRows() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock)
        _ = try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a/sub")
        rig.source.made(try rig.inode("r/P/a"), try rig.key("r/P/a"))
        rig.source.made(try rig.inode("r/P/a/sub"), try rig.key("r/P/a/sub"))
        await rig.settle()
        clock.advance(by: 90)
        let p = try rig.listed("r/P")
        try rig.rename("r/P", "r/S")
        rig.store.foldersMoved([(p, try rig.listed("r/S"))])
        await rig.settle()
        #expect(try rig.rows()["r/S/a/sub"]?.mark != -1)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == 11)
    }

    /// A guard: n (with n/sub) moved onto a's name, then P renamed S by a window's move. n and
    /// n/sub stand at the gone rows' keys, the rename heard at the old path: refused, before the
    /// plan and after it.
    @Test func aFolderMovedOntoAGoneFoldersNameThenItsParentRenamedIsRefused() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/Q")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/Q/n/sub")
        rig.source.made(try rig.inode("r/Q/n"), try rig.key("r/Q/n"))
        rig.source.made(try rig.inode("r/Q/n/sub"), try rig.key("r/Q/n/sub"))
        try rig.rename("r/Q/n", "r/P/a")
        let p = try rig.listed("r/P")
        try rig.rename("r/P", "r/S")
        rig.store.foldersMoved([(p, try rig.listed("r/S"))])
        rig.store.discardCache()
        let before = rig.source.flushes.load(ordering: .relaxed)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == nil, "n/sub, at once")
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == nil, "n, at once")
        // n's rename, carried by P's, names the key: no wait (mutation X03).
        #expect(rig.source.flushes.load(ordering: .relaxed) - before == 2, "each answered at the first look")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == nil, "n/sub, after the plan")
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == nil, "n, after the plan")
        let rows = try rig.rows()
        #expect(rows["r/S/a"]?.mark == -1)
        #expect(rows["r/S/a/sub"]?.mark == -1)
    }

    /// F1's moment follows the row: a window last saw a a minute ago, then saw it deleted; P is
    /// renamed S by a window (the row goes to S/a); n, 20 s old, moved onto S/a, its rename handed
    /// over at the third flush. The key S/a was never told gone, the key the row had was: n is
    /// given the feed's moment, and refused.
    @Test func anOlderFolderMovedOntoACarriedGoneRowWhileTheRenameIsLateIsRefused() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/Q")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try found(rig, "r/P/a")
        rig.store.update(a) { $0.textSize = 11 }
        let now = Date().timeIntervalSince1970
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        rig.source.removed(a.inode, try rig.key("r/P/a"))
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: now - 60, deleted: true, birth: a.birth)
        ])
        let p = try rig.listed("r/P")
        try rig.rename("r/P", "r/S")
        rig.store.foldersMoved([(p, try rig.listed("r/S"))])
        try scratch.makeFolder("r/Q/n")
        let inode = try rig.inode("r/Q/n")
        try scratch.move("r/Q/n", to: "r/S/a")
        rig.source.renameHeldBack(inode, try rig.key("r/Q/n"), try rig.key("r/S/a"), later: 3)
        var n = try found(rig, "r/S/a")
        n.birth = now - 20
        rig.store.discardCache()
        #expect(rig.store.overrides(for: n).textSize == nil)
    }

    // MARK: RC4-5: the plan's work

    /// The plan looks (`lstat`) only where a gone folder's row is: 200 folders renamed with no
    /// gone row anywhere cost no look. One with a gone row at its new key costs one.
    @Test func thePlanLooksOnlyWhereAGoneFoldersRowIs() throws {
        let probe = FakeFeedProbe()
        var entries: [FolderEvent] = []
        for index in 0..<200 {
            entries += renamed(UInt64(1000 + index), "r/B/d\(index)", "r/B/e\(index)", id: UInt64(10 + 2 * index))
        }
        let none = try FeedFollowing.goneRowsTaken(
            entries: entries, removed: [], probe: probe, cancel: CancelFlag(), goneRow: { _ in nil }, goneRowsBelow: { _ in [] })
        #expect(none.isEmpty)
        #expect(probe.calls == 0)
        probe.set("r/B/e7", FeedStamp(inode: 1007, birth: 5))
        let one = try FeedFollowing.goneRowsTaken(
            entries: entries, removed: [], probe: probe, cancel: CancelFlag(),
            goneRow: { $0 == "r/B/e7" ? GoneRow(id: 1, key: "r/B/e7", birth: 4, inode: 77) : nil }, goneRowsBelow: { _ in [] })
        #expect(one.map(\.id) == [1])
        #expect(probe.calls == 1)
    }

    // MARK: RC4-2: the rows below an arrival

    /// Q03: n/sub, born in the same FAT tick as a/sub (here given its birth), came with n moved
    /// onto a's name. Only the gone inode on a/sub's row tells them apart.
    @Test func aSubfolderBornWithTheGoneSubfolderThatCameWithAFolderMovedOntoItsNameIsRefused() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/Q/n/sub")
        let probe = FakeFeedProbe()
        let rig = try await FeedRig(scratch, probe: probe, clock: FakeFeedClock())
        let (_, sub) = try deleteA(rig)
        let n = try rig.inode("r/Q/n")
        let nSub = try rig.inode("r/Q/n/sub")
        try scratch.move("r/Q/n", to: "r/P/a")
        probe.set(try rig.key("r/P/a"), FeedStamp(inode: n, birth: try rig.stamp("r/P/a").birth))
        probe.set(try rig.key("r/P/a/sub"), FeedStamp(inode: nSub, birth: try #require(sub.birth)))
        rig.source.rename(n, try rig.key("r/Q/n"), try rig.key("r/P/a"))
        await rig.settle()
        #expect(try rig.rows()["r/P/a/sub"]?.mark == -1)
        var shown = try found(rig, "r/P/a/sub")
        shown.birth = sub.birth
        rig.store.discardCache()
        #expect(rig.store.overrides(for: shown).textSize == nil)
    }

    /// Q06: n (no subfolder) moved onto a's name; then sub made at a/sub's key inside it, which
    /// the feed hears made there: made there again, it keeps a/sub's row.
    @Test func aSubfolderMadeAtItsKeyInsideAFolderMovedOntoAGoneFoldersNameTakesTheRow() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/Q/n")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleteA(rig)
        try rig.rename("r/Q/n", "r/P/a")
        try scratch.makeFolder("r/P/a/sub")
        rig.source.made(try rig.inode("r/P/a/sub"), try rig.key("r/P/a/sub"))
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/P/a"]?.mark == -1, "n took a's key")
        #expect(rows["r/P/a/sub"]?.mark == nil, "a/sub's row is left as it was")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == 12)
    }

    /// Q07: a put in a Trash with its subfolder, then put back: the plan leaves a/sub's row as it
    /// was (a/sub is the gone folder itself), and a/sub takes it.
    @Test func aTreePutBackLeavesItsSubfoldersRowsAsTheyWere() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/.Trash")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let a = try found(rig, "r/P/a")
        let sub = try found(rig, "r/P/a/sub")
        rig.store.update(a) { $0.textSize = 11 }
        rig.store.update(sub) { $0.textSize = 12 }
        try rig.rename("r/P/a", "r/.Trash/a")
        rig.store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: Date().timeIntervalSince1970,
                deleted: false, birth: a.birth)
        ])
        await rig.settle()
        try rig.rename("r/.Trash/a", "r/P/a")
        await rig.settle()
        #expect(try rig.rows()["r/P/a/sub"]?.mark == nil, "a/sub's row left as the gone folder's")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == 11)
    }
}
