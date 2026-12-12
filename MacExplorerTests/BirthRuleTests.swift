import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// The lead's rule (a) of the follow round: an inode alone never proves a folder on FAT or
/// exFAT. FAT gives a deleted folder's inode to the next folder made, anywhere on the volume;
/// the birth time tells the two apart. Every place that places, adopts, follows or keeps a row by
/// its mark compares the row's birth (`made_for_birth`) with the folder's when both are known.
///
/// The scratch volume is APFS, which never gives an inode twice. A folder made with a freed
/// inode is modelled from the other side: the row (or the identity a window still holds) is
/// given the inode of the folder standing there now with a birth one FAT tick (2 s) earlier,
/// as the deleted folder's would be.
@Suite("A folder made with a freed inode is another folder")
@MainActor
struct BirthRuleTests {
    let scratch: Scratch
    let home: String

    init() throws {
        scratch = try Scratch()
        home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
    }

    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    /// `lstat`'s birth time of the folder at `relative`, in seconds.
    private func birth(_ relative: String) throws -> Double {
        var info = stat()
        try #require(lstat(scratch.url(relative).path, &info) == 0)
        return Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
    }

    /// The folder at `relative` as a window on a listed volume finds it: with its birth, as
    /// `FolderIdentity.resolve` reads it. `shift`: the identity of an earlier folder with the
    /// same inode, born that many seconds away (a window still holding a deleted folder).
    private func listed(_ relative: String, shift: Double = 0) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true, foundBirth: .init(try birth(relative) + shift))
    }

    /// A place where no folder stands, on the scratch folder's volume.
    private func place(_ relative: String) throws -> FolderIdentity {
        let root = try scratch.identity("")
        return FolderIdentity(
            key: FolderKey(volume: root.key.volume, path: root.key.path + "/" + relative), url: scratch.url(relative),
            inode: 0, volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false, keyedByListing: true)
    }

    private func key(_ relative: String) throws -> String { try scratch.identity("").key.path + "/" + relative }

    private func textSize(_ size: Int) -> FolderViewOverrides {
        var overrides = FolderViewOverrides()
        overrides.textSize = size
        return overrides
    }

    /// A row keyed by path at `relative`, written behind the store's back.
    /// `offset`: the UTC offset the row's birth was read in (`made_for_offset`), nil for none.
    private func insert(_ relative: String, textSize: Int, mark: UInt64?, birth: Double?, offset: Int? = nil) throws {
        // The file and its table, as the store makes them.
        _ = try openStore()
        let volume = try scratch.identity("").key.volume
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth, made_for_offset)
            VALUES ('\(volume)', NULL, '\(try key(relative))', '{"textSize":\(textSize)}', 1,
                \(mark.map { String(Int64(bitPattern: $0)) } ?? "NULL"), \(birth.map { String($0) } ?? "NULL"),
                \(offset.map { String($0) } ?? "NULL"))
            """)
    }

    /// The row at `relative`: its text size, mark and birth ("NULL" for a null).
    private func row(_ relative: String) throws -> [String]? {
        try sql(
            "SELECT json_extract(settings, '$.textSize'), made_for, made_for_birth FROM folder_views WHERE path = '\(try key(relative))'"
        ).first
    }

    @discardableResult
    private func sql(_ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw CocoaError(.fileWriteUnknown) }
            rows.append(
                (0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_type(statement, column) == SQLITE_NULL
                        ? "NULL" : String(cString: sqlite3_column_text(statement, column))
                })
        }
        return rows
    }

    // MARK: Reads (B2, B3)

    /// A row made for an earlier folder with this inode, born a tick earlier: refused.
    @Test func aRowMadeForAnEarlierFolderWithTheInodeIsRefused() throws {
        try scratch.makeFolder("r/A")
        let a = try listed("r/A")
        try insert("r/A", textSize: 15, mark: a.inode, birth: try birth("r/A") - 2)
        let store = try openStore()
        #expect(store.overrides(for: a).textSize == nil)
        // Its own birth: given.
        try sql("UPDATE folder_views SET made_for_birth = \(try birth("r/A"))")
        #expect(try openStore().overrides(for: a).textSize == 15)
    }

    /// The cache gives no folder what it holds for an earlier one with the same inode.
    @Test func theCacheKeepsAFolderAndAnEarlierOneWithItsInodeApart() throws {
        try scratch.makeFolder("r/A")
        let store = try openStore()
        store.update(try listed("r/A")) { $0.textSize = 16 }
        #expect(store.overrides(for: try listed("r/A")).textSize == 16)
        // The window still holding the folder deleted before this one was made.
        #expect(store.overrides(for: try listed("r/A", shift: -2)).textSize == nil)
    }

    /// FAT reads a birth in the Mac's UTC offset of the moment it is read: a change of time zone
    /// or of summer time moves it by exactly that change [measured: `mxspike-fatdot.py`]. The row
    /// keeps the offset its birth was read in (`made_for_offset`, schema 7): that one shift is
    /// the same folder.
    @Test(arguments: [3600, -3600, 1800, 2700, 7200])
    func aBirthMovedByTheChangeOfOffsetIsTheSameFolder(change: Int) throws {
        try scratch.makeFolder("r/A")
        let a = try listed("r/A")
        let now = FolderIdentity.utcOffsetNow()
        // Read when the offset was `change` seconds less: one local time, `change` seconds later in UTC.
        try insert("r/A", textSize: 15, mark: a.inode, birth: try birth("r/A") + Double(change), offset: now - change)
        #expect(try openStore().overrides(for: a).textSize == 15)
    }

    /// Follow re-check R1: a folder made with a freed inode a whole number of quarter hours after
    /// the deleted one, the offset unchanged, is another folder [FAT16 and FAT32, 10 of 10: the
    /// quarter-hour tolerance gave it the deleted folder's settings].
    @Test(arguments: [900.0, -900, 1800, 2700, 3600, -3600, 7200])
    func aBirthWholeQuarterHoursAwayInOneOffsetIsAnotherFolder(shift: Double) throws {
        try scratch.makeFolder("r/A")
        let a = try listed("r/A")
        let now = FolderIdentity.utcOffsetNow()
        try insert("r/A", textSize: 15, mark: a.inode, birth: try birth("r/A") + shift, offset: now)
        #expect(try openStore().overrides(for: a).textSize == nil)
        // Kept without an offset: compared exactly.
        try sql("UPDATE folder_views SET made_for_offset = NULL")
        #expect(try openStore().overrides(for: a).textSize == nil)
        // The offset changed, but not by the shift.
        try sql("UPDATE folder_views SET made_for_offset = \(now - Int(shift) - 900)")
        #expect(try openStore().overrides(for: a).textSize == nil)
        // The same birth: given, whatever the offset kept.
        try sql("UPDATE folder_views SET made_for_birth = \(try birth("r/A")), made_for_offset = \(now - 3600)")
        #expect(try openStore().overrides(for: a).textSize == 15)
    }

    /// A birth recorded now is kept with the offset of now.
    @Test func aBirthRecordedIsKeptWithTheOffsetOfNow() throws {
        try scratch.makeFolder("r/A")
        let a = try listed("r/A")
        try insert("r/A", textSize: 15, mark: nil, birth: nil)
        let store = try openStore()
        FolderIdentity.$utcOffsetForTesting.withValue(-14_400) {
            #expect(store.overrides(for: a).textSize == 15)
        }
        #expect(
            try sql("SELECT made_for, made_for_birth IS NOT NULL, made_for_offset FROM folder_views")
                == [[String(Int64(bitPattern: a.inode)), "1", "-14400"]])
    }

    @Test func sameBirthAndItsSQLAgree() throws {
        var db: OpaquePointer?
        try #require(sqlite3_open(":memory:", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        SQLiteConnection.addFunctions(try #require(db))
        var statement: OpaquePointer?
        try #require(
            sqlite3_prepare_v2(db, "SELECT " + FolderIdentity.birthAllowsSQL("?1", "?2", "?3"), -1, &statement, nil)
                == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        let base = 1_733_000_000.25
        // (read minus kept, offset now minus offset kept, same folder)
        let cases: [(Double, Int?, Bool)] = [
            (0, 0, true), (0.0005, 0, true), (0.01, 0, false), (1, 0, false), (2, 0, false), (900, 0, false),
            (1800, 0, false), (3600, 0, false), (-3600, 0, false), (0, nil, true), (3600, nil, false),
            (-3600, 3600, true), (3600, -3600, true), (-1800, 1800, true), (-3600.0005, 3600, true),
            (-3601, 3600, false), (-3600, 1800, false), (3600, 3600, false), (0, 3600, true), (-7200, 7200, true),
            (-900, 3600, false),
        ]
        let now = 7200
        FolderIdentity.$utcOffsetForTesting.withValue(now) {
            for (apart, change, same) in cases {
                let kept = change.map { now - $0 }
                let read = base + apart
                #expect(FolderIdentity.sameBirth(base, keptAt: kept, read, readAt: now) == same, "\(apart) \(String(describing: change))")
                #expect(FolderIdentity.birthAllows(base, keptAt: kept, read) == same, "\(apart)")
                sqlite3_reset(statement)
                sqlite3_bind_double(statement, 1, base)
                if let kept { sqlite3_bind_int64(statement, 2, Int64(kept)) } else { sqlite3_bind_null(statement, 2) }
                sqlite3_bind_double(statement, 3, read)
                #expect(sqlite3_step(statement) == SQLITE_ROW)
                #expect((sqlite3_column_int(statement, 0) != 0) == same, "SQL \(apart) \(String(describing: change))")
            }
        }
        // Read in one offset: exact.
        #expect(FolderIdentity.sameBirth(base, base + 0.0005))
        #expect(!FolderIdentity.sameBirth(base, base + 900))
        // A birth not known allows any.
        #expect(FolderIdentity.birthAllows(nil, base))
        #expect(FolderIdentity.birthAllows(base, nil))
        #expect(FolderIdentity.birthAllows(nil, keptAt: 0, base))
    }

    // MARK: Writes through a window's identity (Restore to Defaults, its Undo and Redo)

    /// Sticks F1: the window still holds the deleted folder (its undo of Restore to Defaults);
    /// the folder made since with its inode has a choice of its own. The undo writes nothing.
    @Test func undoOfRestoreWritesNothingOnAFolderMadeWithItsInode() throws {
        try scratch.makeFolder("r/A")
        let store = try openStore()
        store.update(try listed("r/A")) { $0.textSize = 16 }
        store.set(textSize(14), for: try listed("r/A", shift: -2))
        store.discardCache()
        #expect(store.overrides(for: try listed("r/A")).textSize == 16)
        #expect(try row("r/A")?.first == "16")
    }

    /// Restore to Defaults in the window still holding the deleted folder: the row of the folder
    /// made since with its inode stays.
    @Test func restoreOfTheDeletedFolderLeavesTheRowOfTheFolderMadeWithItsInode() throws {
        try scratch.makeFolder("r/A")
        let store = try openStore()
        store.update(try listed("r/A")) { $0.textSize = 16 }
        store.set(FolderViewOverrides(), for: try listed("r/A", shift: -2))
        store.discardCache()
        #expect(store.overrides(for: try listed("r/A")).textSize == 16)
    }

    // MARK: What windows tell (B9, W1, W2)

    /// B9: a deletion told late (the note of the earlier folder) leaves the mark of the folder
    /// made since with its inode. Its own deletion clears it.
    @Test func aLateDeletionLeavesTheMarkOfTheFolderMadeWithItsInode() throws {
        try scratch.makeFolder("r/A")
        let store = try openStore()
        let a = try listed("r/A")
        store.update(a) { $0.textSize = 16 }
        func gone(_ birth: Double) -> FolderSettingsStore.Departure {
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: nil, deleted: true, birth: birth)
        }
        store.foldersGone([gone(try birth("r/A") - 2)])
        #expect(try row("r/A")?[1] == String(Int64(a.inode)))
        store.foldersGone([gone(try birth("r/A"))])
        #expect(try row("r/A")?[1] == "NULL")
    }

    /// W1: a move told late (the window held the earlier folder, which went from A to B and
    /// was deleted there) leaves at A the row of the folder made since at A with its inode.
    @Test func aLateMoveLeavesTheRowOfTheFolderMadeWithItsInode() throws {
        try scratch.makeFolder("r/A")
        let store = try openStore()
        store.update(try listed("r/A")) { $0.textSize = 16 }
        let earlier = try listed("r/A", shift: -2)
        let departure = FolderSettingsStore.Departure(
            key: earlier.key, inode: earlier.inode, mount: earlier.volumeRootPath, seenThereAt: nil, birth: earlier.birth)
        store.foldersMoved([(earlier, try place("r/B"))], seen: [departure])
        #expect(try row("r/A")?.first == "16")
        #expect(try row("r/B") == nil)
    }

    /// W2: a window's move onto a row marked for an earlier folder with the same inode keeps
    /// that row for the feed (it is another folder's), as one with another inode.
    @Test func aMoveOntoTheRowOfAnEarlierFolderWithTheInodeKeepsIt() throws {
        try scratch.makeFolder("r/A")
        let store = try openStore()
        let a = try listed("r/A")
        store.setFeedFollowing(a.key.volume, true)
        store.update(a) { $0.textSize = 15 }
        try insert("r/B", textSize: 12, mark: a.inode, birth: try birth("r/A") - 2)
        try scratch.move("r/A", to: "r/B")
        store.foldersMoved([(a, try listed("r/B"))])
        #expect(try row("r/B")?.first == "15")
        #expect(store.displacedRows(on: a.key.volume).map(\.key) == [try key("r/B")])
    }

    // MARK: Apply to Subfolders, its Undo and Redo

    private func scan(_ source: FolderIdentity) throws -> SubfolderScan {
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        return try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
    }

    /// A row at a subfolder's path marked for an earlier folder with its inode is another
    /// folder's: a fresh Apply settles it and gives the subfolder a row of its own.
    @Test func applySettlesTheRowOfAnEarlierFolderWithTheInode() async throws {
        try scratch.makeFolder("r/T")
        let store = try openStore()
        let source = try listed("r")
        store.update(source) { $0.textSize = 15 }
        let t = try listed("r/T")
        try insert("r/T", textSize: 11, mark: t.inode, birth: try birth("r/T") - 2)
        let record = try await store.applyViewOptions(store.overrides(for: source), to: try scan(source).targets, on: source)
        #expect(record.settled == 1)
        let found = try #require(try row("r/T"))
        #expect(found[0] == "15")
        #expect(found[1] == String(Int64(t.inode)))
        #expect(abs((Double(found[2]) ?? 0) - (try birth("r/T"))) < 0.001)
    }

    /// Undo of Apply leaves a row that a folder made since with the subfolder's inode wrote,
    /// even with what Apply wrote in it.
    @Test func undoOfApplyLeavesTheRowOfAFolderMadeWithTheInode() async throws {
        try scratch.makeFolder("r/T")
        let store = try openStore()
        let source = try listed("r")
        store.update(source) { $0.textSize = 15 }
        store.update(try listed("r/T")) { $0.textSize = 11 }
        let record = try await store.applyViewOptions(store.overrides(for: source), to: try scan(source).targets, on: source)
        #expect(try row("r/T")?.first == "15")
        // T deleted; a folder made at its place with its inode wrote the same choice.
        try sql("UPDATE folder_views SET made_for_birth = made_for_birth + 2 WHERE path = '\(try key("r/T"))'")
        try await store.revert(record)
        #expect(try row("r/T")?.first == "15")
    }

    /// Re-check (R23): the same for a row Apply inserted (the subfolder had none): its undo
    /// leaves it once a folder made since with the inode wrote the same choice there.
    @Test func undoOfApplyLeavesTheInsertedRowOfAFolderMadeWithTheInode() async throws {
        try scratch.makeFolder("r/T")
        let store = try openStore()
        let source = try listed("r")
        store.update(source) { $0.textSize = 15 }
        let record = try await store.applyViewOptions(store.overrides(for: source), to: try scan(source).targets, on: source)
        #expect(try row("r/T")?.first == "15")
        try sql("UPDATE folder_views SET made_for_birth = made_for_birth + 2 WHERE path = '\(try key("r/T"))'")
        try await store.revert(record)
        #expect(try row("r/T")?.first == "15")
    }

    /// Redo of Apply gives nothing to a row that a folder made since with the subfolder's inode
    /// wrote: it cannot tell which folder stands there now.
    @Test func redoOfApplyLeavesTheRowOfAFolderMadeWithTheInode() async throws {
        try scratch.makeFolder("r/T")
        let store = try openStore()
        let source = try listed("r")
        store.update(source) { $0.textSize = 15 }
        let t = try listed("r/T")
        let record = try await store.applyViewOptions(store.overrides(for: source), to: try scan(source).targets, on: source)
        try await store.revert(record)
        try sql("DELETE FROM folder_views WHERE path = '\(try key("r/T"))'")
        try insert("r/T", textSize: 12, mark: t.inode, birth: try birth("r/T") + 2)
        _ = try await store.reapply(record)
        #expect(try row("r/T")?.first == "12")
    }

    // MARK: The feed (B17, B18)

    /// B18 (sticks F1): a folder kept for an undo is followed by the feed only to a place where
    /// `lstat` finds its inode and its birth.
    @Test func aKeptFolderIsNotFollowedToAFolderMadeWithItsInode() async throws {
        let probe = FakeFeedProbe()
        let rig = try await FeedRig(scratch, probe: probe, clock: FakeFeedClock())
        func kept(born birth: Double) throws -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: rig.volume, path: try rig.key("r/Q")), url: scratch.url("r/Q"), inode: 10,
                volumeRootPath: rig.mount, supportsPersistentIDs: false, keyedByListing: true, foundBirth: .init(birth))
        }
        let mark = rig.store.pathKeyedMoveMark
        rig.source.rename(10, try rig.key("r/Q"), try rig.key("r/Q2"))
        probe.set(try rig.key("r/Q2"), FeedStamp(inode: 10, birth: 102))
        #expect(rig.store.folder(try kept(born: 100), followedSince: mark)?.key.path == (try rig.key("r/Q")))
        #expect(rig.store.folder(try kept(born: 102), followedSince: mark)?.key.path == (try rig.key("r/Q2")))
    }

    /// Re-check 3, code F7: B18 compares the kept folder's birth in the offset it was read in. A
    /// birth read an hour away (a change of summer time since; FAT reads it moved by the change)
    /// is the same folder's, and the folder is followed.
    @Test func aKeptFolderWhoseBirthWasReadInAnotherOffsetIsFollowed() async throws {
        let probe = FakeFeedProbe()
        let rig = try await FeedRig(scratch, probe: probe, clock: FakeFeedClock())
        // Read when the offset was an hour less: one local time with the birth read now.
        let kept = FolderIdentity(
            key: FolderKey(volume: rig.volume, path: try rig.key("r/Q")), url: scratch.url("r/Q"), inode: 10,
            volumeRootPath: rig.mount, supportsPersistentIDs: false, keyedByListing: true,
            foundBirth: .init(100 + 3600, offset: FolderIdentity.utcOffsetNow() - 3600))
        let mark = rig.store.pathKeyedMoveMark
        rig.source.rename(10, try rig.key("r/Q"), try rig.key("r/Q2"))
        probe.set(try rig.key("r/Q2"), FeedStamp(inode: 10, birth: 100))
        #expect(rig.store.folder(kept, followedSince: mark)?.key.path == (try rig.key("r/Q2")))
        // In one offset the hour is another folder's birth.
        var other = kept
        other.foundBirth = .init(100 + 3600, offset: FolderIdentity.utcOffsetNow())
        #expect(rig.store.folder(other, followedSince: mark)?.key.path == (try rig.key("r/Q")))
    }

    /// The planner takes a birth moved by an hour for the same folder when the row's birth was
    /// read in an offset an hour away (a change of summer time): the row follows it. In one
    /// offset the hour is another folder [follow re-check R1].
    @Test func planFollowsAFolderWhoseBirthMovedByAnHour() throws {
        let probe = FakeFeedProbe(["A2": FeedStamp(inode: 9, birth: 100 + 3600)])
        func plan(_ row: FeedRow, _ probe: FakeFeedProbe) throws -> [String] {
            let result = FolderIdentity.$utcOffsetForTesting.withValue(0) {
                try? FeedFollowing.plan(entries: renamed(9, "A", "A2", id: 10), rows: [row], probe: probe, cancel: CancelFlag()) {
                    _ in []
                }
            }
            return try #require(result).moves.map(\.to)
        }
        // Read when the offset was an hour more: the same local time.
        #expect(try plan(FeedRow(source: .row(1), key: "A", mark: 9, birth: 100, offset: 3600, updated: 1), probe) == ["A2"])
        // Read in the offset of now, or in an unknown one: another folder.
        #expect(try plan(FeedRow(source: .row(1), key: "A", mark: 9, birth: 100, offset: 0, updated: 1), probe).isEmpty)
        #expect(try plan(FeedRow(source: .row(1), key: "A", mark: 9, birth: 100, updated: 1), probe).isEmpty)
        // One tick off: another folder.
        let other = FakeFeedProbe(["A2": FeedStamp(inode: 9, birth: 102)])
        #expect(try plan(FeedRow(source: .row(1), key: "A", mark: 9, birth: 100, offset: 3600, updated: 1), other).isEmpty)
    }

    // MARK: Trash (rule b)

    /// A folder in a Trash takes no row without a mark left at its key: it was moved there,
    /// never made there again.
    @Test func aFolderInATrashIsRefusedARowWithoutAMark() throws {
        try scratch.makeFolder("r/.Trashes/501/P")
        try scratch.makeFolder("r/Q")
        try insert("r/.Trashes/501/P", textSize: 15, mark: nil, birth: nil)
        try insert("r/Q", textSize: 14, mark: nil, birth: nil)
        let store = try openStore()
        #expect(store.overrides(for: try listed("r/.Trashes/501/P")).textSize == nil)
        #expect(store.overrides(for: try listed("r/Q")).textSize == 14)
    }

    /// B17 gives no mark to a row without one in a Trash.
    @Test func earlyMarkingSkipsARowInATrash() async throws {
        try scratch.makeFolder("r/.Trash/P")
        try scratch.makeFolder("r/Q")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        try rig.insert("r/.Trash/P", textSize: 15, mark: nil, birth: nil)
        try rig.insert("r/Q", textSize: 14, mark: nil, birth: nil)
        try await rig.startAndReplay()
        let rows = try rig.rows()
        #expect(rows["r/.Trash/P"]?.mark == nil)
        #expect(rows["r/Q"]?.mark == Int64(try rig.inode("r/Q")))
    }

    /// On a volume that keeps inodes (APFS, the scratch volume): a folder moved into a Trash
    /// does not adopt the row a folder emptied from the Trash left at its place.
    @Test func aFolderMovedIntoATrashAdoptsNoRowLeftThere() throws {
        try scratch.makeFolder(".Trash/X")
        try scratch.makeFolder("Y")
        let store = try openStore()
        store.update(try scratch.identity(".Trash/X")) { $0.textSize = 15 }
        try FileManager.default.removeItem(at: scratch.url(".Trash/X"))
        try scratch.move("Y", to: ".Trash/X")
        store.discardCache()
        #expect(store.overrides(for: try scratch.identity(".Trash/X")).textSize == nil)
        // Elsewhere a folder made again at a vanished folder's place still adopts its row.
        try scratch.makeFolder("Z")
        store.update(try scratch.identity("Z")) { $0.textSize = 13 }
        try FileManager.default.removeItem(at: scratch.url("Z"))
        try scratch.makeFolder("Z")
        store.discardCache()
        #expect(store.overrides(for: try scratch.identity("Z")).textSize == 13)
    }
}
