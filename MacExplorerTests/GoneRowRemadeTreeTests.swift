import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// Final re-check, RC4-3 (the re-checker's gap tests, `MxRc4RemadeTests`): a tree made again at a
/// gone folder's path takes its rows (`aTreeMadeAgainAtAGoneFoldersPathTakesItsRows`), also when
/// its parent is then renamed by another process, no window on it, before the app reads it.
@Suite("A tree made again at a gone folder's path, then its parent renamed by another process")
@MainActor
struct GoneRowRemadeTreeTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func found(_ rig: FeedRig, _ relative: String) throws -> FolderIdentity {
        var identity = try rig.listed(relative)
        identity.birth = try rig.stamp(relative).birth
        return identity
    }

    private func remade(_ rig: FeedRig) async throws {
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
    }

    /// After the plan of the parent's rename. On the feed's real clock, as in the app: the
    /// rename's arrival is compared with the window's bound, which is wall time (the fake clock
    /// starts at 1,000,000 s).
    @Test func aTreeMadeAgainThenItsParentRenamedKeepsItsRows() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try await remade(rig)
        try rig.rename("r/P", "r/S")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == 11)
    }

    /// Control: the same tree, its parent not renamed, read after a minute's quiet.
    @Test func aTreeMadeAgainKeepsItsRowsControl() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        try await remade(rig)
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/P/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/P/a")).textSize == 11)
    }
}
