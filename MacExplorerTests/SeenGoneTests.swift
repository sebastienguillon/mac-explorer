import AppKit
import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// One `folder_views` row as the settings file holds it: its path byte for byte (Strings call a
/// composed and a decomposed name equal), its mark (`made_for`) and its settings.
private nonisolated struct StoredRow: Equatable, CustomStringConvertible {
    var path: [UInt8]
    var madeFor: Int64?
    var settings: String

    var description: String { "\(String(decoding: path, as: UTF8.self)) made_for=\(madeFor.map(String.init) ?? "-") \(settings)" }
}

/// Every row of the settings file at `database`, by path, read on a connection of its own.
private func storedRows(in database: URL) throws -> [StoredRow] {
    var handle: OpaquePointer?
    try #require(sqlite3_open_v2(FolderIdentity.fileSystemPath(database), &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(handle) }
    sqlite3_busy_timeout(handle, 2000)
    var statement: OpaquePointer?
    try #require(
        sqlite3_prepare_v2(handle, "SELECT path, made_for, settings FROM folder_views ORDER BY path", -1, &statement, nil)
            == SQLITE_OK)
    defer { sqlite3_finalize(statement) }
    var rows: [StoredRow] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        let length = Int(sqlite3_column_bytes(statement, 0))
        let path = sqlite3_column_blob(statement, 0).map { Array(UnsafeRawBufferPointer(start: $0, count: length)) } ?? []
        let madeFor = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 1)
        let settings = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
        rows.append(StoredRow(path: path, madeFor: madeFor, settings: settings))
    }
    return rows
}

/// On a FAT or exFAT volume a row keyed by path remembers the folder it was made for (its inode,
/// in `made_for`), and another folder at that path is refused it (`MadeForTests`). To the user a
/// folder deleted and made again under the same name, or moved to a Trash and put back, is the
/// same folder: before the mark it took the settings by path. So a window that SEES a folder go
/// tells the store (`FolderSettingsStore.foldersGone`): the row at its key, if it was made for
/// it, and the rows of everything in it lose their mark, and the next folder there takes them by
/// path, as it always did. Seen gone means: the kqueue of the descriptor the window holds on the
/// folder (the shown one, or one above it) told NOTE_DELETE without NOTE_RENAME and without
/// NOTE_REVOKE, or the descriptor is found in a Trash while the folder was not in one. A folder
/// replaced while no window held it is not seen gone: the folder now there shows the defaults,
/// and the row is kept.
///
/// Windows are offscreen (never ordered in) and take every folder as on a FAT or exFAT volume
/// (`findsFoldersKeyedByPathForTesting`: keyed by path, the key spelled by the listings, the
/// rows marked). The scratch volume is APFS, which never gives an inode twice: a folder removed
/// and made again is another folder, as on exFAT. A Trash is a folder named `.Trash` in the
/// scratch folder, never the real one.
@Suite("A window tells the folders it saw go", .serialized)
@MainActor
struct SeenGoneTests {
    let scratch: Scratch
    /// The scratch folder as `realpath` spells it, and its key on its volume taken as listed.
    let root: String
    let rootKey: String
    let volume: String

    init() throws {
        scratch = try Scratch()
        root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        let identity = try #require(FolderIdentity.resolve(scratch.root, keyedByPath: true))
        rootKey = identity.key.path
        volume = identity.key.volume
    }

    // MARK: Helpers

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    private func path(_ relative: String) -> String { root + "/" + relative }

    private func url(_ relative: String) -> URL { URL(fileURLWithPath: path(relative), isDirectory: true) }

    /// The stored path of `relative`.
    private func key(_ relative: String) -> String { rootKey + "/" + relative }

    /// The inode of the folder at `relative`, as a mark holds it.
    private func inode(_ relative: String) throws -> Int64 {
        var info = stat()
        try #require(lstat(path(relative), &info) == 0, "lstat \(relative): errno \(errno)")
        return Int64(info.st_ino)
    }

    /// The folder at `relative` as a window in the path-keyed mode finds it: on a volume taken
    /// as listed. Its inode must be a real one (at most `UInt32.max`), as every folder's is on
    /// FAT and exFAT: with a larger one no row is marked, and nothing here could be seen.
    private func found(_ relative: String) throws -> FolderIdentity {
        let folder = try #require(FolderIdentity.resolve(url(relative), keyedByPath: true), "\(relative)")
        try #require(FolderIdentity.isRealInode(folder.inode), "the scratch volume's inodes are above UInt32.max")
        return folder
    }

    /// What the row at `relative` holds, whichever folder it was made for: read through an
    /// identity built without looking, which is given a row by path alone.
    private func row(_ store: FolderSettingsStore, _ relative: String) -> FolderViewOverrides {
        store.overrides(
            for: FolderIdentity(
                key: FolderKey(volume: volume, path: key(relative)), url: url(relative), inode: 0, volumeRootPath: "/",
                supportsPersistentIDs: false))
    }

