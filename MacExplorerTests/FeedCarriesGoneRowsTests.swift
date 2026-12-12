import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// The plan's step 6 [final re-check, RC4-3]: the rows gone folders left (rule B9) go with the
/// rename of the folder above them that another process made, no window told, as a window's
/// move carries them; and only when that rename is the one place the gone folder can have been
/// in. The planner on a volume modelled by `FakeFeedProbe`, then the feed on the scratch tree.
@Suite("The feed carries gone folders' rows with the rename of their parent")
struct FeedCarriesGoneRowsTests {
    /// The entries of a rename heard at `arrival`: its old path, then its new one.
    private func renamed(_ fileID: UInt64, _ old: String, _ new: String, id: UInt64, at arrival: Double) -> [FolderEvent] {
        let flags = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag
        return [
            FolderEvent(id: id, path: old, fileID: fileID, flags: flags, arrival: arrival),
            FolderEvent(id: id + 1, path: new, fileID: fileID, flags: flags, arrival: arrival),
        ]
    }

    /// The gone folder a (inode 7) left r/P/a; the window last saw it there at 50.
    private func goneA(_ key: String = "r/P/a", bound: Double? = 50) -> GoneRow {
        GoneRow(id: 1, key: key, birth: 10, inode: 7, bound: bound)
    }

    /// P (inode 5) renamed S at 100, and standing there.
    private let parentRenamed: (entries: [FolderEvent], probe: [String: FeedStamp]) = (
        [
            FolderEvent(id: 10, path: "r/P", fileID: 5, flags: FolderEventParser.isDirFlag | FolderEventParser.renamedFlag, arrival: 100),
            FolderEvent(id: 11, path: "r/S", fileID: 5, flags: FolderEventParser.isDirFlag | FolderEventParser.renamedFlag, arrival: 100),
        ],
        ["r/S": FeedStamp(inode: 5, birth: 1)]
    )

    private func carried(
        _ entries: [FolderEvent], _ gone: [GoneRow], probe stamps: [String: FeedStamp], made: [FolderEvent] = [],
        occupants: [String: [FeedOccupant]] = [:]
    ) throws -> [String] {
        let result = try FeedFollowing.plan(
            entries: entries, rows: [], gone: gone, made: made, probe: FakeFeedProbe(stamps), cancel: CancelFlag()
        ) { occupants[$0] ?? [] }
        return result.goneMoves.map { "\($0.row.key)>\($0.to)" }
    }

    @Test func aGoneFoldersRowGoesWithItsParentsRename() throws {
        let moves = try carried(parentRenamed.entries, [goneA(), GoneRow(id: 2, key: "r/P/a/sub", birth: 10, inode: 8, bound: 50)], probe: parentRenamed.probe)
        #expect(moves == ["r/P/a>r/S/a", "r/P/a/sub>r/S/a/sub"])
    }

    @Test func aGoneFoldersRowWithoutABoundStays() throws {
        #expect(try carried(parentRenamed.entries, [goneA(bound: nil)], probe: parentRenamed.probe).isEmpty)
    }

    /// Put back from a Trash, the folder brings no gone folder's row from there.
    @Test func aGoneFoldersRowInATrashStays() throws {
        let entries = renamed(5, ".Trashes/501/P", "r/S", id: 10, at: 100)
        #expect(try carried(entries, [goneA(".Trashes/501/P/a")], probe: parentRenamed.probe).isEmpty)
    }

    /// x (6) renamed y in P, and P renamed S: which held a/g when the window saw it is unknown.
    @Test func aGoneFoldersRowBelowTwoRenamesStays() throws {
        let entries = renamed(6, "r/P/x", "r/P/y", id: 8, at: 90) + parentRenamed.entries
        var stamps = parentRenamed.probe
        stamps["r/S/y"] = FeedStamp(inode: 6, birth: 2)
        let moves = try carried(entries, [goneA("r/P/x/g"), GoneRow(id: 2, key: "r/P/z/g", birth: 10, inode: 9, bound: 50)], probe: stamps)
        #expect(moves == ["r/P/z/g>r/S/z/g"])
    }

