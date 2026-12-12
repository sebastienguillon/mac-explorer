import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Follow re-check R2 (sticks): rule B9 clears the mark of a deleted folder's row, so that a
/// folder made again at its path takes it. Another folder moved onto that name, just after the
/// deletion, took it too: a folder that existed before (`del-movein`), or one made elsewhere
/// with the freed inode and moved there (`wm-new`) [FAT32 and FAT16].
///
/// The row keeps the gone folder's birth with no mark ("gone"). A folder at its key is given
/// it if it is that folder (the same birth: Put Back), or if the feed saw no rename bring it
/// there (made there again). One the feed saw arrive by a rename is refused, at once (the feed
/// is asked, after its stream is flushed) and for good (its plan marks the row "owner unknown").
@Suite("A folder moved onto a deleted folder's name takes no row")
@MainActor
struct GoneRowTests {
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

    /// r/P/a with text 11, marked for it; a window on it sees it deleted (or put in a Trash).
    private func deleted(_ rig: FeedRig, to trash: String? = nil) throws -> (inode: UInt64, birth: Double) {
        let a = try found(rig, "r/P/a")
        rig.store.update(a) { $0.textSize = 11 }
        #expect(try rig.rows()["r/P/a"]?.mark == Int64(a.inode))
        let departure = FolderSettingsStore.Departure(
            key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: Date().timeIntervalSince1970,
            deleted: trash == nil, birth: a.birth)
        if let trash {
            try rig.rename("r/P/a", trash)
        } else {
            let birth = try #require(a.birth)
            try FileManager.default.removeItem(at: scratch.url("r/P/a"))
            rig.source.removed(a.inode, try rig.key("r/P/a"))
            rig.store.foldersGone([departure])
            return (a.inode, birth)
        }
        rig.store.foldersGone([departure])
        return (a.inode, try #require(a.birth))
    }

    /// `del-movein`: an older folder moved onto the deleted folder's name is refused its row, at
    /// once (before the feed's plan) and after the plan.
    @Test func anOlderFolderMovedOntoADeletedFoldersNameIsRefusedItsRow() async throws {
        // Born 10 ms apart: births within a millisecond are one folder's (FAT: within its 2 s tick).
        try scratch.makeFolder("r/Q/n")
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleted(rig)
        // B9: no mark, the gone folder's birth kept.
        #expect(try rig.rows()["r/P/a"]?.mark == nil)
        try rig.rename("r/Q/n", "r/P/a")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil, "taken before the plan")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil, "taken after the plan")
        // The plan marked it "owner unknown": refused for good, also once the events are a minute old.
        #expect(try rig.rows()["r/P/a"]?.mark == -1)
    }

    /// `wm-new`: a folder made since elsewhere (FAT gives it the freed inode; here a new one)
    /// and moved onto the name is refused it too: it arrived by a rename.
    @Test func aNewFolderMovedOntoADeletedFoldersNameIsRefusedItsRow() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleted(rig)
        try scratch.makeFolder("r/Q/n")
        try rig.rename("r/Q/n", "r/P/a")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil)
    }

    /// B9 as before: a folder made again at the deleted folder's path takes its row.
    @Test func aFolderMadeAgainAtADeletedFoldersPathTakesItsRow() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleted(rig)
        try scratch.makeFolder("r/P/a")
        await rig.settle()
        rig.store.discardCache()
        let again = try found(rig, "r/P/a")
        #expect(rig.store.overrides(for: again).textSize == 11)
        // Given, it is marked for the folder made again.
        #expect(try rig.rows()["r/P/a"]?.mark == Int64(again.inode))
    }

    /// The folder itself put back (renamed back from a Trash) takes its row: its birth.
    @Test func theFolderPutBackTakesItsRow() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/.Trash")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleted(rig, to: "r/.Trash/a")
        try rig.rename("r/.Trash/a", "r/P/a")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == 11)
    }

    /// With no feed running, an older folder is refused by its birth alone: born before the
    /// window last saw the gone folder there, it stood elsewhere then.
    @Test func withoutAFeedAnOlderFolderIsRefused() async throws {
        try scratch.makeFolder("r/Q/n")
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        let a = try lite.found("r/P/a")
        store.update(a) { $0.textSize = 11 }
        // Seen there 3 s after n was born (FAT keeps births to 2 s).
        let seen = try lite.stamp("r/Q/n").birth + 3
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: seen, deleted: true, birth: a.birth)
        ])
        try scratch.move("r/Q/n", to: "r/P/a")
        #expect(store.overrides(for: try lite.found("r/P/a")).textSize == nil)
    }

    /// `wm-new` as measured: fseventsd handed the rename over after the window saw the new folder
    /// (1 run of 4, FAT16). A folder born in the last seconds is refused once the feed hears it.
    @Test func aYoungFolderWhoseRenameComesLateIsRefused() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleted(rig)
        try scratch.makeFolder("r/Q/n")
        let n = try rig.inode("r/Q/n")
        try scratch.move("r/Q/n", to: "r/P/a")
        rig.source.renameHeldBack(n, try rig.key("r/Q/n"), try rig.key("r/P/a"), later: 3)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil)
    }

    /// A folder made again at the deleted folder's path, which the feed heard made there
    /// (Created, no rename since), takes its row at once: the feed is not given a second to hear
    /// a rename, during which the main thread waited (finish pass: 1,049 ms when such a folder was
    /// opened on FAT32, 1,112 ms when the app made it again itself). One flush, no more.
    @Test(arguments: [false, true])
    func aFolderHeardMadeAgainAtADeletedFoldersPathTakesItsRowWithoutWaiting(removedInTheSameEvent: Bool) async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let gone = try deleted(rig)
        try scratch.makeFolder("r/P/a")
        let again = try found(rig, "r/P/a")
        try #require(again.birth != gone.birth)
        // FAT gives the freed inode back (here the scratch volume gives another one).
        rig.source.made(again.inode, try rig.key("r/P/a"), removedToo: removedInTheSameEvent)
        rig.store.discardCache()
        let before = rig.source.flushes.load(ordering: .relaxed)
        #expect(rig.store.overrides(for: again).textSize == 11)
        #expect(rig.source.flushes.load(ordering: .relaxed) - before == 1, "the feed waited for a rename")
        #expect(try rig.rows()["r/P/a"]?.mark == Int64(again.inode))
    }

    /// Heard made elsewhere is no proof: `wm-new` with fseventsd late. The folder made at r/Q/n
    /// and moved onto the name, whose rename comes only at the third flush, is refused.
    @Test func aFolderHeardMadeElsewhereWhoseRenameComesLateIsRefused() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleted(rig)
        try scratch.makeFolder("r/Q/n")
        let n = try rig.inode("r/Q/n")
        rig.source.made(n, try rig.key("r/Q/n"))
        try scratch.move("r/Q/n", to: "r/P/a")
        rig.source.renameHeldBack(n, try rig.key("r/Q/n"), try rig.key("r/P/a"), later: 3)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil)
    }

    /// Heard made at the path, then renamed away and back: the rename decides (it arrived by a
    /// rename), as before.
    @Test func aFolderHeardMadeThenRenamedOntoThePathIsRefused() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        _ = try deleted(rig)
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/Q")
        let n = try rig.inode("r/P/a")
        rig.source.made(n, try rig.key("r/P/a"))
        try rig.rename("r/P/a", "r/Q/n")
        try rig.rename("r/Q/n", "r/P/a")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == nil)
    }

    /// With no feed running (none told the store) and no time the gone folder was seen, the
    /// birth alone decides, as before: a folder with another birth is taken for one made again.
    @Test func withoutAFeedAnotherFolderIsTakenForOneMadeAgain() async throws {
        try scratch.makeFolder("r/Q/n")
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        let a = try lite.found("r/P/a")
        store.update(a) { $0.textSize = 11 }
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: nil, deleted: true, birth: a.birth)
        ])
        try scratch.move("r/Q/n", to: "r/P/a")
        #expect(store.overrides(for: try lite.found("r/P/a")).textSize == 11)
    }
}
