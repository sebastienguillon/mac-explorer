import Foundation
import Testing

@testable import MacExplorer

/// The feed's planner (rule B18) on a volume modelled by `FakeFeedProbe`: where the folders a
/// burst of renames moved stand now, and which rows go there. A row moves only to a key where
/// its stamp (inode and birth) stands; a missing or odd event only means fewer moves.
@Suite("The feed plans row moves by the stamp")
struct FeedPlanTests {
    private func row(_ id: Int64, _ key: String, _ mark: Int64, _ birth: Double = 0, updated: Double = 1) -> FeedRow {
        FeedRow(source: .row(id), key: key, mark: mark, birth: birth + Double(mark), updated: updated)
    }

    private func displaced(_ index: Int, _ key: String, _ mark: Int64, _ birth: Double = 0, updated: Double = 1) -> FeedRow {
        FeedRow(source: .displaced(index), key: key, mark: mark, birth: birth + Double(mark), updated: updated)
    }

    /// A folder's stamp, with the births `row` gives by default.
    private func folder(_ inode: UInt64, _ birth: Double = 0) -> FeedStamp {
        FeedStamp(inode: inode, birth: birth + Double(inode))
    }

    private func plan(
        _ entries: [FolderEvent], _ rows: [FeedRow], _ probe: FakeFeedProbe, cancel: CancelFlag = CancelFlag(),
        occupants: [String: [FeedOccupant]] = [:]
    ) throws -> FeedPlanResult {
        try FeedFollowing.plan(entries: entries, rows: rows, probe: probe, cancel: cancel) { occupants[$0] ?? [] }
    }

    /// Moves as (row id or displaced index, target), sorted.
    private func moves(_ result: FeedPlanResult) -> [String] {
        result.moves.map { move in
            switch move.row.source {
            case .row(let id): "\(id)>\(move.to)"
            case .displaced(let index): "d\(index)>\(move.to)"
            }
        }.sorted()
    }

    @Test func renameMovesTheFolderAndItsSubfolders() throws {
        let probe = FakeFeedProbe(["Q": folder(10), "Q/a": folder(11)])
        let result = try plan(renamed(10, "P", "Q", id: 1), [row(1, "P", 10), row(2, "P/a", 11)], probe)
        #expect(moves(result) == ["1>Q", "2>Q/a"])
        #expect(result.replaced.isEmpty)
    }

    @Test func swapThroughATemporaryName() throws {
        // S1: Photos to tmp, Archive to Photos, tmp to Archive, with no window.
        let probe = FakeFeedProbe([
            "Archive": folder(1), "Archive/2024": folder(2), "Photos": folder(3), "Photos/2024": folder(4),
        ])
        let events = renamed(1, "Photos", "tmp", id: 1) + renamed(3, "Archive", "Photos", id: 3) + renamed(1, "tmp", "Archive", id: 5)
        let rows = [row(1, "Photos", 1), row(2, "Photos/2024", 2), row(3, "Archive", 3), row(4, "Archive/2024", 4)]
        let result = try plan(events, rows, probe, occupants: ["Archive": [FeedOccupant(id: 3, mark: 3)]])
        #expect(moves(result) == ["1>Archive", "2>Archive/2024", "3>Photos", "4>Photos/2024"])
        // The rows at the targets move themselves: nothing is replaced.
        #expect(result.replaced.isEmpty)
    }

    @Test func rowsAWindowLeftAtTmpGoToTheirFolder() throws {
        let probe = FakeFeedProbe([
            "Archive": folder(1), "Archive/2024": folder(2), "Photos": folder(3), "Photos/2024": folder(4),
        ])
        let events = renamed(1, "Photos", "tmp", id: 1) + renamed(3, "Archive", "Photos", id: 3) + renamed(1, "tmp", "Archive", id: 5)
        let rows = [row(1, "tmp", 1), row(2, "tmp/2024", 2), row(3, "Archive", 3), row(4, "Archive/2024", 4)]
        let result = try plan(events, rows, probe)
        #expect(moves(result) == ["1>Archive", "2>Archive/2024", "3>Photos", "4>Photos/2024"])
    }