    /// x (6) moved out of P to r/W, then P renamed S: two renames' old paths hold x/g. Left as
    /// it is, though x took it (the plan carries only below the one rename it can place).
    @Test func aGoneFoldersRowBelowAFolderMovedOutBeforeItsParentsRenameStays() throws {
        let entries = renamed(6, "r/P/x", "r/W", id: 8, at: 90) + parentRenamed.entries
        var stamps = parentRenamed.probe
        stamps["r/W"] = FeedStamp(inode: 6, birth: 2)
        #expect(try carried(entries, [goneA("r/P/x/g")], probe: stamps).isEmpty)
    }

    /// Heard before the window last saw the gone folder at r/P/a: that P was another folder.
    @Test func aGoneFoldersRowSeenThereAfterTheRenameStays() throws {
        let entries = renamed(5, "r/P", "r/S", id: 10, at: 40)
        #expect(try carried(entries, [goneA()], probe: parentRenamed.probe).isEmpty)
    }

    /// z (12) renamed onto r/P/a after the bound: the key's folder is not the gone one.
    @Test func aGoneFoldersRowStaysWhenAFolderCameToItsKeySinceTheBound() throws {
        let entries = renamed(12, "r/z", "r/P/a", id: 8, at: 90) + parentRenamed.entries
        var stamps = parentRenamed.probe
        stamps["r/S/a"] = FeedStamp(inode: 12, birth: 3)
        #expect(try carried(entries, [goneA()], probe: stamps).isEmpty)
    }

    /// w (13) left r/P/a by a rename: the folder there was not only the gone one.
    @Test func aGoneFoldersRowStaysWhenAnotherFolderLeftItsKey() throws {
        let entries = renamed(13, "r/P/a", "r/w", id: 8, at: 90) + parentRenamed.entries
        var stamps = parentRenamed.probe
        stamps["r/w"] = FeedStamp(inode: 13, birth: 4)
        #expect(try carried(entries, [goneA()], probe: stamps).isEmpty)
    }

    /// A folder stands at r/P again: the gone folder may have been in it.
    @Test func aGoneFoldersRowStaysWhileAFolderStandsAtTheOldPath() throws {
        var stamps = parentRenamed.probe
        stamps["r/P"] = FeedStamp(inode: 14, birth: 60)
        #expect(try carried(parentRenamed.entries, [goneA()], probe: stamps).isEmpty)
    }

    /// A folder heard made at r/P after the rename (and gone again).
    @Test func aGoneFoldersRowStaysWhenAFolderWasMadeAtTheOldPathSince() throws {
        let made = [FolderEvent(id: 20, path: "r/P", fileID: 14, flags: FolderEventParser.isDirFlag | FolderEventParser.createdFlag, arrival: 101)]
        #expect(try carried(parentRenamed.entries, [goneA()], probe: parentRenamed.probe, made: made).isEmpty)
    }

    /// v (15) left r/S/a after the rename: the target is not where the folder made again is.
    @Test func aGoneFoldersRowStaysWhenItsTargetChangedSinceTheRename() throws {
        let entries = parentRenamed.entries + renamed(15, "r/S/a", "r/S/b", id: 20, at: 101)
        var stamps = parentRenamed.probe
        stamps["r/S/b"] = FeedStamp(inode: 15, birth: 5)
        #expect(try carried(entries, [goneA()], probe: stamps).isEmpty)
    }

    @Test func aGoneFoldersRowStaysWhenItsTargetHoldsARow() throws {
        let occupants = ["r/S/a": [FeedOccupant(id: 99, mark: nil)]]
        #expect(try carried(parentRenamed.entries, [goneA()], probe: parentRenamed.probe, occupants: occupants).isEmpty)
    }