    /// The mark of every row, by path relative to the scratch folder.
    private func marks() throws -> [String: Int64?] {
        var marks: [String: Int64?] = [:]
        for row in try storedRows(in: scratch.databaseURL) {
            marks[String(decoding: row.path.dropFirst(rootKey.utf8.count + 1), as: UTF8.self)] = .some(row.madeFor)
        }
        return marks
    }

    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    /// An offscreen window on `relative`, its folders taken as on a FAT or exFAT volume, listed
    /// and watched.
    private func window(_ store: FolderSettingsStore, at relative: String) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.findsFoldersKeyedByPathForTesting = true
        #expect(controller.navigate(to: url(relative)))
        #expect(await settled(controller))
        #expect(controller.folder?.keyedByListing == true)
        #expect(controller.folder?.supportsPersistentIDs == false)
        return controller
    }

    private func settled(_ controller: BrowserWindowController) async -> Bool {
        await eventually { !controller.isBusy && controller.isWatchingFolder }
    }

    /// The window shows the folder at `relative`, the one with `inode` when given, watched.
    private func shows(_ controller: BrowserWindowController, _ relative: String, inode: Int64? = nil) async -> Bool {
        let expected = path(relative)
        return await eventually {
            controller.folder?.path == expected && controller.isWatchingFolder && !controller.isBusy
                && (inode == nil || controller.folder.map { Int64($0.inode) } == inode)
        }
    }

    /// One user action, as one event makes it: the undo actions it registers form one group.
    private func userAction(_ undoManager: UndoManager, _ body: () -> Void) {
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = true
    }

    private final class Counter {
        var value = 0
    }

    /// How many change notifications the store posts during `body`.
    private func posted(by store: FolderSettingsStore, during body: () -> Void) -> Int {
        let counter = Counter()
        let token = NotificationCenter.default.addObserver(
            forName: FolderSettingsStore.didChangeNotification, object: store, queue: nil
        ) { _ in MainActor.assumeIsolated { counter.value += 1 } }
        defer { NotificationCenter.default.removeObserver(token) }
        body()
        return counter.value
    }

    /// P sorted by size, P/a text 11, P/b text 15, t thumbnails: each row made for its folder.
    @discardableResult
    private func makeTree(_ store: FolderSettingsStore) throws -> [String: Int64?] {
        for folder in ["t/P/a", "t/P/b", "t/.Trash"] { try scratch.makeFolder(folder) }
        try scratch.backdateFolders()
        store.update(try found("t")) { $0.layout = .thumbnails }
        store.update(try found("t/P")) { $0.sortKey = .size }
        store.update(try found("t/P/a")) { $0.textSize = 11 }
        store.update(try found("t/P/b")) { $0.textSize = 15 }
        let made: [String: Int64?] = [
            "t": try inode("t"), "t/P": try inode("t/P"), "t/P/a": try inode("t/P/a"), "t/P/b": try inode("t/P/b"),
        ]
        #expect(try marks() == made)
        return made
    }

    /// The tree's settings, each at its path, whichever folder its row is for now.
    private func treeIsAtItsPaths(_ store: FolderSettingsStore) {
        #expect(row(store, "t").layout == .thumbnails)
        #expect(row(store, "t/P").sortKey == .size)
        #expect(row(store, "t/P/a").textSize == 11)
        #expect(row(store, "t/P/b").textSize == 15)
        #expect(store.storedFolderCount == 4)
    }

    // MARK: Deleted and made again

    /// `rm -r P; mkdir -p P/a P/b` while a window shows P ("shown") or P/a ("above", P held
    /// above it). The window saw the folders go: the ones made again take the settings, each
    /// through its own identity (another inode, as on exFAT), and the rows become theirs.
    /// Without the word of the window they were refused them as other folders, and showed the
    /// defaults [WP4 report: "a folder deleted and made again while its window shows it now
    /// gets defaults"].
    @Test(arguments: ["shown", "above"])
    func folderDeletedWhileShownLetsTheOneMadeAgainTakeItsChoices(held: String) async throws {
        let store = try openStore()
        defer { store.close() }
        try makeTree(store)
        let t = try inode("t")
        let shown = held == "shown" ? "t/P" : "t/P/a"
        let first = try inode(shown)
        let controller = try await window(store, at: shown)
        defer { controller.close() }

        try FileManager.default.removeItem(at: url("t/P"))
        for folder in ["t/P/a", "t/P/b"] { try scratch.makeFolder(folder) }
        let made = try found(shown)
        try #require(Int64(made.inode) != first)
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, shown, inode: Int64(made.inode)), "\(controller.folder?.inode ?? 0)")

        // The window shows the folder made again as the folder it is, with the settings.
        #expect(controller.folder == made)
        if held == "shown" {
            #expect(controller.fileArea.settings.sortKey == .size)
        } else {
            #expect(controller.fileArea.settings.textSize == 11)
        }
        // So does every folder made again there, read through its own identity.
        #expect(store.overrides(for: try found("t/P")).sortKey == .size)
        #expect(store.overrides(for: try found("t/P/a")).textSize == 11)
        #expect(store.overrides(for: try found("t/P/b")).textSize == 15)
        // The rows are theirs now. The folder above them, which stayed, keeps its own.
        #expect(try marks() == ["t": t, "t/P": try inode("t/P"), "t/P/a": try inode("t/P/a"), "t/P/b": try inode("t/P/b")])
        treeIsAtItsPaths(store)
    }

    /// The same, the deletion not seen (`seesDeletionsForTesting` false: the folder replaced
    /// while nothing held it tells no kqueue). The folder now there is another folder: it shows
    /// the defaults, and the rows are kept as they are, for the folder they were made for. A
    /// choice made in the new folder then replaces its row.
    ///
    /// A guard: it passed before windows told what they saw go, and fails when a deletion the
    /// window was not let see counts as seen.
    @Test func folderReplacedUnseenShowsDefaultsAndKeepsTheRow() async throws {
        try scratch.makeFolder("t/X/sub")
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        store.update(try found("t/X/sub")) { $0.iconSize = 32 }
        let x = try inode("t/X")
        let sub = try inode("t/X/sub")
        #expect(try marks() == ["t/X": x, "t/X/sub": sub])

        controller.heldForTesting.seesDeletionsForTesting = false
        try FileManager.default.removeItem(at: url("t/X"))
        try scratch.makeFolder("t/X/sub")
        let made = try found("t/X")
        try #require(Int64(made.inode) != x)
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/X", inode: Int64(made.inode)))

        #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
        #expect(store.overrides(for: made).isEmpty)
        #expect(store.overrides(for: try found("t/X/sub")).isEmpty)
        #expect(row(store, "t/X").textSize == 15)
        #expect(row(store, "t/X/sub").iconSize == 32)
        #expect(try marks() == ["t/X": x, "t/X/sub": sub])

        controller.userChanged { $0.iconSize = 32 }
        #expect(row(store, "t/X").textSize == nil)
        #expect(row(store, "t/X").iconSize == 32)
        #expect(try marks() == ["t/X": Int64(made.inode), "t/X/sub": sub])
    }

    // MARK: Moved to a Trash

    /// P moved to a Trash while a window shows it ("shown") or shows P/a ("above"): the rows
    /// stay at their paths with their settings, for Put Back, and lose their mark, P's own and
    /// those of everything in it. The folder that stayed above keeps its mark.
    @Test(arguments: ["shown", "above"])
    func folderTrashedWhileShownOrAboveClearsTheMarks(held: String) async throws {
        let store = try openStore()
        defer { store.close() }
        try makeTree(store)
        let controller = try await window(store, at: held == "shown" ? "t/P" : "t/P/a")
        defer { controller.close() }

        try scratch.move("t/P", to: "t/.Trash/P")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t"), "\(controller.folder?.path ?? "-")")
        #expect(try marks() == ["t": try inode("t"), "t/P": nil, "t/P/a": nil, "t/P/b": nil])
        treeIsAtItsPaths(store)
    }

    /// X moved to a Trash while shown, then put back and opened: it takes its row again, and
    /// the row is its own again. While it was away the row was by path.
    @Test func folderPutBackTakesItsRowAgain() async throws {
        for folder in ["t/X", "t/.Trash"] { try scratch.makeFolder(folder) }
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        let x = try inode("t/X")
        #expect(try marks() == ["t/X": x])

        try scratch.move("t/X", to: "t/.Trash/X")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t"), "\(controller.folder?.path ?? "-")")
        #expect(try marks() == ["t/X": nil])
        #expect(row(store, "t/X").textSize == 15)

        try scratch.move("t/.Trash/X", to: "t/X")
        #expect(controller.navigate(to: url("t/X")))
        #expect(await shows(controller, "t/X", inode: x))
        #expect(controller.fileArea.settings.textSize == 15)
        #expect(try marks() == ["t/X": x])
        #expect(store.storedFolderCount == 1)
    }

    /// Not in section 7 of the design; its section 9 says it. X moved to a Trash while shown, a
    /// new X made and opened before the first is put back: the new one takes the row (as it did
    /// by path before the mark), and the row is its own. The first one, put back later in its
    /// place, is refused it: the defaults, never another folder's row taken twice.
    @Test func folderMadeWhereOneWasTrashedTakesTheRowAndTheOnePutBackIsRefused() async throws {
        for folder in ["t/X", "t/.Trash"] { try scratch.makeFolder(folder) }
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        let first = try inode("t/X")
        try scratch.move("t/X", to: "t/.Trash/X")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t"))

        try scratch.makeFolder("t/X")
        let second = try inode("t/X")
        try #require(second != first)
        #expect(controller.navigate(to: url("t/X")))
        #expect(await shows(controller, "t/X", inode: second))
        #expect(controller.fileArea.settings.textSize == 15)
        #expect(try marks() == ["t/X": second])

        // The window leaves; the second X is removed and the first put back, unseen.
        #expect(controller.navigate(to: url("t")))
        #expect(await shows(controller, "t"))
        try FileManager.default.removeItem(at: url("t/X"))
        try scratch.move("t/.Trash/X", to: "t/X")
        #expect(store.overrides(for: try found("t/X")).isEmpty)
        #expect(row(store, "t/X").textSize == 15)
        #expect(try marks() == ["t/X": second])
    }

    // MARK: What was kept for a folder replaced since

    /// Restore to Defaults in X, then X deleted and another X made (seen by the window, which
    /// shows the new one), with or without a choice of its own. The undo was kept for the first
    /// X: it writes nothing, tells no window, and the new X keeps what it has. The redo has
    /// nothing to restore. Before the mark the undo wrote the first X's choices at the path, for
    /// the new X to show.
    ///
    /// A guard: it passed before windows told what they saw go (the store looks at what stands
    /// at the path before it writes, `FolderIdentity.standing`), and fails without that look.
    /// Here the window saw the first X go, which must not let the undo through.
    @Test(arguments: [false, true])
    func undoOfRestoreAfterTheFolderWasReplacedWritesNothing(newFolderChose: Bool) async throws {
        try scratch.makeFolder("t/X")
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged { $0.textSize = 15 } }
        userAction(undo) { controller.userRestoredDefaults() }
        #expect(store.storedFolderCount == 0)
        #expect(undo.canUndo)
        let first = try inode("t/X")

        try FileManager.default.removeItem(at: url("t/X"))
        try scratch.makeFolder("t/X")
        let made = try found("t/X")
        try #require(Int64(made.inode) != first)
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/X", inode: Int64(made.inode)))
        if newFolderChose { controller.userChanged { $0.iconSize = 32 } }
        let rows = try storedRows(in: scratch.databaseURL)
        #expect(rows.count == (newFolderChose ? 1 : 0))

        #expect(posted(by: store) { undo.undo() } == 0)
        #expect(try storedRows(in: scratch.databaseURL) == rows)
        #expect(store.overrides(for: made).textSize == nil)
        #expect(store.overrides(for: made).iconSize == (newFolderChose ? 32 : nil))
        #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)

        #expect(posted(by: store) { undo.redo() } == 0)
        #expect(try storedRows(in: scratch.databaseURL) == rows)
    }

    /// A window size given (Zoom, Fill) is recorded once it settles, here when the window
    /// closes. Y is still there: it gets its size. X was deleted and another X made meanwhile,
    /// whether the window looked (and shows the new X) or not: the size was given to the first
    /// X, and is written for no folder.
    ///
    /// A guard: it passed before windows told what they saw go, and fails when the store
    /// writes without looking at what stands at the path.
    @Test(arguments: [false, true])
    func pendingSizeForAReplacedFolderIsNotWritten(looked: Bool) async throws {
        for folder in ["t/X", "t/Y"] { try scratch.makeFolder(folder) }
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let y = try inode("t/Y")
        for name in ["Y", "X"] {
            let controller = try await window(store, at: "t/" + name)
            let frame = try #require(controller.window?.frame)
            controller.window?.setFrame(NSRect(x: frame.minX, y: frame.minY, width: 700, height: 500), display: false)
            if name == "X" {
                let first = try inode("t/X")
                try FileManager.default.removeItem(at: url("t/X"))
                try scratch.makeFolder("t/X")
                let second = try inode("t/X")
                try #require(second != first)
                if looked {
                    controller.folderMayHaveChangedForTesting()
                    #expect(await shows(controller, "t/X", inode: second))
                }
            }
            controller.close()
        }
        #expect(row(store, "t/Y").windowWidth == 700)
        #expect(row(store, "t/Y").windowHeight == 500)
        #expect(store.overrides(for: try found("t/X")).isEmpty)
        #expect(try marks() == ["t/Y": y])
    }

    // MARK: What is no proof of a deletion

    /// A volume revoked (a forced unmount) tells NOTE_REVOKE to every folder held, with or
    /// without NOTE_DELETE: its folders are not deleted. Nothing is told the store, and no
    /// second read is made to prove a deletion. The kqueue's word is a test's here
    /// (`deliveriesForTesting`): the folders are still there.
    ///
    /// Partly a guard: before windows told what they saw go, nothing cleared a mark, and this
    /// failed only where it counts the readings. It fails when a revoke counts as a deletion.
    @Test(arguments: [UInt32(NOTE_REVOKE), UInt32(NOTE_DELETE | NOTE_REVOKE), UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)])
    func revokeClearsNothing(told: UInt32) async throws {
        let store = try openStore()
        defer { store.close() }
        let before = try makeTree(store)
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        let held = controller.heldForTesting
        let shown = try #require(held.shown)
        let above = try #require(held.above.first)
        #expect(bytes(above.key) == bytes(key("t/P")))

        held.deliveriesForTesting = [
            [(shown.descriptor, told), (above.descriptor, told)], [(shown.descriptor, UInt32(NOTE_DELETE))],
        ]
        controller.folderMayHaveChangedForTesting()
        let left = held.deliveriesForTesting?.count
        held.deliveriesForTesting = nil
        #expect(left == 1)
        // Gone for the window, as before: it holds its folder, which is still there, anew.
        #expect(shown.isGone)
        #expect(above.isGone)
        #expect(!shown.wasDeleted)
        #expect(!above.wasDeleted)
        #expect(await shows(controller, "t/P/a"))
        #expect(try marks() == before)
        treeIsAtItsPaths(store)
    }

    /// NOTE_DELETE told with NOTE_RENAME is no proof of a deletion at the folder's key.
    /// "respelled": X renamed x (the volume ignores case): the folder is followed, and its rows
    /// keep their marks. "renamedThenDeleted": X renamed Y and deleted there before the window
    /// looks: the window never saw where X's rows should have gone, so they stay at X as they
    /// are, and a folder made at X later is another folder (the defaults).
    ///
    /// A guard: it passed before windows told what they saw go, and fails when NOTE_DELETE
    /// with NOTE_RENAME counts as a deletion.
    @Test(arguments: ["respelled", "renamedThenDeleted"])
    func deleteWithRenameClearsNothing(change: String) async throws {
        try scratch.makeFolder("t/Xc/sub")
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let controller = try await window(store, at: "t/Xc")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        store.update(try found("t/Xc/sub")) { $0.iconSize = 32 }
        let x = try inode("t/Xc")
        let sub = try inode("t/Xc/sub")
        #expect(try marks() == ["t/Xc": x, "t/Xc/sub": sub])
        let shown = try #require(controller.heldForTesting.shown)

        if change == "respelled" {
            #expect(Darwin.rename(path("t/Xc"), path("t/XC")) == 0)
            controller.folderMayHaveChangedForTesting()
            #expect(await eventually { controller.folder.map { bytes($0.key.path) } == bytes(key("t/XC")) && !controller.isBusy })
            #expect(!shown.isGone)
            #expect(!shown.wasDeleted)
            #expect(controller.fileArea.settings.textSize == 15)
            #expect(try marks() == ["t/XC": x, "t/XC/sub": sub])
        } else {
            try scratch.move("t/Xc", to: "t/Y")
            try FileManager.default.removeItem(at: url("t/Y"))
            controller.folderMayHaveChangedForTesting()
            #expect(shown.isGone)
            #expect(!shown.wasDeleted)
            #expect(await shows(controller, "t"), "\(controller.folder?.path ?? "-")")
            #expect(try marks() == ["t/Xc": x, "t/Xc/sub": sub])
            try scratch.makeFolder("t/Xc")
            #expect(store.overrides(for: try found("t/Xc")).isEmpty)
            #expect(row(store, "t/Xc").textSize == 15)
        }
        #expect(store.storedFolderCount == 2)
    }

    /// A respelling is told NOTE_DELETE with NOTE_RENAME, in one delivery almost every time. On
    /// FAT and exFAT the reader got NOTE_DELETE alone first 37 times in 140,000, the NOTE_RENAME
    /// up to 0.1 ms later [measured: known/design-final, `kqgap.sh`]. So a deletion told alone
    /// is read once more before it is believed: the two deliveries together are a respelling,
    /// followed as one, and nothing is told gone. Taken for a deletion, the respelled folder
    /// lost its settings (the defaults under its new spelling) and its rows their marks. The
    /// folder is respelled for real; what its kqueue tells, and when, is a test's.
    ///
    /// Partly a guard: before windows told what they saw go, this failed only where it counts
    /// the readings. It fails throughout without the second read.
    @Test func deleteThenRenameReadApartIsARespelling() async throws {
        try scratch.makeFolder("t/Pc/sub")
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let controller = try await window(store, at: "t/Pc")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        store.update(try found("t/Pc/sub")) { $0.iconSize = 32 }
        let pc = try inode("t/Pc")
        let sub = try inode("t/Pc/sub")
        let held = controller.heldForTesting
        let shown = try #require(held.shown)

        #expect(Darwin.rename(path("t/Pc"), path("t/PC")) == 0)
        held.deliveriesForTesting = [[(shown.descriptor, UInt32(NOTE_DELETE))], [(shown.descriptor, UInt32(NOTE_RENAME))]]
        controller.folderMayHaveChangedForTesting()
        let left = held.deliveriesForTesting?.count
        held.deliveriesForTesting = nil
        #expect(left == 0)
        #expect(!shown.isGone)
        #expect(!shown.wasDeleted)
        #expect(held.shown === shown)
        #expect(await eventually { controller.folder.map { bytes($0.key.path) } == bytes(key("t/PC")) && !controller.isBusy })
        #expect(controller.isWatchingFolder)
        #expect(controller.fileArea.settings.textSize == 15)
        #expect(try marks() == ["t/PC": pc, "t/PC/sub": sub])
        #expect(store.storedFolderCount == 2)
    }

    /// Not in section 7 of the design. The proof of a deletion, and what is told of it: a held
    /// folder told NOTE_DELETE alone is read exactly once more; with nothing more it was
    /// deleted, and is told gone once, by the key it was held at and its inode. With a rename
    /// or a revoke in the same delivery no second read is made. A folder found in a Trash is
    /// told gone too. The volume's root (the empty key) never is.
    @Test func deletionToldAloneIsReadOnceMoreAndToldGoneOnce() throws {
        try scratch.makeFolder("t/P/a")
        let folder = try found("t/P/a")
        let held = FolderAncestry {}
        held.holdShown(folder.path, keeping: false)
        held.holdAbove(folder)
        let shown = try #require(held.shown)
        let p = try #require(held.above.first)
        let t = try #require(held.above.dropFirst().first)
        #expect(Int64(shown.inode) == (try inode("t/P/a")))
        #expect(Int64(p.inode) == (try inode("t/P")))

        // With a rename, or a revoke: read once.
        for told in [UInt32(NOTE_DELETE | NOTE_RENAME), UInt32(NOTE_RENAME), UInt32(NOTE_DELETE | NOTE_REVOKE)] {
            held.deliveriesForTesting = [[(t.descriptor, told)], []]
            held.read()
            #expect(held.deliveriesForTesting?.count == 1, "\(told)")
            #expect(!t.wasDeleted, "\(told)")
        }
        // Alone: read once more, and no more than that.
        held.deliveriesForTesting = [[(p.descriptor, UInt32(NOTE_DELETE))], [], [(p.descriptor, UInt32(NOTE_RENAME))]]
        held.read()
        #expect(held.deliveriesForTesting?.count == 1)
        held.deliveriesForTesting = nil
        #expect(p.isGone)
        #expect(p.wasDeleted)
        #expect(!shown.isGone)
        #expect(!shown.wasDeleted)

        let gone = held.takeGone(shownKey: folder.key.path, trashed: [])
        #expect(gone.count == 1)
        #expect(gone.first.map { bytes($0.path) } == bytes(key("t/P")))
        #expect(gone.first.map { Int64($0.inode) } == (try inode("t/P")))
        #expect(held.takeGone(shownKey: folder.key.path, trashed: []).isEmpty)

        // Found in a Trash: told gone by the window that found it there. Once.
        let trashed = held.takeGone(shownKey: folder.key.path, trashed: [shown, p])
        #expect(trashed.count == 1)
        #expect(trashed.first.map { bytes($0.path) } == bytes(folder.key.path))
        #expect(trashed.first.map { Int64($0.inode) } == (try inode("t/P/a")))
        #expect(held.takeGone(shownKey: folder.key.path, trashed: [shown, p]).isEmpty)

        // The volume's root has the empty key: never told.
        let root = FolderAncestry {}
        root.holdShown("/", keeping: false)
        #expect(root.takeGone(shownKey: "", trashed: [try #require(root.shown)]).isEmpty)
    }

    /// The FAT and exFAT work in `FolderAncestry.read` stays off on volumes that keep inodes
    /// (APFS, HFS+): a deletion told alone is read once more, waiting up to 2 ms on the main
    /// thread, only where a respelling can be told in two deliveries, and only there is a name
    /// remembered for a key, so only there does a note empty the spelling table [APFS check F2].
    /// On a listed volume both are done, as before. "listed": the scratch folder taken as on a
    /// FAT or exFAT volume. The kqueue's word is a test's first, then a real deletion's.
    ///
    /// It failed before only where the volume keeps inodes.
    @Test(arguments: [false, true])
    func deletionToldAloneIsReadOnceMoreOnlyOnAListedVolume(listed: Bool) throws {
        try scratch.makeFolder("t/P/a")
        let folder = listed ? try found("t/P/a") : try #require(FolderIdentity.resolve(url("t/P/a")))
        #expect(folder.keyedByListing == listed)
        #expect(folder.supportsPersistentIDs == !listed)

        let held = FolderAncestry {}
        held.holdShown(folder.path, keeping: false)
        held.holdAbove(folder)
        let shown = try #require(held.shown)
        held.deliveriesForTesting = [[(shown.descriptor, UInt32(NOTE_DELETE))], [(shown.descriptor, UInt32(NOTE_RENAME))]]
        held.read()
        #expect(held.deliveriesForTesting?.count == (listed ? 0 : 1))
        held.deliveriesForTesting = nil
        #expect(held.secondReadsForTesting == (listed ? 1 : 0))
        #expect(held.spellingsForgottenForTesting == (listed ? 1 : 0))

        // Removed for real.
        let again = FolderAncestry {}
        again.holdShown(folder.path, keeping: false)
        again.holdAbove(folder)
        try FileManager.default.removeItem(at: url("t/P/a"))
        again.read()
        #expect(again.shown?.isGone == true)
        #expect(again.secondReadsForTesting == (listed ? 1 : 0))
        #expect(again.spellingsForgottenForTesting == (listed ? 1 : 0))
    }

    /// The same through a window whose shown folder is removed: on a volume that keeps inodes
    /// (not taken as listed) no second reading and nothing forgotten; taken as listed, both.
    @Test(arguments: [false, true])
    func windowOnAVolumeThatKeepsInodesMakesNoSecondReadAndForgetsNothing(listed: Bool) async throws {
        try scratch.makeFolder("t/P/a")
        let store = try openStore()
        defer { store.close() }
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.findsFoldersKeyedByPathForTesting = listed
        defer { controller.close() }
        #expect(controller.navigate(to: url("t/P/a")))
        #expect(await settled(controller))
        #expect(controller.folder?.keyedByListing == listed)
        let held = controller.heldForTesting
        #expect(held.secondReadsForTesting == 0)
        #expect(held.spellingsForgottenForTesting == 0)

        try FileManager.default.removeItem(at: url("t/P/a"))
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/P"))
        if listed {
            #expect(held.secondReadsForTesting >= 1)
            #expect(held.spellingsForgottenForTesting >= 1)
        } else {
            #expect(held.secondReadsForTesting == 0)
            #expect(held.spellingsForgottenForTesting == 0)
        }
    }

    // MARK: Moves seen with a deletion

    /// Not in section 7 of the design; its section 3 says it. `rm -r B; mv A B` with a window on
    /// each. The first window to look asks the other, which saw B go: that is told the store
    /// before the move, so the rows A brings to B (its own, and those of what it holds) arrive
    /// with their marks. Told after the move, the deletion of the first B cleared the marks of
    /// the rows A had just brought under B's key.
    ///
    /// A guard: it passed before windows told what they saw go (nothing cleared a mark), and
    /// fails when the windows asked tell after the move, or tell a folder gone at every look.
    @Test func folderSeenGoneIsToldBeforeTheMovesSeenWithIt() async throws {
        for folder in ["t/A/s", "t/B"] { try scratch.makeFolder(folder) }
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        store.update(try found("t/A")) { $0.textSize = 11 }
        store.update(try found("t/A/s")) { $0.iconSize = 32 }
        store.update(try found("t/B")) { $0.textSize = 15 }
        let a = try inode("t/A")
        let s = try inode("t/A/s")
        #expect(try marks() == ["t/A": a, "t/A/s": s, "t/B": try inode("t/B")])
        let onA = try await window(store, at: "t/A")
        let onB = try await window(store, at: "t/B")
        defer {
            onA.close()
            onB.close()
        }

        try FileManager.default.removeItem(at: url("t/B"))
        try scratch.move("t/A", to: "t/B")
        onA.folderMayHaveChangedForTesting()
        #expect(try marks() == ["t/B": a, "t/B/s": s])
        onB.folderMayHaveChangedForTesting()
        #expect(await shows(onA, "t/B", inode: a))
        #expect(await shows(onB, "t/B", inode: a))
        #expect(onA.fileArea.settings.textSize == 11)
        #expect(onB.fileArea.settings.textSize == 11)
        #expect(try marks() == ["t/B": a, "t/B/s": s])
        #expect(store.storedFolderCount == 2)
    }

    // MARK: Two volumes with one key

    /// Two mounted volumes can share a volume key (two exFAT volumes with one serial; two FAT
    /// volumes with one, since `FolderIdentity.volumeKey`), and so a folder on each the same
    /// key. A rename seen on one mount asks only the windows of that mount where their folders
    /// are: the window on the other volume's folder answered that its folder stayed at that
    /// key, and the row stayed or moved by the order of the windows. Here the other volume is a
    /// folder of the scratch folder standing for its mount point: the window on it holds the
    /// same key, under another root.
    @Test func windowsOfAnotherMountAreNotAsked() async throws {
        try scratch.makeFolder("t/P")
        let twinMount = path("m2")
        let twinPath = twinMount + "/" + key("t/P")
        try FileManager.default.createDirectory(atPath: twinPath, withIntermediateDirectories: true)
        try scratch.backdateFolders()
        let store = try openStore()
        defer { store.close() }
        let first = try await window(store, at: "t/P")
        defer { first.close() }
        let shown = try #require(first.folder)
        #expect(shown.volumeRootPath == "/")

        var info = stat()
        try #require(lstat(twinPath, &info) == 0)
        let twin = FolderIdentity(
            key: shown.key, url: URL(fileURLWithPath: twinPath, isDirectory: true), inode: UInt64(info.st_ino),
            volumeRootPath: twinMount, supportsPersistentIDs: false, keyedByListing: true)
        let second = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        second.findsFoldersKeyedByPathForTesting = true
        defer { second.close() }
        second.show(identityForTesting: twin)
        #expect(await settled(second))
        first.userChanged { $0.textSize = 15 }
        #expect(try marks() == ["t/P": Int64(shown.inode)])

        try scratch.move("t/P", to: "t/R")
        var asked = false
        second.heldForTesting.onDescriptorPathReadForTesting = { _ in asked = true }
        first.folderMayHaveChangedForTesting()
        second.heldForTesting.onDescriptorPathReadForTesting = nil
        #expect(!asked)
        #expect(second.folder == twin)
        #expect(await shows(first, "t/R"), "\(first.folder?.path ?? "-")")
        // The row went with the rename, whatever the order of the windows.
        #expect(try marks() == ["t/R": Int64(shown.inode)])
        #expect(row(store, "t/R").textSize == 15)
        #expect(first.fileArea.settings.textSize == 15)
    }

    /// Not in section 7 of the design; its rule C6. A window taken from a folder on one volume
    /// to the folder at the same path on another volume with the same key shows another folder:
    /// what the user was doing in the list's header (here a click to sort, the mouse still
    /// down) was for the first, and is recorded for neither. Told by the key alone, the two were
    /// one folder, and the click sorted the second. The same folder shown again (followed after
    /// a rename, say) keeps the click.
    @Test func windowGoingToTheOtherVolumeAtTheSamePathIsAChangeOfFolder() async throws {
        for folder in ["m1/t/P", "m2/t/P"] { try scratch.makeFolder(folder) }
        let store = try FolderSettingsStore(databaseURL: nil)
        func onVolume(_ mount: String) -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: "MX-TEST-ONE-KEY", path: "t/P"), url: url(mount + "/t/P"), inode: 0,
                volumeRootPath: path(mount), supportsPersistentIDs: false)
        }
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        controller.show(identityForTesting: onVolume("m1"))
        #expect(await settled(controller))
        let list = controller.fileArea.list

        list.onHeaderTrackingBegan = { controller.show(identityForTesting: onVolume("m2")) }
        list.simulateHeaderMouseClick(.kind)
        list.onHeaderTrackingBegan = nil
        #expect(controller.folder == onVolume("m2"))
        #expect(store.storedFolderCount == 0)
        #expect(controller.fileArea.settings.sortKey == .name)

        list.onHeaderTrackingBegan = { controller.show(identityForTesting: onVolume("m2")) }
        list.simulateHeaderMouseClick(.kind)
        list.onHeaderTrackingBegan = nil
        #expect(store.overrides(for: onVolume("m2")).sortKey == .kind)
        #expect(store.storedFolderCount == 1)
    }

    // MARK: The folders held above

    /// The folders above a folder of a FAT or exFAT volume are recognised by their stamp
    /// (`fstat` of the descriptor held, `lstat` of the place), whatever the descriptor says of
    /// its path: there `F_GETPATH` spells a folder as the kernel holds it now, which is not how
    /// the key spells it, and compared with it by bytes a folder held was let go and opened
    /// again at every look, with whatever its kqueue had to tell. The descriptor's path is not
    /// asked at all. A held folder keeps the spelling it was found under as its place, and the
    /// key's as its key. A folder told gone is never kept, also when the folder made at its
    /// place has its whole stamp (FAT gives it its inode, and its birth time within 2 s).
    @Test func folderAboveIsKeptHeldByItsStampWhateverItsDescriptorSpells() throws {
        for folder in ["t/Pc/a", "u/b"] { try scratch.makeFolder(folder) }
        let folder = try found("t/Pc/a")
        let held = FolderAncestry {}
        held.holdShown(folder.path, keeping: false)
        held.holdAbove(folder)
        let first = held.above
        #expect(Array(first.map(\.key).prefix(3)) == [key("t/Pc"), key("t"), rootKey])
        #expect(first.last?.key.contains("/") == false)

        var asked = 0
        held.descriptorPathForTesting = { $0?.uppercased() }
        held.onDescriptorPathReadForTesting = { _ in asked += 1 }
        held.holdAbove(folder)
        #expect(held.above.count == first.count)
        #expect(zip(held.above, first).allSatisfy { $0 === $1 })
        #expect(asked == 0)

        // Found under another spelling than its key's: the listing says "PC", the kernel "Pc".
        let respelled = FolderIdentity(
            key: FolderKey(volume: folder.key.volume, path: key("t/PC/a")), url: folder.url, inode: folder.inode,
            volumeRootPath: folder.volumeRootPath, supportsPersistentIDs: false, keyedByListing: true,
            foundPath: key("t/Pc/a"))
        held.holdAbove(respelled)
        #expect(zip(held.above, first).allSatisfy { $0 === $1 })
        #expect(held.above.first.map { bytes($0.key) } == bytes(key("t/PC")))
        #expect(held.above.first.map { bytes($0.path) } == bytes(path("t/Pc")))
        #expect(asked == 0)
        held.descriptorPathForTesting = nil
        held.onDescriptorPathReadForTesting = nil

        // Another folder's: the folders above both are kept, the others opened.
        held.holdAbove(try found("u/b"))
        #expect(Array(held.above.map(\.key).prefix(2)) == [key("u"), rootKey])
        #expect(held.above.first.map { $0 !== first[0] && $0 !== first[1] } == true)
        #expect(zip(held.above.dropFirst(), first.dropFirst(2)).allSatisfy { $0 === $1 })

        // Told gone, and another folder at its place with its stamp: opened anew.
        held.holdAbove(folder)
        let pc = try #require(held.above.first)
        let deleted = try #require(FolderAncestry.stamp(at: path("t/Pc")))
        try FileManager.default.removeItem(at: url("t/Pc"))
        try scratch.makeFolder("t/Pc/a")
        let made = try #require(FolderAncestry.stamp(at: path("t/Pc")))
        held.stampsForTesting = { $0 == made ? deleted : $0 }
        held.deletedFolderStampForTesting = deleted
        held.read()
        #expect(pc.isGone)
        held.holdAbove(try found("t/Pc/a"))
        #expect(held.above.first.map { $0 !== pc } == true)
        #expect(held.above.first?.isGone == false)
    }
}