    @Test func displacedRowsGoToTheirFolder() throws {
        // The window saw Photos go to Archive: old Photos' rows are at Archive, and old
        // Archive's rows were displaced from there.
        let probe = FakeFeedProbe([
            "Archive": folder(1), "Archive/2024": folder(2), "Photos": folder(3), "Photos/2024": folder(4),
        ])
        let events = renamed(1, "Photos", "tmp", id: 1) + renamed(3, "Archive", "Photos", id: 3) + renamed(1, "tmp", "Archive", id: 5)
        let rows = [row(1, "Archive", 1), row(2, "Archive/2024", 2), displaced(0, "Archive", 3), displaced(1, "Archive/2024", 4)]
        let result = try plan(events, rows, probe)
        #expect(moves(result) == ["d0>Photos", "d1>Photos/2024"])
    }

    @Test func rowMovedToTmpSubfolderIsFoundThroughTwoMovers() throws {
        let probe = FakeFeedProbe([
            "Archive": folder(1), "Archive/2024": folder(2), "Photos": folder(3), "Photos/2024": folder(4),
        ])
        let events = renamed(1, "Photos", "tmp", id: 1) + renamed(3, "Archive", "Photos", id: 3) + renamed(1, "tmp", "Archive", id: 5)
        let result = try plan(events, [row(4, "tmp/2024", 4)], probe)
        #expect(moves(result) == ["4>Photos/2024"])
    }

    @Test func nestedRenamesChildThenParent() throws {
        // renpar: 2024 renamed 2025, then Photos renamed Pictures.
        let probe = FakeFeedProbe(["Pictures": folder(1), "Pictures/2025": folder(2), "Pictures/2025/Jan": folder(3)])
        let events = renamed(2, "Photos/2024", "Photos/2025", id: 1) + renamed(1, "Photos", "Pictures", id: 3)
        let rows = [row(1, "Photos", 1), row(2, "Photos/2024", 2), row(3, "Photos/2024/Jan", 3)]
        #expect(moves(try plan(events, rows, probe)) == ["1>Pictures", "2>Pictures/2025", "3>Pictures/2025/Jan"])
    }

    @Test func rowsAWindowMovedUnderTheNewParentFindTheirFolders() throws {
        // renparren with a window on Photos/2024/Jan (m2's matrix): 2024 renamed 2025, Photos
        // renamed Pictures, then 2025 renamed 2026. The window, told Photos -> Pictures, moved
        // 2024's rows to Pictures/2024, a key no folder ever had. They are undone through that
        // move, then followed: 2024 and its subfolder Feb are at Pictures/2026.
        let probe = FakeFeedProbe([
            "Pictures": folder(1), "Pictures/2026": folder(2), "Pictures/2026/Feb": folder(3), "Pictures/2026/Jan": folder(4),
        ])
        let events = renamed(2, "Photos/2024", "Photos/2025", id: 1) + renamed(1, "Photos", "Pictures", id: 3)
            + renamed(2, "Pictures/2025", "Pictures/2026", id: 5)
        let rows = [row(1, "Pictures", 1), row(2, "Pictures/2024", 2), row(3, "Pictures/2024/Feb", 3), row(4, "Pictures/2026/Jan", 4)]
        #expect(moves(try plan(events, rows, probe)) == ["2>Pictures/2026", "3>Pictures/2026/Feb"])
        // A stale row there (its folder deleted, the inode reused with another birth) stays.
        let reused = FakeFeedProbe(["Pictures": folder(1), "Pictures/2026": folder(2, 4)])
        #expect(try plan(events, [row(2, "Pictures/2024", 2)], reused).moves.isEmpty)
    }

    @Test func nestedRenamesParentThenChild() throws {
        // parren: Photos renamed Pictures, then 2024 renamed 2025.
        let probe = FakeFeedProbe(["Pictures": folder(1), "Pictures/2025": folder(2), "Pictures/2025/Jan": folder(3)])
        let events = renamed(1, "Photos", "Pictures", id: 1) + renamed(2, "Pictures/2024", "Pictures/2025", id: 3)
        let rows = [row(1, "Photos", 1), row(2, "Photos/2024", 2), row(3, "Photos/2024/Jan", 3)]
        #expect(moves(try plan(events, rows, probe)) == ["1>Pictures", "2>Pictures/2025", "3>Pictures/2025/Jan"])
    }