    /// The parent put in a Trash is left to the windows' rules: its rows stay for Put Back.
    @Test func aGoneFoldersRowStaysWhenItsParentWasPutInATrash() throws {
        let entries = renamed(5, "r/P", ".Trashes/501/P", id: 10, at: 100)
        #expect(try carried(entries, [goneA()], probe: [".Trashes/501/P": FeedStamp(inode: 5, birth: 1)]).isEmpty)
    }
}

/// Step 6 on the scratch tree, with the feed's real clock (the rename's arrival is compared
/// with the window's bound, which is wall time).
@Suite("Gone folders' rows carried by the feed, read by the store")
@MainActor
struct FeedCarriesGoneRowsStoreTests {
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
    private func deleteA(_ rig: FeedRig) throws {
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
        #expect(try rig.rows()["r/P/a"]?.textSize == 11, "the gone folder's row")
    }

    /// P renamed S by another process: the gone rows go with it, and a folder made at S/a then
    /// is given a's settings, as one made at P/a would have been.
    @Test func aGoneFoldersRowsGoWithTheirParentRenamedByAnotherProcess() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try rig.rename("r/P", "r/S")
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/S/a"]?.textSize == 11)
        #expect(rows["r/S/a/sub"]?.textSize == 12)
        #expect(rows["r/P/a"] == nil && rows["r/P/a/sub"] == nil)
        try scratch.makeFolder("r/S/a")
        rig.source.made(try rig.inode("r/S/a"), try rig.key("r/S/a"))
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == 11)
    }

    /// The tree made again at P/a, then P renamed S: another burst plans the buffer again within
    /// the minute, and the carried rows are not taken for a folder that arrived with the rename.
    @Test func aGoneFoldersRowCarriedByTheFeedStaysGivenAtTheNextPlan() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/x")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a/sub")
        rig.source.made(try rig.inode("r/P/a"), try rig.key("r/P/a"))
        rig.source.made(try rig.inode("r/P/a/sub"), try rig.key("r/P/a/sub"))
        await rig.settle()
        try rig.rename("r/P", "r/S")
        await rig.settle()
        #expect(try rig.rows()["r/S/a"]?.textSize == 11)
        try rig.rename("r/x", "r/y")
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/S/a"]?.mark == nil && rows["r/S/a/sub"]?.mark == nil, "not taken (-1)")
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a/sub")).textSize == 12)
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == 11)
    }

    /// S/a read (nothing there) before the plan carried the row to it: read again after it.
    @Test func aFolderReadBeforeThePlanCarriedItsRowIsReadAgain() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try scratch.makeFolder("r/P/a/sub")
        rig.source.made(try rig.inode("r/P/a"), try rig.key("r/P/a"))
        rig.source.made(try rig.inode("r/P/a/sub"), try rig.key("r/P/a/sub"))
        try rig.rename("r/P", "r/S")
        let a = try found(rig, "r/S/a")
        #expect(rig.store.overrides(for: a).textSize == nil, "before the plan")
        await rig.settle()
        #expect(try rig.rows()["r/S/a"]?.textSize == 11)
        #expect(rig.store.overrides(for: a).textSize == 11)
    }

    /// Carried to S/a, the row is refused to a folder another process then moved onto S/a.
    @Test func aGoneFoldersRowCarriedByTheFeedIsRefusedToAFolderMovedThere() async throws {
        try scratch.makeFolder("r/P/a/sub")
        try scratch.makeFolder("r/z")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try rig.rename("r/P", "r/S")
        await rig.settle()
        try rig.rename("r/z", "r/S/a")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try found(rig, "r/S/a")).textSize == nil)
    }

    /// A folder made at P after the rename, and removed again (both heard): the gone folder may
    /// have been in it. The rows stay.
    @Test func aGoneFoldersRowStaysWhenAFolderWasMadeAtTheOldPathAndRemovedAgain() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try rig.rename("r/P", "r/S")
        try scratch.makeFolder("r/P")
        let made = try rig.inode("r/P")
        rig.source.made(made, try rig.key("r/P"))
        try FileManager.default.removeItem(at: scratch.url("r/P"))
        rig.source.removed(made, try rig.key("r/P"))
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/P/a"]?.textSize == 11 && rows["r/S/a"] == nil)
    }

    /// P's inode was another folder's before (FAT gives a removed folder's inode to the next one
    /// made): that folder's rename and removal, heard just before P's rename, are not P's.
    @Test func aGoneFoldersRowGoesWithItsParentWhoseInodeAnEarlierFolderHad() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        let p = try rig.inode("r/P")
        rig.source.rename(p, try rig.key("r/T/x"), try rig.key("r/T/y"))
        rig.source.removed(p, try rig.key("r/T/y"))
        try await Task.sleep(for: .milliseconds(10))
        try rig.rename("r/P", "r/S")
        await rig.settle()
        #expect(try rig.rows()["r/S/a"]?.textSize == 11)
    }

    // MARK: The write

    /// The plan read a gone folder's row that a window gave to a folder before the write.
    @Test func theWriteLeavesAGoneRowThatChangedSinceThePlan() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        let row = try #require(try rig.sql(
            "SELECT id, made_for_birth, made_for_gone FROM folder_views WHERE path = '\(try rig.key("r/P/a"))'").first)
        let bound: Double = try #require(Double(row[2]))
        let read = GoneRow(
            id: try #require(Int64(row[0])), key: try rig.key("r/P/a"), birth: try #require(Double(row[1])), bound: bound)
        _ = try rig.sql("UPDATE folder_views SET made_for = 99 WHERE id = \(read.id)")
        let outcome = rig.store.applyFeedPlan(FeedPlan(
            volume: rig.volume, mount: rig.mount, moves: [], replaced: [],
            goneMoves: [GoneMove(row: read, to: try rig.key("r/S/a"))]))
        #expect(outcome == .written(moved: 0, restored: 0))
        let rows = try rig.rows()
        #expect(rows["r/P/a"]?.mark == 99 && rows["r/S/a"] == nil)
    }

    /// A row was written at the target after the plan read it: the gone row stays, and the
    /// rest of the write is done.
    @Test func theWriteLeavesAGoneRowWhoseTargetHoldsARowNow() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        let row = try #require(try rig.sql(
            "SELECT id, made_for_birth, made_for_gone FROM folder_views WHERE path = '\(try rig.key("r/P/a"))'").first)
        let bound: Double = try #require(Double(row[2]))
        let read = GoneRow(
            id: try #require(Int64(row[0])), key: try rig.key("r/P/a"), birth: try #require(Double(row[1])), bound: bound)
        try rig.insert("r/S/a", textSize: 5, mark: nil, birth: nil)
        let outcome = rig.store.applyFeedPlan(FeedPlan(
            volume: rig.volume, mount: rig.mount, moves: [], replaced: [],
            goneMoves: [GoneMove(row: read, to: try rig.key("r/S/a"))]))
        #expect(outcome == .written(moved: 0, restored: 0))
        let rows = try rig.rows()
        #expect(rows["r/P/a"]?.textSize == 11 && rows["r/S/a"]?.textSize == 5)
    }

    /// A folder stands at P again (made, not heard): the gone rows stay where they are.
    @Test func aGoneFoldersRowStaysWhenAFolderStandsAtTheOldPathAgain() async throws {
        try scratch.makeFolder("r/P/a/sub")
        let rig = try await FeedRig(scratch)
        try deleteA(rig)
        try await Task.sleep(for: .milliseconds(10))
        try rig.rename("r/P", "r/S")
        try scratch.makeFolder("r/P")
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/P/a"]?.textSize == 11 && rows["r/S/a"] == nil)
    }
}