extension FolderSpellingTests {
    /// What a window's look does to the spelling of keys (`FolderSpelling`), and with it.
    ///
    /// Inside `FolderSpellingTests`, to run in turn with its tests: the table, the pass count
    /// and the listing model are the whole process's. Each test here runs on the main actor
    /// without suspending, so no window of another suite reads a note in the middle of one, and
    /// lets go of the model it set itself.
    @Suite("A window's look and the spelling of keys")
    @MainActor
    struct LookTests {
        let scratch: Scratch
        /// The scratch folder as `realpath` spells it, and its key on its volume taken as listed.
        let root: String
        let rootKey: String

        init() throws {
            scratch = try Scratch()
            root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
            rootKey = try #require(FolderIdentity.resolve(scratch.root, keyedByPath: true)).key.path
        }

        private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

        private func make(_ relative: String) throws {
            try #require(mkdir(root + "/" + relative, 0o755) == 0, "mkdir \(relative): errno \(errno)")
        }

        private func inode(_ relative: String) throws -> UInt64 {
            var info = stat()
            try #require(lstat(root + "/" + relative, &info) == 0, "lstat \(relative): errno \(errno)")
            try #require(FolderIdentity.isRealInode(UInt64(info.st_ino)), "the scratch volume's inodes are above UInt32.max")
            return UInt64(info.st_ino)
        }