    @Test func relevanceClosureFindsParrenWithOnlyTheChildsRow() throws {
        let events = renamed(1, "Photos", "Pictures", id: 1) + renamed(2, "Pictures/2024", "Pictures/2025", id: 3)
        // 2024's own paths do not hold the key r/Photos/2024; its rebase through Photos does.
        #expect(FeedFollowing.relevance(entries: events, keys: ["Photos/2024"]) == [1, 2])
        let probe = FakeFeedProbe(["Pictures": folder(1), "Pictures/2025": folder(2)])
        #expect(moves(try plan(events, [row(2, "Photos/2024", 2)], probe)) == ["2>Pictures/2025"])
    }

    @Test func chainAndBack() throws {
        let probe = FakeFeedProbe(["A3": folder(1), "Photos": folder(5)])
        let chain = renamed(1, "A1", "A2", id: 1) + renamed(1, "A2", "A3", id: 3)
        #expect(moves(try plan(chain, [row(1, "A1", 1)], probe)) == ["1>A3"])
        // A window moved the row to tmp; the folder came back.
        let back = renamed(5, "Photos", "tmp", id: 1) + renamed(5, "tmp", "Photos", id: 3)
        #expect(moves(try plan(back, [row(5, "tmp", 5)], probe)) == ["5>Photos"])
        #expect(moves(try plan(back, [row(5, "Photos", 5)], probe)).isEmpty)
    }

    @Test func caseOnlyRenameIsRespelled() throws {
        // A volume that finds "P" at "p": the folder stands at the row's key, spelled otherwise.
        let probe = FakeFeedProbe(["p": folder(1), "p/a": folder(2)])
        probe.ignoreCase()
        probe.spell("P", as: "p")
        probe.spell("P/a", as: "p/a")
        let events = renamed(1, "P", "p", id: 1)
        #expect(moves(try plan(events, [row(1, "P", 1), row(2, "P/a", 2)], probe)) == ["1>p", "2>p/a"])
        // A row at the listed key is in place.
        #expect(moves(try plan(events, [row(1, "p", 1)], probe)).isEmpty)
    }

    @Test func staleMarkWithAReusedInodeIsNotFollowed() throws {
        // Critic F2: Photos/Jan (21) was deleted, a new folder at Archive/Jan was given 21 with
        // another birth; then Archive went to Old and Photos to Archive.
        let probe = FakeFeedProbe(["Old": folder(5), "Old/Jan": folder(21, 50), "Archive": folder(6)])
        let events = renamed(5, "Archive", "Old", id: 1) + renamed(6, "Photos", "Archive", id: 3)
        let result = try plan(events, [row(1, "Photos/Jan", 21), row(2, "Photos", 6)], probe)
        #expect(moves(result) == ["2>Archive"])
        // The same row with an inode-only proof would have reached Old/Jan.
        let sameBirth = FakeFeedProbe(["Old": folder(5), "Old/Jan": folder(21), "Archive": folder(6)])
        #expect(moves(try plan(events, [row(1, "Photos/Jan", 21)], sameBirth)) == ["1>Old/Jan"])
    }

    @Test func reusedInodeBornOneFATTickLaterIsNotFollowed() throws {
        // Measured on FAT32 and FAT16: Jan made, deleted 2.5 s later, a new Jan made 0.5 s after
        // that gets the inode and a birth 2 s later. A folder reads the same birth after a
        // rename or a remount, so one tick apart is another folder.
        let probe = FakeFeedProbe(["Old": folder(5), "Old/Jan": folder(21, 2), "Archive": folder(6)])
        let events = renamed(5, "Archive", "Old", id: 1) + renamed(6, "Photos", "Archive", id: 3)
        let result = try plan(events, [row(1, "Photos/Jan", 21), row(2, "Photos", 6)], probe)
        #expect(moves(result) == ["2>Archive"])
        // exFAT's tick is 10 ms.
        let exfat = FakeFeedProbe(["Old": folder(5), "Old/Jan": folder(21, 0.01), "Archive": folder(6)])
        #expect(moves(try plan(events, [row(1, "Photos/Jan", 21), row(2, "Photos", 6)], exfat)) == ["2>Archive"])
    }

