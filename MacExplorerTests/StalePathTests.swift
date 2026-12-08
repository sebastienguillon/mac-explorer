import AppKit
import Darwin
import Foundation
import os
import SQLite3
import Testing

@testable import MacExplorer

/// `fsgetpath` can go on answering for a deleted folder with the path it had, for minutes and
/// across relaunches of the app: on APFS, after `rm -rf P; mkdir -p P/s P/a` with a window on
/// P/a, it named the deleted P at ".../t/P", where the new P stood (another inode), in 5 runs of
/// 16 [measured: known/remake, `remake.sh apfs` on the build before the fix, `stale-variants.sh`].
/// Believed, that answer made the deleted P a folder living elsewhere: the new P and P/a kept
/// the defaults, and a redone Apply to Subfolders wrote a row for the deleted folder. The answer
/// is now checked (`FolderIdentity.locationOfFolder`): a path that names another folder, or
/// nothing, is not believed, and a folder the file system no longer finds by its ID is gone.
/// The tests make `fsgetpath` answer so through `fsgetpathAnswersForTesting`.
@Suite("A deleted folder's stale path is not believed", .serialized)
@MainActor
struct StalePathTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func identity(_ relative: String) throws -> FolderIdentity { try scratch.identity(relative) }

    /// From now on `fsgetpath` answers `path` for `folder`'s inode, whatever became of the folder.
    private func fsgetpathKeepsAnswering(_ path: String, for folder: FolderIdentity) {
        FolderIdentity.fsgetpathAnswersForTesting.withLock { $0[folder.inode] = path }
    }

    /// The file system answers for `folder`'s inode again (the stale answer ended).
    private func fsgetpathAnswersAgain(for folder: FolderIdentity) {
        FolderIdentity.fsgetpathAnswersForTesting.withLock { $0[folder.inode] = nil }
    }

    /// The inode each row is stored under, by path, read from the file without the store.
    private func rowInodes() throws -> [String: UInt64] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
            sqlite3_prepare_v2(db, "SELECT path, inode FROM folder_views", -1, &statement, nil) == SQLITE_OK
        else { throw CocoaError(.fileReadUnknown) }
        var result: [String: UInt64] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            result[String(cString: sqlite3_column_text(statement, 0))] = UInt64(bitPattern: sqlite3_column_int64(statement, 1))
        }
        return result
    }

    /// An offscreen window (never ordered in) on `relative`, listed and watched.
    private func window(_ store: FolderSettingsStore, at relative: String) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: try identity(relative).url))
        #expect(await shows(controller, relative))
        return controller
    }

    /// The window shows the folder now at `relative` (its inode too), watched.
    private func shows(_ controller: BrowserWindowController, _ relative: String) async -> Bool {
        await eventually {
            guard let expected = try? identity(relative), let shown = controller.folder else { return false }
            return shown.path == expected.path && shown.inode == expected.inode && controller.isWatchingFolder
                && !controller.isBusy
        }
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

    // MARK: Where a folder is

    /// A deleted folder that `fsgetpath` still answers for is gone, whatever stands at the path
    /// it names: a folder made again (another inode), nothing, a file where the folder above
    /// was, or nothing in a Trash (moved there, then the Trash emptied: gone, not in a Trash).
    /// Before the fix the answer was believed: living at that path, or in a Trash.
    @Test(arguments: ["a folder made again", "nothing", "a file above", "nothing, in a Trash"])
    func deletedFolderStillAnsweredForIsGone(atItsPath: String) throws {
        try scratch.makeFolder("t/P/a")
        try scratch.makeFolder("t/.Trash")
        let root = try identity("t")
        let old = try identity("t/P/a")
        var answer = old.path
        try FileManager.default.removeItem(at: scratch.url("t/P"))
        switch atItsPath {
        case "a folder made again": try scratch.makeFolder("t/P/a")
        case "a file above": try scratch.makeFile("t/P", bytes: 1)
        case "nothing, in a Trash": answer = try identity("t/.Trash").path + "/a"
        default: break
        }
        fsgetpathKeepsAnswering(answer, for: old)
        defer { fsgetpathAnswersAgain(for: old) }
        #expect(root.locationOfFolder(withInode: old.inode) == .gone)
    }

    /// A folder that is alive is never gone, whatever `fsgetpath` answers: named where another
    /// folder stands, or where nothing does (it moved at that instant, say), its place cannot be
    /// told. Before the fix it was taken as living at the path named.
    @Test func livingFolderAnsweredForElsewhereIsNeverGone() throws {
        try scratch.makeFolder("t/F")
        try scratch.makeFolder("t/G")
        let root = try identity("t")
        let folder = try identity("t/F")
        defer { fsgetpathAnswersAgain(for: folder) }
        fsgetpathKeepsAnswering(try identity("t/G").path, for: folder)
        #expect(root.locationOfFolder(withInode: folder.inode) == .unknown)
        fsgetpathKeepsAnswering(root.path + "/nowhere", for: folder)
        #expect(root.locationOfFolder(withInode: folder.inode) == .unknown)
        fsgetpathAnswersAgain(for: folder)
        #expect(root.locationOfFolder(withInode: folder.inode) == .at(folder.path))
    }

    /// What held before still holds: a folder in place, renamed or moved is where it is, one in
    /// a Trash is in a Trash, one deleted is gone; also asked through a folder that is gone.
    @Test func foldersAreFoundWhereTheyAre() throws {
        for folder in ["t/A", "t/B", "t/C", "t/D", "t/Other", "t/.Trash"] { try scratch.makeFolder(folder) }
        let root = try identity("t")
        let a = try identity("t/A")
        let b = try identity("t/B")
        let c = try identity("t/C")
        let d = try identity("t/D")
        #expect(root.locationOfFolder(withInode: a.inode) == .at(a.path))
        try scratch.move("t/B", to: "t/B2")
        #expect(root.locationOfFolder(withInode: b.inode) == .at(try identity("t/B2").path))
        try scratch.move("t/C", to: "t/Other/C")
        #expect(root.locationOfFolder(withInode: c.inode) == .at(try identity("t/Other/C").path))
        try scratch.move("t/D", to: "t/.Trash/D")
        #expect(root.locationOfFolder(withInode: d.inode) == .inTrash)
        try FileManager.default.removeItem(at: scratch.url("t/A"))
        #expect(root.locationOfFolder(withInode: a.inode) == .gone)
        #expect(a.locationOfFolder(withInode: b.inode) == .at(try identity("t/B2").path))
        #expect(a.locatedNow() == nil)
        #expect(b.locatedNow() == (try identity("t/B2")))
        #expect(d.locatedNow() == d)
    }

    /// A folder inside one the app may not look into is never gone: `fsgetpath` refuses to
    /// answer [measured: EACCES], so its place cannot be told, as before. And an answer the app
    /// cannot check (here made up: a path in that folder) stands as it did, never disproved.
    @Test func folderTheAppMayNotLookAtIsNeverGone() throws {
        try scratch.makeFolder("t/Locked/Inner")
        let root = try identity("t")
        let inner = try identity("t/Locked/Inner")
        let locked = scratch.url("t/Locked").path
        #expect(chmod(locked, 0) == 0)
        defer {
            chmod(locked, 0o755)
            fsgetpathAnswersAgain(for: inner)
        }
        #expect(root.locationOfFolder(withInode: inner.inode) == .unknown)
        #expect(inner.locationOfFolder(withInode: inner.inode) == .unknown)
        fsgetpathKeepsAnswering(inner.path, for: inner)
        #expect(root.locationOfFolder(withInode: inner.inode) == .at(inner.path))
    }

    /// `fsgetpath` may spell a folder's path otherwise than the app does (through
    /// /System/Volumes/Data, where the app keeps the firmlinked form): the answer is checked by
    /// device and inode, never by its spelling. Asked through that spelling too.
    @Test func answerSpelledThroughTheDataVolumeIsBelieved() throws {
        try scratch.makeFolder("t/F")
        let root = try identity("t")
        let folder = try identity("t/F")
        let spelled = "/System/Volumes/Data" + folder.path
        // The scratch folder is on the startup disk's Data volume, behind a firmlink.
        try #require(FolderIdentity.canonicalPath(of: URL(fileURLWithPath: spelled)) == folder.path)
        let through = FolderIdentity(
            key: root.key, url: URL(fileURLWithPath: "/System/Volumes/Data" + root.path, isDirectory: true),
            inode: root.inode, volumeRootPath: root.volumeRootPath, supportsPersistentIDs: true)
        #expect(through.locationOfFolder(withInode: folder.inode) == .at(folder.path))
        fsgetpathKeepsAnswering(spelled, for: folder)
        defer { fsgetpathAnswersAgain(for: folder) }
        #expect(root.locationOfFolder(withInode: folder.inode) == .at(spelled))
    }

    /// A folder on the startup disk's System volume is found where it is. There `statfs` gives
    /// another volume ID than the device `lstat` gives (the Data volume's) [measured:
    /// known/remake, `measure-system.out`]: compared with each other, every folder there would
    /// be one whose place cannot be told.
    @Test func folderOnTheSystemVolumeIsFound() throws {
        let applications = try #require(FolderIdentity.resolve(URL(fileURLWithPath: "/System/Applications")))
        let utilities = try #require(FolderIdentity.resolve(URL(fileURLWithPath: "/System/Applications/Utilities")))
        #expect(applications.locationOfFolder(withInode: utilities.inode) == .at(utilities.path))
    }

    // MARK: Adoption

    /// A tree deleted and made again at the same paths (`rm -rf P; mkdir -p P/s P/a`: an archive
    /// extracted again), the deleted P still answered for at its path: the new folders take the
    /// rows of the old ones, whichever is shown first, at once and after a relaunch. Before the
    /// fix P was taken as living elsewhere (no adoption), and P/a was refused because its old
    /// parent "did not move away": both kept the defaults [`remake.sh apfs`].
    @Test(arguments: [true, false])
    func treeMadeAgainTakesTheChoicesOfTheOneDeleted(subfolderFirst: Bool) throws {
        try scratch.makeFolder("t/P/s")
        try scratch.makeFolder("t/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        store.update(try identity("t/P"), bySize)
        store.update(try identity("t/P/s")) { $0.textSize = 12 }
        store.update(try identity("t/P/a")) { $0.textSize = 11 }
        let old = try identity("t/P")
        try FileManager.default.removeItem(at: scratch.url("t/P"))
        try scratch.makeFolder("t/P/s")
        try scratch.makeFolder("t/P/a")
        fsgetpathKeepsAnswering(old.path, for: old)
        defer { fsgetpathAnswersAgain(for: old) }
        store.discardCache()

        if subfolderFirst {
            #expect(store.overrides(for: try identity("t/P/a")).textSize == 11)
            #expect(store.overrides(for: try identity("t/P")).sortKey == .size)
        } else {
            #expect(store.overrides(for: try identity("t/P")).sortKey == .size)
            #expect(store.overrides(for: try identity("t/P/a")).textSize == 11)
        }
        #expect(store.overrides(for: try identity("t/P/s")).textSize == 12)
        // The rows are the new folders' now.
        let inodes = try rowInodes()
        for folder in ["t/P", "t/P/s", "t/P/a"] {
            let made = try identity(folder)
            #expect(inodes[made.key.path] == made.inode, "\(folder)")
        }
        #expect(store.storedFolderCount == 3)
        let relaunched = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { relaunched.close() }
        #expect(relaunched.overrides(for: try identity("t/P/a")).textSize == 11)
        #expect(relaunched.overrides(for: try identity("t/P")).sortKey == .size)
    }

    /// The same as a window sees it: showing P/a while the tree is deleted and made again, it
    /// shows the new P/a with the old one's choice [`remake.sh apfs`: the window showed the
    /// defaults in the runs where `fsgetpath` still answered for the deleted P].
    @Test func windowOnATreeMadeAgainShowsItsChoices() async throws {
        try scratch.makeFolder("t/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        store.update(try identity("t/P"), bySize)
        store.update(try identity("t/P/a")) { $0.textSize = 11 }
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        #expect(controller.fileArea.settings.textSize == 11)
        let old = try identity("t/P")
        try FileManager.default.removeItem(at: scratch.url("t/P"))
        try scratch.makeFolder("t/P/a")
        fsgetpathKeepsAnswering(old.path, for: old)
        defer { fsgetpathAnswersAgain(for: old) }
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/P/a"))
        #expect(controller.fileArea.settings.textSize == 11)
        #expect(store.overrides(for: try identity("t/P")).sortKey == .size)
    }

    // MARK: Undo and redo

    /// Apply from P (sorted by size) to a and d, undone; then d deleted and made again, the
    /// deleted d still answered for at its path; then the Apply redone: the deleted d is left
    /// out, as any deleted target is, so the new d has nothing, now and once the stale answer has
    /// ended. Before the fix the redo wrote a row for the deleted d, which the new d took once
    /// `fsgetpath` no longer answered for it.
    @Test func redoOfApplyLeavesOutAFolderDeletedAndMadeAgain() async throws {
        for folder in ["t/P/a", "t/P/d"] { try scratch.makeFolder(folder) }
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/P")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged(bySize) }
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply from P did not run")
            return
        }
        undo.undo()
        await waitUntilIdle(controller)
        #expect(store.storedFolderCount == 1)
        let old = try identity("t/P/d")
        try FileManager.default.removeItem(at: scratch.url("t/P/d"))
        try scratch.makeFolder("t/P/d")
        fsgetpathKeepsAnswering(old.path, for: old)
        defer { fsgetpathAnswersAgain(for: old) }

        undo.redo()
        await waitUntilIdle(controller)
        #expect(store.overrides(for: try identity("t/P/a")).sortKey == .size)
        #expect(store.storedFolderCount == 2)  // P and a: none for the deleted d
        #expect(store.overrides(for: try identity("t/P/d")).isEmpty)
        fsgetpathAnswersAgain(for: old)
        store.discardCache()
        #expect(store.overrides(for: try identity("t/P/d")).isEmpty)
        let relaunched = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { relaunched.close() }
        #expect(relaunched.overrides(for: try identity("t/P/d")).isEmpty)
    }

    /// Apply from P gives build its options; build deleted and made again, the deleted one still
    /// answered for at its path: the new build takes Apply's row when shown (step 1), and Undo
    /// takes Apply's options back from it. Before the fix the new build kept the defaults.
    @Test func undoOfApplyReachesASubfolderMadeAgainAndStillAnsweredFor() async throws {
        try scratch.makeFolder("t/P/build")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/P")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged(bySize) }
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply from P did not run")
            return
        }
        let old = try identity("t/P/build")
        try FileManager.default.removeItem(at: scratch.url("t/P/build"))
        try scratch.makeFolder("t/P/build")
        fsgetpathKeepsAnswering(old.path, for: old)
        defer { fsgetpathAnswersAgain(for: old) }
        store.discardCache()
        #expect(store.overrides(for: try identity("t/P/build")).sortKey == .size)  // taken over

        undo.undo()
        await waitUntilIdle(controller)
        #expect(store.overrides(for: try identity("t/P/build")).isEmpty)
        #expect(store.storedFolderCount == 1)
    }

    /// Restore to Defaults in P/c, then P/c deleted, the deleted folder still answered for:
    /// at its path, where a folder was made again ("made again"), or in a Trash it was moved to
    /// and deleted from ("in a Trash"). Undo writes nothing, so the folder at its old place has
    /// nothing, now and once the stale answer has ended. Before the fix the folder answered for
    /// in a Trash was taken as being there: the undo wrote its choice at its old place, for a
    /// folder made there to take. (Answered for at its path, it was already found to be another
    /// folder, by its inode: `locatedNow`.)
    @Test(arguments: ["made again", "in a Trash"])
    func undoOfRestoreGivesAFolderDeletedAndStillAnsweredForNothing(answeredFor: String) async throws {
        try scratch.makeFolder("t/P/c")
        try scratch.makeFolder("t/.Trash")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/P/c")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged(bySize) }
        userAction(undo) { controller.userRestoredDefaults() }
        let old = try identity("t/P/c")
        defer { fsgetpathAnswersAgain(for: old) }
        if answeredFor == "in a Trash" {
            try scratch.move("t/P/c", to: "t/.Trash/c")
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, "t/P"))
            fsgetpathKeepsAnswering(try identity("t/.Trash/c").path, for: old)
            try FileManager.default.removeItem(at: scratch.url("t/.Trash/c"))
        } else {
            try FileManager.default.removeItem(at: scratch.url("t/P/c"))
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, "t/P"))
            fsgetpathKeepsAnswering(old.path, for: old)
        }
        try scratch.makeFolder("t/P/c")

        undo.undo()
        #expect(store.storedFolderCount == 0)
        #expect(store.overrides(for: try identity("t/P/c")).isEmpty)
        fsgetpathAnswersAgain(for: old)
        store.discardCache()
        #expect(store.overrides(for: try identity("t/P/c")).isEmpty)
    }

    /// An answer that leads to a folder with the inode asked about, but on another volume, is
    /// not believed: inode 2 is the root of every APFS volume, an image's and the startup
    /// disk's ("/") alike. Asked from a folder on the image, the answer "/" is not the image's
    /// root; asked from the startup disk, the image's mount point is not "/". Without the
    /// device in the comparison both were believed [APFS check F1, mutant M3; the test is the
    /// APFS check's `answerOnAnotherVolumeWithTheSameInodeIsNotBelieved`].
    ///
    /// Opt-in (`MX_VOLUME_TESTS=1`, `MX_VOLUME_DIR`): it makes a fresh APFS image, attached
    /// `-nobrowse` at a mount point of its own, detached and removed at the end.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
    func answerOnAnotherVolumeWithTheSameInodeIsNotBelieved() throws {
        let directory = try #require(ProcessInfo.processInfo.environment["MX_VOLUME_DIR"])
        let base = URL(fileURLWithPath: directory).appendingPathComponent("apfs-\(UUID().uuidString)")
        let mountPoint = base.appendingPathComponent("vol")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let imagePath = base.appendingPathComponent("apfs.dmg").path
        try #require(hdiutil(["create", "-quiet", "-size", "20m", "-fs", "APFS", "-volname", "MXSTALE2", imagePath]) == 0)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, imagePath]) == 0)
        defer { _ = hdiutil(["detach", mountPoint.path, "-force"]) }
        let image = try #require(FolderIdentity.canonicalPath(of: mountPoint))
        func folder(_ path: String) throws -> FolderIdentity {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            return try #require(FolderIdentity.resolve(URL(fileURLWithPath: path, isDirectory: true)))
        }
        func answer(_ path: String?) { FolderIdentity.fsgetpathAnswersForTesting.withLock { $0[2] = path } }
        defer { answer(nil) }

        let onImage = try folder(image + "/here")
        #expect(onImage.supportsPersistentIDs)
        #expect(onImage.volumeRootPath == image)
        var info = stat()
        try #require(lstat(image, &info) == 0 && info.st_ino == 2)
        try #require(lstat("/", &info) == 0 && info.st_ino == 2)
        // As the file system answers: the image's root.
        #expect(onImage.locationOfFolder(withInode: 2) == .at(image))
        answer("/")
        #expect(onImage.locationOfFolder(withInode: 2) == .unknown)

        let onStartup = try folder(try #require(FolderIdentity.canonicalPath(of: scratch.root)) + "/here")
        answer(image)
        #expect(onStartup.locationOfFolder(withInode: 2) == .unknown)
    }
}