        private nonisolated static func list(_ byInode: [UInt64: [Listed]]) {
            FolderSpelling.setListingForTesting { directory in
                var info = stat()
                return lstat(directory, &info) == 0 ? byInode[UInt64(info.st_ino)] : nil
            }
        }

        /// Any kqueue note a window on a FAT or exFAT volume reads empties the spelling table: a
        /// folder held was renamed, deleted or revoked, so a name remembered may be an old one. A
        /// read with nothing to read forgets nothing: a look costs no listing pass then. (A
        /// window on a volume that keeps inodes forgets nothing:
        /// `SeenGoneTests.deletionToldAloneIsReadOnceMoreOnlyOnAListedVolume`.)
        @Test func anyNoteEmptiesTheSpellingTable() throws {
            for folder in ["Photos", "Photos/a", "Other"] { try make(folder) }
            func passes() -> Int {
                let before = FolderSpelling.passCountForTesting
                _ = FolderSpelling.keyPath(ofRelative: "photos/a", belowMount: root)
                return FolderSpelling.passCountForTesting - before
            }
            let other = try #require(
                FolderIdentity.resolve(URL(fileURLWithPath: root + "/Other", isDirectory: true), keyedByPath: true))
            let held = FolderAncestry {}
            held.holdShown(other.path, keeping: false)
            // The folders above held too: the window's folder is on a listed volume.
            held.holdAbove(other)
            let shown = try #require(held.shown)
            FolderSpelling.forgetAll()
            #expect(passes() == 2)
            #expect(passes() == 0)
            held.read()
            #expect(passes() == 0)

