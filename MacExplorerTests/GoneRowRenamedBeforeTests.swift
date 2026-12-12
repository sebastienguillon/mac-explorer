import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Final re-check, RC4-1: a folder that was renamed once already (its rename handed over), then
/// moved onto a gone folder's name, the move handed over late. `arrivedByRename` answered at its
/// first look: the latest rename it held was elsewhere, so "not by a rename", and the wait never
/// ran. The window's read then made the row the new folder's (FAT32 3 of 3, FAT16 2 of 2, exFAT
/// 3 of 3 with the Release app; the subfolder 1 of 1 on each). From the re-checker
/// (`MxRc4RenamedBeforeTests`), with the plan's mark checked.
@Suite("A folder renamed before it is moved onto a gone folder's name")
@MainActor
struct GoneRowRenamedBeforeTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func found(_ rig: FeedRig, _ relative: String) throws -> FolderIdentity {
        var identity = try rig.listed(relative)
        identity.birth = try rig.stamp(relative).birth
        return identity
    }

    /// The window's read of n at a's key: n was made after a left and renamed once (Q/n0 to
    /// Q/n, heard), then moved onto a's name; fseventsd hands the move over at the third flush.
    @Test func aFolderRenamedOnceThenMovedOntoAGoneFoldersNameIsRefused() async throws {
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
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: now, toldAt: now, deleted: true,
                birth: a.birth)
        ])
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/Q/n0")
        let inode = try rig.inode("r/Q/n0")
        rig.source.made(inode, try rig.key("r/Q/n0"))
        try rig.rename("r/Q/n0", "r/Q/n")
        try scratch.move("r/Q/n", to: "r/P/a")
        rig.source.renameHeldBack(inode, try rig.key("r/Q/n"), try rig.key("r/P/a"), later: 3)
        let n = try found(rig, "r/P/a")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: n).textSize == nil, "given at once")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: n).textSize == nil, "given after the plan")
        #expect(try rig.rows()["r/P/a"]?.mark == -1, "the plan saw n take a's key")
    }

    /// The same for a subfolder: n/sub renamed once inside n (n/s0 to n/sub, heard), then n
    /// moved onto a's name, the move handed over at the third flush. The read of n/sub at a/sub.
    @Test func aSubfolderRenamedOnceThatCameWithAFolderMovedOntoAGoneFoldersNameIsRefused() async throws {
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
        try scratch.makeFolder("r/Q/n/s0")
        let n = try rig.inode("r/Q/n")
        rig.source.made(n, try rig.key("r/Q/n"))
        rig.source.made(try rig.inode("r/Q/n/s0"), try rig.key("r/Q/n/s0"))
        try rig.rename("r/Q/n/s0", "r/Q/n/sub")
        try scratch.move("r/Q/n", to: "r/P/a")
        rig.source.renameHeldBack(n, try rig.key("r/Q/n"), try rig.key("r/P/a"), later: 3)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == nil, "given at once")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == nil, "given after the plan")
        #expect(try rig.rows()["r/P/a/sub"]?.mark == -1, "the plan saw n/sub come with n")
    }
}
