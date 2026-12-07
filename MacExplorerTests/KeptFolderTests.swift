import AppKit
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// A folder kept for later (by the undo and redo of Restore to Defaults and of Apply to
/// Subfolders, and by a window size recorded once it settles) is written where it is when the
/// write is made, on volumes where inodes last too (APFS): renamed or moved since, it keeps its
/// choices and its window shows them; deleted since, it gets nothing; a folder made later at its
/// old name gets nothing either. Before the fix the write named the place the folder had left:
/// the window kept showing the defaults, and once the folder was deleted, a folder made at the
/// old name took its choices (`adoptRowLeftAtPath`) [fatfix round 3, `undorename.sh apfs`].
@Suite("Kept folders are written where they are now", .serialized)
@MainActor
struct KeptFolderTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func identity(_ relative: String) throws -> FolderIdentity { try scratch.identity(relative) }

    /// Whether the row of the folder at `relative` (found by its inode) names where it is, read
    /// from the file without the store, whose reads correct a row's path once its folder is shown.
    private func rowNamesItsPlace(_ relative: String) throws -> Bool {
        let folder = try identity(relative)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
            sqlite3_prepare_v2(db, "SELECT path FROM folder_views WHERE inode = ?1", -1, &statement, nil) == SQLITE_OK
        else { return false }
        sqlite3_bind_int64(statement, 1, Int64(bitPattern: folder.inode))
        return sqlite3_step(statement) == SQLITE_ROW && String(cString: sqlite3_column_text(statement, 0)) == folder.key.path
    }

    /// An offscreen window (never ordered in) on `relative`, listed and watched.
    private func window(_ store: FolderSettingsStore, at relative: String) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: try identity(relative).url))
        #expect(await shows(controller, relative))
        return controller
    }

    private func shows(_ controller: BrowserWindowController, _ relative: String) async -> Bool {
        guard let expected = try? identity(relative).path else { return false }
        return await eventually { controller.folder?.path == expected && controller.isWatchingFolder && !controller.isBusy }
    }

    private func waitUntilIdle(_ controller: BrowserWindowController) async {
        try? await Task.sleep(for: .milliseconds(20))
        _ = await eventually(within: 10) { !controller.isBusy }
    }

    /// One user action, as one event makes it: the undo actions it registers form one group.
    private func userAction(_ undoManager: UndoManager, _ body: () -> Void) {
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = true
    }

    private func bySize(_ overrides: inout FolderViewOverrides) {
        overrides.sortKey = .size
        overrides.sortAscending = false
    }

    /// `relative`'s folder deleted, and a new folder made at `old`: it has nothing of its own,
    /// in this store and in one opened afresh on the file (a relaunch).
    private func newFolderGetsNothing(
        _ store: FolderSettingsStore, deleting relative: String, makingAt old: String
    ) throws {
        try FileManager.default.removeItem(at: scratch.url(relative))
        try scratch.makeFolder(old)
        #expect(store.overrides(for: try identity(old)).isEmpty, "\(old)")
        let relaunched = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { relaunched.close() }
        #expect(relaunched.overrides(for: try identity(old)).isEmpty, "\(old), relaunched")
    }

    /// Restore to Defaults in P/c, then P/c renamed, moved to another parent, or P renamed (the
    /// window follows): undo gives the folder its choice back where it is, and the window shows
    /// it; redo takes it away again, shown too; a folder made at the old place later gets
    /// nothing. Before the fix the window kept the defaults after undo, and the new folder took
    /// the choice [`undorename.sh apfs undoonly|undobare`].
    @Test(arguments: [("t/P/c2", "t/P/c2"), ("t/R/c", "t/R/c"), ("t/Q", "t/Q/c")])
    func undoAndRedoOfRestoreFindTheMovedFolder(moveTo: String, folderNow: String) async throws {
        try scratch.makeFolder("t/P/c")
        try scratch.makeFolder("t/R")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/P/c")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged(bySize) }
        userAction(undo) { controller.userRestoredDefaults() }
        #expect(controller.fileArea.settings.sortKey == .name)

        try scratch.move(moveTo == "t/Q" ? "t/P" : "t/P/c", to: moveTo)
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, folderNow))

        undo.undo()
        #expect(try rowNamesItsPlace(folderNow))
        #expect(controller.fileArea.settings.sortKey == .size)
        #expect(store.overrides(for: try identity(folderNow)).sortKey == .size)
        undo.redo()
        #expect(controller.fileArea.settings.sortKey == .name)
        #expect(store.storedFolderCount == 0)
        undo.undo()
        #expect(controller.fileArea.settings.sortKey == .size)
        #expect(store.storedFolderCount == 1)
        try newFolderGetsNothing(store, deleting: folderNow, makingAt: "t/P/c")
    }

    /// Restore to Defaults, then the folder renamed and deleted (or deleted where it was): undo
    /// writes nothing, so a folder made at its old name later gets nothing. Before the fix the
    /// undo wrote the choice at the old name, for the deleted folder, and the new folder took it.
    @Test(arguments: [true, false])
    func undoOfRestoreGivesADeletedFolderNothing(renamedFirst: Bool) async throws {
        try scratch.makeFolder("t/P/c")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/P/c")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged(bySize) }
        userAction(undo) { controller.userRestoredDefaults() }
        if renamedFirst {
            try scratch.move("t/P/c", to: "t/P/c2")
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, "t/P/c2"))
        }
        try FileManager.default.removeItem(at: scratch.url(renamedFirst ? "t/P/c2" : "t/P/c"))
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/P"))
        try scratch.makeFolder("t/P/c")

        undo.undo()
        #expect(store.storedFolderCount == 0)
        #expect(store.overrides(for: try identity("t/P/c")).isEmpty)
    }

    /// Apply to Subfolders from Q (no choice) to e (text 13, which Apply removes), and from P
    /// (sorted by size) to a, b and d (b keeps its window size: not a view option). Then, before
    /// undo or redo, e renamed e2, a renamed a2, b renamed b2, d deleted. Undo puts e2's row back
    /// where e2 is, redo reaches a2 and b2 where they are and gives the deleted d nothing.
    /// Folders made later at the old names get nothing. Before the fix undo put e's row back at
    /// "e", redo wrote a's, b's and d's at "a", "b" and "d", and each new folder took them.
    @Test func undoAndRedoOfApplyFindTheRenamedSubfolders() async throws {
        for folder in ["t/P/a", "t/P/b", "t/P/d", "t/Q/e"] { try scratch.makeFolder(folder) }
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        store.update(try identity("t/P/b")) {
            $0.windowWidth = 700
            $0.windowHeight = 500
        }
        store.update(try identity("t/Q/e")) { $0.textSize = 13 }
        let controller = try await window(store, at: "t/Q")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply from Q did not run")
            return
        }
        #expect(store.overrides(for: try identity("t/Q/e")).isEmpty)
        try scratch.move("t/Q/e", to: "t/Q/e2")
        undo.undo()
        await waitUntilIdle(controller)
        #expect(try rowNamesItsPlace("t/Q/e2"))
        #expect(store.overrides(for: try identity("t/Q/e2")).textSize == 13)
        try newFolderGetsNothing(store, deleting: "t/Q/e2", makingAt: "t/Q/e")

        #expect(controller.navigate(to: scratch.url("t/P")))
        await waitUntilIdle(controller)
        userAction(undo) { controller.userChanged(bySize) }
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply from P did not run")
            return
        }
        undo.undo()
        await waitUntilIdle(controller)
        #expect(store.overrides(for: try identity("t/P/a")).isEmpty)
        try scratch.move("t/P/a", to: "t/P/a2")
        try scratch.move("t/P/b", to: "t/P/b2")
        try FileManager.default.removeItem(at: scratch.url("t/P/d"))
        undo.redo()
        await waitUntilIdle(controller)
        #expect(try rowNamesItsPlace("t/P/a2"))
        #expect(try rowNamesItsPlace("t/P/b2"))
        #expect(store.overrides(for: try identity("t/P/a2")).sortKey == .size)
        #expect(store.overrides(for: try identity("t/P/b2")).sortKey == .size)
        #expect(store.overrides(for: try identity("t/P/b2")).windowWidth == 700)
        #expect(store.storedFolderCount == 4)  // e2's (left with it), P, a2, b2: none for the deleted d
        try scratch.makeFolder("t/P/d")
        #expect(store.overrides(for: try identity("t/P/d")).isEmpty)
        try newFolderGetsNothing(store, deleting: "t/P/a2", makingAt: "t/P/a")
        try newFolderGetsNothing(store, deleting: "t/P/b2", makingAt: "t/P/b")
    }

    /// A change made under the path a folder had before it was renamed (by a window yet to
    /// follow it) reaches the window showing it: a choice, written where the folder is now, and
    /// its removal, posted under the old path, which the window tells by the inode. Before the
    /// fix the window compared keys, and kept what it showed.
    @Test func changeMadeUnderTheOldPathReachesTheWindow() async throws {
        try scratch.makeFolder("t/X")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        let old = try identity("t/X")
        try scratch.move("t/X", to: "t/Y")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Y"))
        store.update(old, bySize)
        #expect(controller.fileArea.settings.sortKey == .size)
        store.set(FolderViewOverrides(), for: old)
        #expect(controller.fileArea.settings.sortKey == .name)
    }

    /// A size given without a live resize (Zoom, Fill) is recorded once it settles, here when
    /// the window closes: for the folder it was given in, where that folder is then. Renamed
    /// before, the folder gets it at its new name; deleted, nothing is recorded. A folder made
    /// later at the old name gets nothing. Before the fix the size was written at the old name,
    /// for the renamed folder, and the new folder took it once that one was deleted.
    @Test(arguments: [false, true])
    func windowSizeSettlingAfterARenameIsTheRenamedFolders(deletedFirst: Bool) async throws {
        try scratch.makeFolder("t/X")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/X")
        let frame = try #require(controller.window?.frame)
        controller.window?.setFrame(NSRect(x: frame.minX, y: frame.minY, width: 700, height: 500), display: false)
        try scratch.move("t/X", to: "t/Y")
        if deletedFirst { try FileManager.default.removeItem(at: scratch.url("t/Y")) }
        controller.close()
        // Only the renamed folder's row, wherever it is.
        #expect(store.storedFolderCount == (deletedFirst ? 0 : 1))
        if !deletedFirst {
            #expect(try rowNamesItsPlace("t/Y"))
            try FileManager.default.removeItem(at: scratch.url("t/Y"))
        }
        try scratch.makeFolder("t/X")
        #expect(store.overrides(for: try identity("t/X")).isEmpty)
    }

    /// A choice made through a window in the moment before it follows its folder (renamed just
    /// before) is written where the folder is: deleted then, a folder made at the old name gets
    /// nothing. Before the fix the row named the old place, and the new folder took it.
    @Test func choiceMadeBeforeTheWindowFollowsIsWrittenWhereTheFolderIs() async throws {
        try scratch.makeFolder("t/X")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        let old = try identity("t/X")
        try scratch.move("t/X", to: "t/Y")
        controller.userChanged(bySize)  // no await since the move: the window still shows t/X
        #expect(controller.folder == old)
        #expect(try rowNamesItsPlace("t/Y"))
        try newFolderGetsNothing(store, deleting: "t/Y", makingAt: "t/X")
    }

    /// A folder in a Trash (here a scratch folder named so), shown there, keeps the choices made
    /// in it: it is in place.
    @Test func folderShownInATrashKeepsItsChoices() throws {
        try scratch.makeFolder("t/.Trash/F")
        let store = try FolderSettingsStore(databaseURL: nil)
        let folder = try identity("t/.Trash/F")
        #expect(folder.locatedNow() == folder)
        store.update(folder, bySize)
        #expect(store.storedFolderCount == 1)
    }

    /// Restore to Defaults in P/c ("restore"), or Apply from P undone ("redo"); then P/c moved to
    /// a Trash (a scratch folder named so; the window on P/c goes to P), and the Restore undone or
    /// the Apply redone: the choice is written for P/c as it was kept, so Put Back finds it, in
    /// this store and after a relaunch. Before the fix a folder in a Trash counted as deleted, and
    /// the undo or redo wrote nothing [fatfix round 3 check, `trashundo.sh apfs restore|redo`].
    @Test(arguments: ["restore", "redo"])
    func undoAndRedoKeepTheChoiceOfAFolderInATrash(variant: String) async throws {
        try scratch.makeFolder("t/P/c")
        try scratch.makeFolder("t/.Trash")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: variant == "restore" ? "t/P/c" : "t/P")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged(bySize) }
        if variant == "restore" {
            userAction(undo) { controller.userRestoredDefaults() }
        } else {
            guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
                Issue.record("Apply from P did not run")
                return
            }
            undo.undo()
            await waitUntilIdle(controller)
        }
        #expect(store.overrides(for: try identity("t/P/c")).isEmpty)
        try scratch.move("t/P/c", to: "t/.Trash/c")
        if variant == "restore" {
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, "t/P"))
            undo.undo()
        } else {
            undo.redo()
        }
        await waitUntilIdle(controller)
        try scratch.move("t/.Trash/c", to: "t/P/c")
        #expect(store.overrides(for: try identity("t/P/c")).sortKey == .size)
        let relaunched = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { relaunched.close() }
        #expect(relaunched.overrides(for: try identity("t/P/c")).sortKey == .size)
    }

    /// The store finds a kept folder where it is now by its inode, and nothing once it is gone.
    @Test func keptFolderIsFoundByItsInode() throws {
        try scratch.makeFolder("t/F")
        let store = try FolderSettingsStore(databaseURL: nil)
        let kept = try identity("t/F")
        #expect(store.folder(kept, followedSince: 0) == kept)
        try scratch.move("t/F", to: "t/G")
        #expect(store.folder(kept, followedSince: 0) == (try identity("t/G")))
        try FileManager.default.removeItem(at: scratch.url("t/G"))
        #expect(store.folder(kept, followedSince: 0) == nil)
    }

    /// On a volume keyed by path, two names that differ only in Unicode normalisation are two
    /// folders where the volume keeps both (a share served from Linux): each keeps its own
    /// choices. Before the fix the store's cache took them for one (String equality).
    @Test func namesDifferingOnlyInNormalisationAreTwoFolders() throws {
        let root = try identity("")
        func keyed(_ name: String) -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: root.key.volume, path: root.key.path + "/" + name),
                url: root.url.appendingPathComponent(name, isDirectory: true), inode: 0,
                volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false)
        }
        let composed = keyed("P\u{E9}")
        let decomposed = keyed("Pe\u{301}")
        let store = try FolderSettingsStore(databaseURL: nil)
        store.update(composed) { $0.textSize = 15 }
        #expect(store.overrides(for: decomposed).isEmpty)
        store.update(decomposed) { $0.textSize = 13 }
        #expect(store.overrides(for: composed).textSize == 15)
        #expect(store.overrides(for: decomposed).textSize == 13)
        #expect(store.storedFolderCount == 2)
    }
}