    @Test func planSpellsEveryKeyWithOneMemo() throws {
        // A plan asks for the keys of many folders of one parent: one listing of it for all.
        let probe = FakeFeedProbe(["Q": folder(10), "Q/a": folder(11), "Q/b": folder(12), "Q/c": folder(13)])
        let rows = [row(1, "P", 10), row(2, "P/a", 11), row(3, "P/b", 12), row(4, "P/c", 13)]
        #expect(moves(try plan(renamed(10, "P", "Q", id: 1), rows, probe)) == ["1>Q", "2>Q/a", "3>Q/b", "4>Q/c"])
        let memos = probe.keyMemos
        #expect(!memos.isEmpty)
        #expect(memos.allSatisfy { $0 != nil })
        #expect(Set(memos).count == 1)
    }

    @Test func inodeReusedInTheSameBurstIsNotFollowed() throws {
        // rm X; mkdir Y; mv Y Z: Z has X's inode with another birth.
        let probe = FakeFeedProbe(["Z": folder(7, 30)])
        let result = try plan(renamed(7, "Y", "Z", id: 1), [row(1, "X", 7)], probe)
        #expect(result.moves.isEmpty)
        // Even if the old path were in the burst.
        let through = renamed(7, "X", "Y", id: 1) + renamed(7, "Y", "Z", id: 3)
        #expect(try plan(through, [row(1, "X", 7)], probe).moves.isEmpty)
    }

    @Test func removedBitsOnARenamedFolderAreIgnored() throws {
        // m1's FAT pattern: (A, f) Created|Renamed, then (A2, f) Removed|Renamed.
        let parser = FolderEventParser(mount: "/Volumes/MXST")
        let dir = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag
        let created: UInt32 = 0x100
        var entries: [FolderEvent] = []
        for raw in [
            RawFolderEvent(id: 1, path: "A", flags: dir | created, fileID: 9),
            RawFolderEvent(id: 2, path: "A2", flags: dir | FolderEventParser.removedFlag, fileID: 9),
        ] {
            if case .kept(let entry) = parser.parse(raw, arrival: 0) { entries.append(entry) }
        }
        #expect(entries.count == 2)
        let probe = FakeFeedProbe(["A2": folder(9)])
        #expect(moves(try plan(entries, [row(1, "A", 9)], probe)) == ["1>A2"])
    }

    @Test func subfolderMovedOutEarlierStays() throws {
        // 2024 left Photos before the burst (no event of it); then Photos went to Pictures.
        let probe = FakeFeedProbe(["Pictures": folder(1), "Elsewhere/2024": folder(2)])
        let result = try plan(renamed(1, "Photos", "Pictures", id: 1), [row(1, "Photos", 1), row(2, "Photos/2024", 2)], probe)
        #expect(moves(result) == ["1>Pictures"])
    }

    @Test func placeNotProvableLeavesRows() throws {
        // P went to Q, then on without an event: Q holds nothing.
        let probe = FakeFeedProbe(["Q2": folder(10)])
        let result = try plan(renamed(10, "P", "Q", id: 1), [row(1, "P", 10)], probe)
        #expect(result.moves.isEmpty)
        #expect(result.movers == 0)
    }

    @Test func severalPlacesLeaveTheRow() throws {
        // Two folders left A, for B and for C, and the stamp of A/x stands below both (the model
        // of a volume that would show one folder at two keys): nothing tells which, so it stays.
        let probe = FakeFeedProbe(["B": folder(1), "C": folder(2), "B/x": folder(5), "C/x": folder(5)])
        let events = renamed(1, "A", "B", id: 1) + renamed(2, "A", "C", id: 3)
        #expect(try plan(events, [row(1, "A/x", 5)], probe).moves.isEmpty)
        // Below one of them only: it goes there.
        probe.set("C/x", nil)
        #expect(moves(try plan(events, [row(1, "A/x", 5)], probe)) == ["1>B/x"])
    }