            // A note of the volume's own: the folder held renamed.
            #expect(Darwin.rename(root + "/Other", root + "/Other2") == 0)
            held.read()
            #expect(passes() == 2)
            #expect(passes() == 0)
            held.read()
            #expect(passes() == 0)

            // Whatever a note tells, as a test delivers it; also one for a folder no longer held.
            let notes: [(Int32, Int32)] = [
                (shown.descriptor, NOTE_RENAME), (shown.descriptor, NOTE_DELETE | NOTE_RENAME), (shown.descriptor, NOTE_REVOKE),
                (shown.descriptor, NOTE_DELETE), (-1, NOTE_RENAME),
            ]
            for (descriptor, told) in notes {
                held.deliveriesForTesting = [[(descriptor, UInt32(told))], []]
                held.read()
                #expect(passes() == 2, "\(told)")
                #expect(passes() == 0, "\(told)")
            }
            held.deliveriesForTesting = [[]]
            held.read()
            #expect(passes() == 0)
            held.deliveriesForTesting = nil
        }

        /// Not in section 7 of the design; its rule A5. The folder above the shown one is listed
        /// "PHOTOS" while the kernel spells it "Photos" (another process looked it up so). Its
        /// key is the listed one, and where it is now is spelled the same way: it did not move.
        /// It is held by the spelling it was found under. Spelled as its descriptor says, each
        /// look told the store that it had moved from "PHOTOS" to "Photos", and its row went
        /// there, away from its key [measured on FAT32, exFAT and FAT16: WP4 report, part 3].
        @Test func folderAboveSpelledOtherwiseByTheKernelIsNotToldMoved() throws {
            for folder in ["t", "t/Photos", "t/Photos/a"] { try make(folder) }
            Self.list([try inode("t"): [(try inode("t/Photos"), true, bytes("PHOTOS"))]])
            FolderSpelling.forgetAll()
            defer {
                FolderSpelling.setListingForTesting(nil)
                FolderSpelling.forgetAll()
            }
            func found(_ relative: String) throws -> FolderIdentity {
                try #require(FolderIdentity.resolve(URL(fileURLWithPath: root + "/" + relative, isDirectory: true), keyedByPath: true))
            }
            let folder = try found("t/Photos/a")
            try #require(bytes(folder.key.path) == bytes(rootKey + "/t/PHOTOS/a"))
            try #require(folder.foundPath.map(bytes) == bytes(rootKey + "/t/Photos/a"))

            let held = FolderAncestry {}
            held.holdShown(folder.path, keeping: false)
            held.holdAbove(folder)
            let photos = try #require(held.above.first)
            #expect(bytes(photos.key) == bytes(rootKey + "/t/PHOTOS"))
            #expect(bytes(photos.path) == bytes(root + "/t/Photos"))
            let placed = held.placed(above: folder)
            #expect(placed.count == held.above.count)
            #expect(placed.first?.held === photos)
            #expect(placed.first.map { bytes($0.move.new.key.path) } == bytes(rootKey + "/t/PHOTOS"))
            #expect(placed.allSatisfy { bytes($0.move.old.key.path) == bytes($0.move.new.key.path) })

            // Through a window: a look leaves the row of the folder above at its key.
            let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
            defer { store.close() }
            store.update(try found("t/Photos")) { $0.sortKey = .size }
            let before = try storedRows(in: scratch.databaseURL)
            #expect(before.map(\.path) == [bytes(rootKey + "/t/PHOTOS")])
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            controller.findsFoldersKeyedByPathForTesting = true
            defer { controller.close() }
            #expect(controller.navigate(to: URL(fileURLWithPath: root + "/t/Photos/a", isDirectory: true)))
            #expect(controller.folder == folder)
            controller.folderMayHaveChangedForTesting()
            #expect(try storedRows(in: scratch.databaseURL) == before)
            #expect(controller.folder == folder)
        }

