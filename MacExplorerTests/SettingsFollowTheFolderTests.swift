import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// A folder's settings belong to that folder, not to its name: they follow it through renames
/// and moves, and stay with a name only when the folder that had it is gone.
@Suite("Settings follow the folder")
struct SettingsFollowTheFolderTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    @Test(arguments: [true, false])
    func newFolderTakingARenamedFoldersNameDoesNotTakeItsSettings(newFolderOpensFirst: Bool) throws {
        try scratch.makeFolder("Projects")
        do {
            let store = try openStore()
            store.update(try scratch.identity("Projects")) { $0.layout = .thumbnails }
            store.close()
        }
        try scratch.move("Projects", to: "Projects 2025")
        try scratch.makeFolder("Projects")

        let store = try openStore()
        if newFolderOpensFirst {
            #expect(store.settings(for: try scratch.identity("Projects")) == .defaults)
            #expect(store.settings(for: try scratch.identity("Projects 2025")).layout == .thumbnails)
        } else {
            #expect(store.settings(for: try scratch.identity("Projects 2025")).layout == .thumbnails)
            #expect(store.settings(for: try scratch.identity("Projects")) == .defaults)
        }
        store.close()
        let reopened = try openStore()
        #expect(reopened.settings(for: try scratch.identity("Projects 2025")).layout == .thumbnails)
        #expect(reopened.settings(for: try scratch.identity("Projects")) == .defaults)
    }

    @Test func folderRenamedOntoADeletedFoldersNameKeepsItsOwnSettings() throws {
        try scratch.makeFolder("Report")
        try scratch.makeFolder("Draft")
        do {
            let store = try openStore()
            store.update(try scratch.identity("Report")) { $0.layout = .thumbnails }
            store.update(try scratch.identity("Draft")) { $0.sortKey = .dateModified }
            store.close()
        }
        try FileManager.default.removeItem(at: scratch.url("Report"))
        try scratch.move("Draft", to: "Report")

        let store = try openStore()
        let settings = store.settings(for: try scratch.identity("Report"))
        #expect(settings.sortKey == .dateModified)
        #expect(settings.layout == .list)
    }

    @Test func aVisitedNameDoesNotHideAFolderRenamedOntoIt() throws {
        try scratch.makeFolder("Inbox")
        try scratch.makeFolder("Mail")
        let store = try openStore()
        store.update(try scratch.identity("Mail")) {
            $0.layout = .thumbnails
            $0.sortKey = .size
        }
        #expect(store.settings(for: try scratch.identity("Inbox")) == .defaults)  // visited, now cached
        try scratch.move("Inbox", to: "Inbox old")
        try scratch.move("Mail", to: "Inbox")

        let settings = store.settings(for: try scratch.identity("Inbox"))
        #expect(settings.layout == .thumbnails)
        #expect(settings.sortKey == .size)
        #expect(store.settings(for: try scratch.identity("Inbox old")) == .defaults)
    }

    @Test func caseOnlyRenameKeepsTheFoldersAndItsSubfoldersSettings() throws {
        try scratch.makeFolder("Photos/Trips")
        do {
            let store = try openStore()
            store.update(try scratch.identity("Photos")) { $0.layout = .thumbnails }
            store.update(try scratch.identity("Photos/Trips")) { $0.thumbnailSize = 64 }
            store.close()
        }
        try scratch.move("Photos", to: "photos")

        let store = try openStore()
        let renamed = try scratch.identity("photos")
        #expect(renamed.key.path.hasSuffix("/photos"))
        #expect(store.settings(for: renamed).layout == .thumbnails)
        #expect(store.settings(for: try scratch.identity("photos/Trips")).thumbnailSize == 64)
        #expect(store.storedFolderCount == 2)
    }

    @Test func renamingBackSeesTheLatestChoice() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        try scratch.move("A", to: "B")
        store.update(try scratch.identity("B")) { $0.layout = .list }
        try scratch.move("B", to: "A")
        #expect(store.settings(for: try scratch.identity("A")).layout == .list)
    }

    @Test func folderInTheTrashCountsAsGone() throws {
        try scratch.makeFolder("A")
        try scratch.makeFolder("Volume/.Trashes/501")
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        try scratch.move("A", to: "Volume/.Trashes/501/A")
        try scratch.makeFolder("A")
        store.discardCache()
        #expect(store.settings(for: try scratch.identity("A")).layout == .thumbnails)
    }

    @Test func folderMadeAgainAfterARenameKeepsTheSettingsOfItsLatestName() throws {
        try scratch.makeFolder("Old/Sub")
        let store = try openStore()
        store.update(try scratch.identity("Old")) { $0.layout = .thumbnails }
        store.update(try scratch.identity("Old/Sub")) { $0.sortKey = .kind }
        try scratch.move("Old", to: "New")
        #expect(store.settings(for: try scratch.identity("New")).layout == .thumbnails)  // stored path now "New"

        // Made again under the new names: the settings stay with the names the user knows.
        try FileManager.default.removeItem(at: scratch.url("New"))
        try scratch.makeFolder("New/Sub")
        store.discardCache()
        #expect(store.settings(for: try scratch.identity("New")).layout == .thumbnails)
        #expect(store.settings(for: try scratch.identity("New/Sub")).sortKey == .kind)
        // And the old names are free.
        try scratch.makeFolder("Old/Sub")
        #expect(store.settings(for: try scratch.identity("Old")) == .defaults)
        #expect(store.settings(for: try scratch.identity("Old/Sub")) == .defaults)
    }

    @Test func newFolderAtARenamedFoldersPathKeepsItsOwnSubfolderChoices() throws {
        try scratch.makeFolder("A/Sub")
        let store = try openStore()
        store.update(try scratch.identity("A/Sub")) { $0.layout = .thumbnails }
        try scratch.move("A", to: "B")
        try scratch.makeFolder("A/Sub")
        store.update(try scratch.identity("A/Sub")) { $0.sortKey = .size }
        // Opening B updates stored paths under it; the new A/Sub's row must stay where it is.
        #expect(store.settings(for: try scratch.identity("B")) == .defaults)
        store.discardCache()
        #expect(store.settings(for: try scratch.identity("B/Sub")).layout == .thumbnails)
        let newSub = store.settings(for: try scratch.identity("A/Sub"))
        #expect(newSub.sortKey == .size)
        #expect(newSub.layout == .list)
    }

    @Test func startupDiskRootAndDataVolumeRootHaveDifferentKeys() throws {
        let root = try #require(FolderIdentity.resolve(URL(fileURLWithPath: "/")))
        let data = try #require(FolderIdentity.resolve(URL(fileURLWithPath: "/System/Volumes/Data")))
        #expect(root.key == FolderKey(volume: "boot", path: ""))
        #expect(data.key == FolderKey(volume: "boot", path: "System/Volumes/Data"))
    }

    @Test func versionOneDatabaseIsCarriedOver() throws {
        try scratch.makeFolder("A")
        let folder = try scratch.identity("A")
        var db: OpaquePointer?
        #expect(sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK)
        let sql = """
            CREATE TABLE folder_settings(volume TEXT NOT NULL, path TEXT NOT NULL, settings TEXT NOT NULL,
                inode INTEGER, updated REAL NOT NULL, PRIMARY KEY (volume, path)) WITHOUT ROWID;
            INSERT INTO folder_settings VALUES ('\(folder.key.volume)', '\(folder.key.path)', '{"layout":"thumbnails"}', \(Int64(bitPattern: folder.inode)), 1);
            PRAGMA user_version = 1;
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let store = try openStore()
        #expect(store.settings(for: folder).layout == .thumbnails)
        #expect(store.storedFolderCount == 1)
    }

    // MARK: Second review

    @Test func settingsStillApplyWhenTheMovedPathCannotBeRecorded() throws {
        try scratch.makeFolder("A")
        do {
            let store = try openStore()
            store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
            store.close()
        }
        try scratch.move("A", to: "B")
        // Another connection holds the write lock, so updating B's stored path fails.
        var other: OpaquePointer?
        #expect(sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &other) == SQLITE_OK)
        #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        let store = try openStore()
        #expect(store.settings(for: try scratch.identity("B")).layout == .thumbnails)
        sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
        sqlite3_close(other)
        store.update(try scratch.identity("B")) { $0.sortKey = .size }
        store.close()
        let reopened = try openStore()
        let settings = reopened.settings(for: try scratch.identity("B"))
        #expect(settings.layout == .thumbnails)
        #expect(settings.sortKey == .size)
    }

    @Test func subfolderMadeAgainUnderARenamedParentKeepsItsSettings() throws {
        try scratch.makeFolder("P/C")
        let store = try openStore()
        store.update(try scratch.identity("P/C")) { $0.layout = .thumbnails }
        try scratch.move("P", to: "Q")  // P has no settings of its own
        #expect(store.settings(for: try scratch.identity("Q")) == .defaults)
        try FileManager.default.removeItem(at: scratch.url("Q/C"))
        try scratch.makeFolder("Q/C")  // a build folder made again, say
        store.discardCache()
        #expect(store.settings(for: try scratch.identity("Q/C")).layout == .thumbnails)
    }

    @Test func newFolderAtAPathLeftByAMovedTreeDoesNotTakeADeletedSubfoldersSettings() throws {
        try scratch.makeFolder("Old/Sub")
        let store = try openStore()
        store.update(try scratch.identity("Old/Sub")) { $0.layout = .thumbnails }
        try scratch.move("Old", to: "New")
        try FileManager.default.removeItem(at: scratch.url("New/Sub"))
        try scratch.makeFolder("Old/Sub")
        store.discardCache()
        #expect(store.settings(for: try scratch.identity("Old/Sub")) == .defaults)
    }

    @Test func visitedFolderRenamedOntoAVanishedFoldersNameTakesItsSettingsAtOnce() throws {
        try scratch.makeFolder("Report")
        try scratch.makeFolder("untitled folder")
        let store = try openStore()
        store.update(try scratch.identity("Report")) { $0.layout = .thumbnails }
        #expect(store.settings(for: try scratch.identity("untitled folder")) == .defaults)
        try FileManager.default.removeItem(at: scratch.url("Report"))
        try scratch.move("untitled folder", to: "Report")
        #expect(store.settings(for: try scratch.identity("Report")).layout == .thumbnails)
        store.close()
        #expect(try openStore().settings(for: try scratch.identity("Report")).layout == .thumbnails)
    }

    /// FAT and exFAT volumes have no persistent inodes; their rows are keyed by path.
    private func pathKeyed(_ identity: FolderIdentity) -> FolderIdentity {
        FolderIdentity(
            key: identity.key, url: identity.url, inode: identity.inode, volumeRootPath: identity.volumeRootPath,
            supportsPersistentIDs: false)
    }

    @Test func pathKeyedFolderFollowedByItsWindowKeepsItsSettings() throws {
        try scratch.makeFolder("DCIM/100CANON")
        let store = try openStore()
        let old = pathKeyed(try scratch.identity("DCIM"))
        store.update(old) { $0.layout = .thumbnails }
        store.update(pathKeyed(try scratch.identity("DCIM/100CANON"))) { $0.thumbnailSize = 256 }
        try scratch.move("DCIM", to: "Photos é")
        let new = pathKeyed(try scratch.identity("Photos é"))
        #expect(store.settings(for: new) == .defaults)  // no inode to follow
        store.folder(old, movedTo: new)
        #expect(store.settings(for: new).layout == .thumbnails)
        #expect(store.settings(for: pathKeyed(try scratch.identity("Photos é/100CANON"))).thumbnailSize == 256)
        #expect(store.storedFolderCount == 2)
    }

    @Test func versionOneRowOnAPathKeyedVolumeIsStillFound() throws {
        try scratch.makeFolder("Card")
        let folder = pathKeyed(try scratch.identity("Card"))
        var db: OpaquePointer?
        #expect(sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK)
        let sql = """
            CREATE TABLE folder_settings(volume TEXT NOT NULL, path TEXT NOT NULL, settings TEXT NOT NULL,
                inode INTEGER, updated REAL NOT NULL, PRIMARY KEY (volume, path)) WITHOUT ROWID;
            INSERT INTO folder_settings VALUES ('\(folder.key.volume)', '\(folder.key.path)', '{"layout":"thumbnails"}', 3, 1);
            INSERT INTO folder_settings VALUES ('\(folder.key.volume)', 'Elsewhere', '{"sortKey":"size"}', 3, 0);
            PRAGMA user_version = 1;
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let store = try openStore()
        #expect(store.storedFolderCount == 2)  // the row that shared inode 3 is kept by path
        #expect(store.settings(for: folder).layout == .thumbnails)
        store.update(folder) { $0.sortKey = .kind }
        let settings = store.settings(for: folder)
        #expect(settings.layout == .thumbnails)
        #expect(settings.sortKey == .kind)
        #expect(store.storedFolderCount == 2)
    }

    // MARK: Round 3

    /// Two windows on one folder each tell the store about the same rename.
    @Test func pathKeyedMoveToldTwiceKeepsTheSettings() throws {
        try scratch.makeFolder("DCIM/100CANON")
        let store = try openStore()
        let old = pathKeyed(try scratch.identity("DCIM"))
        store.update(old) { $0.layout = .thumbnails }
        store.update(pathKeyed(try scratch.identity("DCIM/100CANON"))) { $0.thumbnailSize = 256 }
        try scratch.move("DCIM", to: "Photos")
        let new = pathKeyed(try scratch.identity("Photos"))
        store.folder(old, movedTo: new)
        store.folder(old, movedTo: new)
        #expect(store.settings(for: new).layout == .thumbnails)
        #expect(store.settings(for: pathKeyed(try scratch.identity("Photos/100CANON"))).thumbnailSize == 256)
        #expect(store.storedFolderCount == 2)
    }

    /// One window on a folder and one on its subfolder, whichever sees the rename first.
    @Test(arguments: [false, true])
    func pathKeyedFolderAndSubfolderFollowedInEitherOrder(subfolderFirst: Bool) throws {
        try scratch.makeFolder("DCIM/100CANON")
        try scratch.makeFolder("DCIM/101CANON")
        let store = try openStore()
        let parent = pathKeyed(try scratch.identity("DCIM"))
        let child = pathKeyed(try scratch.identity("DCIM/100CANON"))
        store.update(parent) { $0.layout = .thumbnails }
        store.update(child) { $0.thumbnailSize = 256 }
        store.update(pathKeyed(try scratch.identity("DCIM/101CANON"))) { $0.thumbnailSize = 64 }
        try scratch.move("DCIM", to: "Photos")
        let newParent = pathKeyed(try scratch.identity("Photos"))
        let newChild = pathKeyed(try scratch.identity("Photos/100CANON"))
        if subfolderFirst {
            store.folder(child, movedTo: newChild)
            store.folder(parent, movedTo: newParent)
        } else {
            store.folder(parent, movedTo: newParent)
            store.folder(child, movedTo: newChild)
        }
        #expect(store.settings(for: newParent).layout == .thumbnails)
        #expect(store.settings(for: newChild).thumbnailSize == 256)
        #expect(store.settings(for: pathKeyed(try scratch.identity("Photos/101CANON"))).thumbnailSize == 64)
        #expect(store.storedFolderCount == 3)
    }

    /// Both windows' moves are applied together (the windows gather them before telling the store).
    @Test func pathKeyedFoldersThatSwappedNamesKeepTheirOwnSettings() throws {
        try scratch.makeFolder("A/Inside")
        try scratch.makeFolder("B")
        let store = try openStore()
        let oldA = pathKeyed(try scratch.identity("A"))
        let oldB = pathKeyed(try scratch.identity("B"))
        store.update(oldA) { $0.layout = .thumbnails }
        store.update(pathKeyed(try scratch.identity("A/Inside"))) { $0.sortKey = .kind }
        store.update(oldB) { $0.thumbnailSize = 256 }
        try scratch.move("A", to: "Swap")
        try scratch.move("B", to: "A")
        try scratch.move("Swap", to: "B")
        let nowB = pathKeyed(try scratch.identity("B"))  // the folder that was A
        let nowA = pathKeyed(try scratch.identity("A"))  // the folder that was B
        store.foldersMoved([(oldA, nowB), (oldB, nowA)])
        #expect(store.settings(for: nowB).layout == .thumbnails)
        #expect(store.settings(for: nowB).thumbnailSize == FolderViewSettings.defaults.thumbnailSize)
        #expect(store.settings(for: pathKeyed(try scratch.identity("B/Inside"))).sortKey == .kind)
        #expect(store.settings(for: nowA).thumbnailSize == 256)
        #expect(store.settings(for: nowA).layout == .list)
        #expect(store.storedFolderCount == 3)
    }

    /// Moves seen together (the windows on a volume gather theirs before telling the store) are
    /// made as one: a path goes with the innermost folder that moved at or above it, whatever
    /// the order they are listed in. Here P was renamed Q and its subfolder a renamed b.
    @Test func aPathGoesWithTheInnermostFolderThatMovedAboveIt() {
        let together: [(old: String, new: String)] = [("P", "Q"), ("P/a", "Q/b")]
        for moves in [together, together.reversed()] {
            #expect(FolderPath.moved("P/a/x/y", by: moves) == "Q/b/x/y")
            #expect(FolderPath.moved("P/a", by: moves) == "Q/b")
            #expect(FolderPath.moved("P/ab", by: moves) == "Q/ab")
            #expect(FolderPath.moved("P/c", by: moves) == "Q/c")
            #expect(FolderPath.moved("P", by: moves) == "Q")
            #expect(FolderPath.moved("R/a", by: moves) == nil)
            #expect(FolderPath.following("P/a/x", through: [moves]) == "Q/b/x")
        }
        // Absolute paths, three deep, and two folders that swapped names with a renamed subfolder.
        let deep: [(old: String, new: String)] = [("/V/P/a/c", "/V/Q/b/d"), ("/V/P", "/V/Q"), ("/V/P/a", "/V/Q/b")]
        #expect(FolderPath.moved("/V/P/a/c/x", by: deep) == "/V/Q/b/d/x")
        #expect(FolderPath.moved("/V/P/a/e", by: deep) == "/V/Q/b/e")
        let swapped: [(old: String, new: String)] = [("A", "B"), ("A/in", "B/out"), ("B", "A")]
        #expect(FolderPath.moved("A/in/x", by: swapped) == "B/out/x")
        #expect(FolderPath.moved("B/in/x", by: swapped) == "A/in/x")
        // Told one batch after the other, the later one naming the paths the earlier one made.
        let batches: [[(old: String, new: String)]] = [[("P", "Q")], [("Q/a", "Q/b")]]
        #expect(FolderPath.following("P/a/x", through: batches) == "Q/b/x")
        #expect(FolderPath.following("P/c", through: batches) == "Q/c")
    }

    /// A folder renamed while nobody looked, then deleted: the folder that took its old name was
    /// read while it lived, and keeps showing the defaults after a relaunch too.
    @Test func folderSeenAliveElsewhereIsNotTakenForAVanishedOneLater() throws {
        try scratch.makeFolder("Projects")
        let store = try openStore()
        store.update(try scratch.identity("Projects")) { $0.layout = .thumbnails }
        try scratch.move("Projects", to: "Projects 2025")
        try scratch.makeFolder("Projects")
        #expect(store.settings(for: try scratch.identity("Projects")) == .defaults)
        try FileManager.default.removeItem(at: scratch.url("Projects 2025"))
        #expect(store.settings(for: try scratch.identity("Projects")) == .defaults)
        store.close()
        let reopened = try openStore()
        #expect(reopened.settings(for: try scratch.identity("Projects")) == .defaults)
        // The row now names the place its folder was last found at: made again there, it is
        // the same folder to the user.
        try scratch.makeFolder("Projects 2025")
        #expect(reopened.settings(for: try scratch.identity("Projects 2025")).layout == .thumbnails)
    }
}