    @Test func destinationRowOfTheSameFolderWins() throws {
        let probe = FakeFeedProbe(["Q": folder(10)])
        let result = try plan(renamed(10, "P", "Q", id: 1), [row(1, "P", 10)], probe, occupants: ["Q": [FeedOccupant(id: 9, mark: 10)]])
        #expect(result.moves.isEmpty)
        #expect(result.replaced.isEmpty)
    }

    @Test func occupantMarkedForAPlacedMoverIsNeverReplaced() throws {
        // Old Archive's row goes to Photos, where a row of old Photos (a mover, now at Archive)
        // sits without a birth: that folder is alive, and its row is never destroyed.
        let probe = FakeFeedProbe(["Archive": folder(1), "Photos": folder(3)])
        let events = renamed(1, "Photos", "tmp", id: 1) + renamed(3, "Archive", "Photos", id: 3) + renamed(1, "tmp", "Archive", id: 5)
        let result = try plan(events, [displaced(0, "Archive", 3)], probe, occupants: ["Photos": [FeedOccupant(id: 7, mark: 1)]])
        #expect(result.moves.isEmpty)
        #expect(result.replaced.isEmpty)
    }

    @Test func twinsRowAtANameListedAlikeIsNeverReplaced() throws {
        let probe = FakeFeedProbe(["Q": folder(10)])
        probe.listAlike("Q")
        let result = try plan(renamed(10, "P", "Q", id: 1), [row(1, "P", 10)], probe, occupants: ["Q": [FeedOccupant(id: 9, mark: 99)]])
        #expect(result.moves.isEmpty)
        #expect(result.replaced.isEmpty)
    }

    @Test func staleRowAtTheDestinationIsReplaced() throws {
        let probe = FakeFeedProbe(["Q": folder(10)])
        for occupant in [FeedOccupant(id: 9, mark: 99), FeedOccupant(id: 9, mark: nil), FeedOccupant(id: 9, mark: -1)] {
            let result = try plan(renamed(10, "P", "Q", id: 1), [row(1, "P", 10)], probe, occupants: ["Q": [occupant]])
            #expect(moves(result) == ["1>Q"])
            #expect(result.replaced == [occupant])
        }
    }

    @Test func twoRowsForOneTargetKeepTheLatest() throws {
        let probe = FakeFeedProbe(["Q": folder(10)])
        let rows = [row(1, "P", 10, updated: 5), displaced(0, "P", 10, updated: 7)]
        #expect(moves(try plan(renamed(10, "P", "Q", id: 1), rows, probe)) == ["d0>Q"])
        let older = [row(1, "P", 10, updated: 9), displaced(0, "P", 10, updated: 7)]
        #expect(moves(try plan(renamed(10, "P", "Q", id: 1), older, probe)) == ["1>Q"])
    }

    @Test func moveIntoATrashIsLeftToTheWindowsRule() throws {
        let probe = FakeFeedProbe([".Trashes/501/P": folder(10)])
        let result = try plan(renamed(10, "P", ".Trashes/501/P", id: 1), [row(1, "P", 10)], probe)
        #expect(result.moves.isEmpty)
        #expect(result.movers == 0)
    }

    @Test func irrelevantRenameTouchesNothing() throws {
        let probe = FakeFeedProbe(["Y": folder(10)])
        let result = try plan(renamed(10, "X", "Y", id: 1), [row(1, "P", 3)], probe)
        #expect(result.relevant == 0)
        #expect(result.moves.isEmpty)
        #expect(probe.calls == 0)
    }

    @Test func cancelStopsThePlanBeforeTheNextLook() throws {
        let probe = FakeFeedProbe(["Q": folder(10), "Q/a": folder(11)])
        let cancel = CancelFlag()
        probe.onCall { made in if made == 1 { cancel.set() } }
        #expect(throws: FeedFollowing.Cancelled.self) {
            try plan(renamed(10, "P", "Q", id: 1), [row(1, "P", 10), row(2, "P/a", 11)], probe, cancel: cancel)
        }
        // The look that set the flag was the last one.
        #expect(probe.calls == 2)
    }
}