        /// Rule B15h: each folder a window holds on a FAT or exFAT volume keeps what the listing
        /// pass that spelled its name told of it (`Held.look`): whether it was listed alike, and
        /// when that pass began. Taken from the passes that find the folder anyway: holding
        /// costs no pass of any kind. Found again from the names known, the folder brings the
        /// looks of the passes that found those names, and again no pass is made.
        @Test func heldFoldersKeepWhatTheSpellingPassesToldAtNoPass() throws {
            for folder in ["t", "t/P", "t/P/a"] { try make(folder) }
            let p = try inode("t/P")
            Self.list([try inode("t"): [(p, true, bytes("P")), (p + 1_000_000, true, bytes("P"))]])
            FolderSpelling.forgetAll()
            defer {
                FolderSpelling.setListingForTesting(nil)
                FolderSpelling.forgetAll()
            }
            func counts() -> [Int] {
                [FolderSpelling.passCountForTesting, FolderSpelling.alikePassCountForTesting, FolderSpelling.leftPassCountForTesting]
            }
            func found() throws -> FolderIdentity {
                try #require(FolderIdentity.resolve(URL(fileURLWithPath: root + "/t/P/a", isDirectory: true), keyedByPath: true))
            }
            let began = Date().timeIntervalSince1970
            var before = counts()
            let folder = try found()
            #expect(counts()[0] > before[0])

            before = counts()
            let held = FolderAncestry {}
            held.holdShown(folder.path, keeping: false)
            held.holdAbove(folder)
            #expect(counts() == before)
            let shown = try #require(held.shown?.look)
            #expect(!shown.listedAlike)
            #expect(shown.at >= began && shown.at <= Date().timeIntervalSince1970)
            let parent = try #require(held.above.first)
            #expect(bytes(parent.key) == bytes(rootKey + "/t/P"))
            #expect(parent.look?.listedAlike == true)
            #expect(held.above.dropFirst().first?.look?.listedAlike == false)

            // From the names known: no pass, the same looks.
            before = counts()
            held.holdAbove(try found())
            #expect(counts() == before)
            #expect(held.shown?.look?.at == shown.at)
            #expect(held.above.first?.look?.listedAlike == true)
        }
    }
}
