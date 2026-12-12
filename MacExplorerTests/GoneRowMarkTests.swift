import Foundation
import Testing

@testable import MacExplorer

/// Follow re-check 3, code F6 (the re-checker's gap tests, mutations P30, P31 and P33): the feed's
/// marking of gone folders' rows (rule B9, follow re-check R2) and early marking (B17).
@Suite("The feed and gone folders' rows")
@MainActor
struct GoneRowMarkTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// P30: a gone row is "taken" only when the folder that arrived by the rename stands at the key.
    @Test func aGoneRowIsTakenOnlyWhileTheFolderThatArrivedStandsThere() throws {
        func taken(_ probe: FakeFeedProbe) throws -> Int {
            try FeedFollowing.goneRowsTaken(
                entries: renamed(9, "Q/n", "P/a", id: 10), removed: [], probe: probe, cancel: CancelFlag()
            ) { key in key == "P/a" ? GoneRow(id: 1, key: "P/a", birth: 100) : nil }.count
        }
        #expect(try taken(FakeFeedProbe(["P/a": FeedStamp(inode: 9, birth: 200)])) == 1)
        // Another folder stands there now (made there since): not taken.
        #expect(try taken(FakeFeedProbe(["P/a": FeedStamp(inode: 10, birth: 200)])) == 0)
    }

    /// P31: a gone row changed since the plan read it (given and marked since) is left as it is.
    @Test func aGoneRowChangedSinceThePlanReadItIsLeft() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let stamp = try rig.stamp("r/P/a")
        try rig.insert("r/P/a", textSize: 11, mark: nil, birth: stamp.birth - 100)
        let id = try #require(Int64(try rig.sql("SELECT id FROM folder_views WHERE path = '\(try rig.key("r/P/a"))'")[0][0]))
        try rig.sql(
            "UPDATE folder_views SET made_for = \(Int64(bitPattern: stamp.inode)), made_for_birth = \(stamp.birth) WHERE id = \(id)")
        #expect(rig.store.markGoneRowsTaken(on: rig.volume, [(id: id, key: try rig.key("r/P/a"), birth: stamp.birth - 100)]) == 0)
        #expect(try rig.rows()["r/P/a"] == FeedRig.Row(textSize: 11, mark: Int64(bitPattern: stamp.inode), birth: stamp.birth))
    }

    /// P33: early marking (B17) leaves a gone folder's row (no mark, its birth) to the window.
    @Test func earlyMarkingLeavesAGoneFoldersRow() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        let stamp = try rig.stamp("r/P/a")
        try rig.insert("r/P/a", textSize: 11, mark: nil, birth: stamp.birth - 100)
        try await rig.startAndReplay()
        #expect(try rig.rows()["r/P/a"] == FeedRig.Row(textSize: 11, mark: nil, birth: stamp.birth - 100))
    }
}
