import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// Follow re-check 3, code F6 (the re-checker's gap tests, mutations P07, P10, P11, P12 and P13): a
/// row whose birth was read an hour away in another UTC offset (a change of summer time since) is
/// still its folder's at the places that move rows: the feed's plan and write, a window's move (W1)
/// and a row it displaced (W2).
@Suite("A birth read in another offset at the places that move rows")
@MainActor
struct BirthOffsetPlacesTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// The folder as a window finds it: its birth, read in the offset of now.
    private func found(_ rig: FeedRig, _ relative: String) throws -> FolderIdentity {
        var identity = try rig.listed(relative)
        identity.foundBirth = .init(try rig.stamp(relative).birth, offset: FolderIdentity.utcOffsetNow())
        return identity
    }

    /// A row for the folder at `relative`, its birth read when the offset was an hour less: one
    /// local time, an hour later in UTC (as `aBirthMovedByTheChangeOfOffsetIsTheSameFolder`).
    private func insertShifted(_ rig: FeedRig, _ relative: String, textSize: Int) throws {
        let stamp = try rig.stamp(relative)
        let now = FolderIdentity.utcOffsetNow()
        try rig.sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth, made_for_offset)
            VALUES ('\(rig.volume)', NULL, '\(try rig.key(relative))', '{"textSize":\(textSize)}', 1,
                \(Int64(bitPattern: stamp.inode)), \(stamp.birth + 3600), \(now - 3600))
            """)
        rig.store.discardCache()
    }

    private func offset(_ rig: FeedRig, _ relative: String) throws -> String? {
        try rig.sql("SELECT made_for_offset FROM folder_views WHERE path = '\(try rig.key(relative))'").first?.first
    }

    /// P07 (the feed reads no offset) and P12 (its write keeps none).
    @Test func theFeedMovesAndKeepsARowWhoseBirthWasReadInAnotherOffset() async throws {
        try scratch.makeFolder("r/A")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        try insertShifted(rig, "r/A", textSize: 15)
        try rig.rename("r/A", "r/A2")
        await rig.settle()
        #expect(try rig.rows()["r/A2"]?.textSize == 15, "the plan did not move the row")
        #expect(try offset(rig, "r/A2") == String(FolderIdentity.utcOffsetNow() - 3600))
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/A2")).textSize == 15)
    }

    /// P10 (W1 compares no offset) and P11 (the window's move keeps none).
    @Test func aWindowsMoveTakesARowWhoseBirthWasReadInAnotherOffset() async throws {
        try scratch.makeFolder("r/A")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        try insertShifted(rig, "r/A", textSize: 15)
        let a = try found(rig, "r/A")
        try rig.rename("r/A", "r/A2", told: false)
        rig.store.foldersMoved([(a, try found(rig, "r/A2"))])
        #expect(try rig.rows()["r/A2"]?.textSize == 15, "the window's move left the row")
        #expect(try offset(rig, "r/A2") == String(FolderIdentity.utcOffsetNow() - 3600))
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/A2")).textSize == 15)
    }

    /// P13 (a row a window's move displaced keeps no offset): the feed places it where its folder is.
    @Test func aDisplacedRowWhoseBirthWasReadInAnotherOffsetIsPlaced() async throws {
        try scratch.makeFolder("r/Photos")
        try scratch.makeFolder("r/Archive")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try found(rig, "r/Photos")) { $0.textSize = 15 }
        try insertShifted(rig, "r/Archive", textSize: 14)
        let photos = try found(rig, "r/Photos")
        try rig.rename("r/Archive", "r/Elsewhere")
        try rig.rename("r/Photos", "r/Archive", told: false)
        rig.store.foldersMoved([(photos, try found(rig, "r/Archive"))])
        await rig.feeds.finish(within: 3)
        #expect(try rig.rows()["r/Elsewhere"]?.textSize == 14, "the displaced row was not placed")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/Elsewhere")).textSize == 14)
    }
}
