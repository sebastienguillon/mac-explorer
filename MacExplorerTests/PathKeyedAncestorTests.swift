import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// On a volume keyed by path (FAT, exFAT, network shares), a folder ABOVE the shown one renamed
/// or moved takes its own choices and those of everything in it along: the window holds a
/// descriptor on each folder above its own, sees where each one went, and tells the store. A
/// folder found at an old name, or one that only stands where the shown folder went, gets
/// nothing. Before the fix the window told only its own folder's move: P renamed Q while showing
/// P/a left the choices of P and P/b at the old paths, shown by folders made there later, and the
/// undo of Apply wrote there too [fatfix round 1, `parentmove.sh fat`, `parentundo.sh fat`].
///
/// Windows are offscreen (never ordered in) and take every folder as keyed by path
/// (`findsFoldersKeyedByPathForTesting`): the scratch volume keeps inodes, as FAT and exFAT keep
/// a folder's inode and birth time through renames and moves [measured on `-nobrowse` images].
/// What it cannot do (FAT giving a new folder a deleted one's inode and birth time) the windows
/// are told to model (`FolderAncestry.stampsForTesting`). Trees are made a minute old
/// (`backdateFolders`), as folders made before a window shows them are.
@Suite("Folders above a path-keyed folder follow it", .serialized)
@MainActor
struct PathKeyedAncestorTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    // MARK: Helpers

    /// `relative` as a folder on a volume keyed by path, whether or not it exists now.
    private func keyed(_ relative: String) throws -> FolderIdentity {
        let root = try scratch.identity("")
        return FolderIdentity(
            key: FolderKey(volume: root.key.volume, path: root.key.path + "/" + relative),
            url: root.url.appendingPathComponent(relative, isDirectory: true), inode: 0,
            volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false)
    }

    private func path(_ relative: String) throws -> String { try scratch.identity(relative).path }

    private func own(_ store: FolderSettingsStore, _ relative: String) throws -> FolderViewOverrides {
        store.overrides(for: try keyed(relative))
    }

    /// An offscreen window on `relative`, its folders taken as keyed by path, listed and watched.
    private func window(_ store: FolderSettingsStore, at relative: String) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.findsFoldersKeyedByPathForTesting = true
        #expect(controller.navigate(to: try scratch.identity(relative).url))
        #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
        #expect(controller.folder?.supportsPersistentIDs == false)
        return controller
    }

    private func shows(_ controller: BrowserWindowController, _ relative: String) async -> Bool {
        guard let expected = try? path(relative) else { return false }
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

    /// The folders `held` holds above `shown` that moved, each "old>new" relative to the scratch
    /// folder (those that stayed left out).
    private func moved(_ held: FolderAncestry, above shown: String) throws -> [String] {
        let base = try scratch.identity("").key.path
        return held.placed(above: try keyed(shown)).map(\.move).filter { !$0.old.key.path.utf8.elementsEqual($0.new.key.path.utf8) }.map {
            "\($0.old.key.path.dropFirst(base.count + 1))>\($0.new.key.path.dropFirst(base.count + 1))"
        }
    }

    /// The folders above `shown` that moved while `change` ran, as a window holding them finds them.
    private func movesAbove(_ shown: String, _ change: () throws -> Void) throws -> [String] {
        let held = FolderAncestry {}
        let folder = try keyed(shown)
        held.holdShown(folder.path, keeping: false)
        held.holdAbove(folder)
        try change()
        held.read()
        return try moved(held, above: shown)
    }

    /// A folder made, or renamed, with `relative` spelled exactly as given (`FileManager` and
    /// `URL` decompose names): "P\u{E9}" is composed, "Pe\u{301}" decomposed.
    private func makeFolderSpelled(_ relative: String) throws {
        #expect(Darwin.mkdir(try path("") + "/" + relative, 0o755) == 0, "\(relative)")
    }

    private func renameSpelled(_ old: String, _ new: String) throws {
        #expect(Darwin.rename(try path("") + "/" + old, try path("") + "/" + new) == 0)
    }

    /// The bytes of a key's last component, to tell spellings apart (String equality does not).
    private func lastComponentBytes(_ controller: BrowserWindowController, up: Int = 0) -> [UInt8] {
        let components = (controller.folder?.key.path ?? "").utf8.split(separator: UInt8(ascii: "/"))
        return components.count > up ? Array(components[components.count - 1 - up]) : []
    }

    /// P sorted by size, P/a text 11 (with a/deep icons 32), P/b text 15, P/c nothing, t thumbnails.
    private func makeTree(_ store: FolderSettingsStore) throws {
        for folder in ["t/P/a/deep", "t/P/b", "t/P/c", "u"] { try scratch.makeFolder(folder) }
        try scratch.backdateFolders()
        store.update(try keyed("t")) { $0.layout = .thumbnails }
        store.update(try keyed("t/P")) {
            $0.sortKey = .size
            $0.sortAscending = false
        }
        store.update(try keyed("t/P/a")) { $0.textSize = 11 }
        store.update(try keyed("t/P/a/deep")) { $0.iconSize = 32 }
        store.update(try keyed("t/P/b")) { $0.textSize = 15 }
        #expect(store.storedFolderCount == 5)
    }

    /// What `makeTree` stored, now under `p` (P's new path), and nothing at the old paths.
    private func treeFollowed(_ store: FolderSettingsStore, to p: String, a: String = "a") throws {
        #expect(try own(store, p).sortKey == .size, "\(p)")
        #expect(try own(store, p).sortAscending == false)
        #expect(try own(store, "\(p)/\(a)").textSize == 11)
        #expect(try own(store, "\(p)/\(a)/deep").iconSize == 32)
        #expect(try own(store, "\(p)/b").textSize == 15, "\(p)/b")
        #expect(try own(store, "\(p)/c").isEmpty)
        #expect(try own(store, "t").layout == .thumbnails)
        for old in ["t/P", "t/P/a", "t/P/a/deep", "t/P/b", "t/P/c"] where old != p && !old.hasPrefix(p + "/") {
            #expect(try own(store, old).isEmpty, "\(old)")
        }
        #expect(store.storedFolderCount == 5)
    }

    // MARK: The folders held

    /// Each folder held above the shown one is found where it went, by its descriptor: renamed in
    /// place (the folders between move with it, and are told too), moved to another parent,
    /// deeper or shallower, two of them renamed with the shown folder, and renamed while a new
    /// folder was made at its old name. A folder the shown one merely moved into is not one of
    /// them, and a folder above renamed away while the shown folder moved out of it is told
    /// where it went.
    @Test func foldersHeldAboveAreFoundWhereTheyWent() throws {
        for folder in ["t/P/x/a", "t/R", "v"] { try scratch.makeFolder(folder) }
        #expect(try movesAbove("t/P/x/a") { try scratch.move("t/P", to: "t/Q") } == ["t/P/x>t/Q/x", "t/P>t/Q"])
        #expect(try movesAbove("t/Q/x/a") { try scratch.move("t/Q", to: "v/Q") } == ["t/Q/x>v/Q/x", "t/Q>v/Q"])
        #expect(try movesAbove("v/Q/x/a") { try scratch.move("v/Q", to: "t/R/Q") } == ["v/Q/x>t/R/Q/x", "v/Q>t/R/Q"])
        #expect(try movesAbove("t/R/Q/x/a") { try scratch.move("t/R/Q", to: "Q") } == ["t/R/Q/x>Q/x", "t/R/Q>Q"])
        #expect(
            try movesAbove("Q/x/a") {
                try scratch.move("Q/x/a", to: "Q/x/c")
                try scratch.move("Q/x", to: "Q/y")
                try scratch.move("Q", to: "P")
            } == ["Q/x>P/y", "Q>P"])
        // The shown folder moved alone: into a new folder, or into one that was there.
        #expect(try movesAbove("P/y/c") { try scratch.move("P/y/c", to: "t/R/c") }.isEmpty)
        #expect(
            try movesAbove("t/R/c") {
                try scratch.makeFolder("New")
                try scratch.move("t/R/c", to: "New/c")
            }.isEmpty)
        #expect(
            try movesAbove("New/c") {
                try scratch.move("New", to: "Newer")
                try scratch.makeFolder("New/c")
            } == ["New>Newer"])
        #expect(
            try movesAbove("Newer/c") {
                try scratch.move("Newer", to: "Newer.old")
                try scratch.makeFolder("Other")
                try scratch.move("Newer.old/c", to: "Other/c")
            } == ["Newer>Newer.old"])
    }

    /// Two folders above that swapped names, and a change of case only (the same folder at both
    /// spellings where the volume ignores case: its kqueue tells NOTE_DELETE with NOTE_RENAME).
    @Test func foldersHeldAboveFollowSwappedNamesAndAChangeOfCase() throws {
        for folder in ["t/P/a", "t/R/b"] { try scratch.makeFolder(folder) }
        let p = FolderAncestry {}
        let r = FolderAncestry {}
        p.holdAbove(try keyed("t/P/a"))
        r.holdAbove(try keyed("t/R/b"))
        try scratch.move("t/P", to: "t/swap")
        try scratch.move("t/R", to: "t/P")
        try scratch.move("t/swap", to: "t/R")
        p.read()
        r.read()
        #expect(try moved(p, above: "t/P/a") == ["t/P>t/R"])
        #expect(try moved(r, above: "t/R/b") == ["t/R>t/P"])
        #expect(try movesAbove("t/R/a") { try renameSpelled("t/R", "t/r") } == ["t/R>t/r"])
    }

    /// What a held folder's kqueue tells, as on APFS, FAT and exFAT [measured, fatfix rounds 2 and
    /// 3, `spike/kq.out`, `spike/kqname.out`]: removed, replaced by a folder renamed over it, or
    /// renamed and then removed, it is gone. Renamed, or renamed to another spelling of its own
    /// name (NOTE_DELETE with NOTE_RENAME), also with a subfolder made or removed in it at the
    /// same time (NOTE_LINK, which is not asked for), it is not; nor with only a subfolder made
    /// in it. Before round 3 a respelling told with a subfolder's note was taken for a deletion
    /// [`caselink.sh`].
    @Test func heldFolderIsGoneOnlyWhenItIsDeleted() throws {
        var count = 0
        func gone(_ steps: (_ x: String, _ parent: String) throws -> Void) throws -> Bool {
            count += 1
            let parent = try path("") + "/k\(count)"
            try scratch.makeFolder("k\(count)/X/sub")
            let held = FolderAncestry {}
            held.holdShown(parent + "/X", keeping: false)
            try steps(parent + "/X", parent)
            held.read()
            return try #require(held.shown).isGone
        }
        func make(_ path: String) { #expect(Darwin.mkdir(path, 0o755) == 0, "\(path)") }
        func remove(_ path: String) { #expect(Darwin.rmdir(path) == 0, "\(path)") }
        func rename(_ old: String, _ new: String) { #expect(Darwin.rename(old, new) == 0, "\(new)") }
        #expect(try gone { x, _ in try FileManager.default.removeItem(atPath: x) })
        #expect(
            try gone { x, parent in
                remove(x + "/sub")
                make(parent + "/W")
                rename(parent + "/W", x)
            })
        #expect(
            try gone { x, parent in
                rename(x, parent + "/Y")
                try FileManager.default.removeItem(atPath: parent + "/Y")
            })
        #expect(try !gone { x, parent in rename(x, parent + "/Y") })
        #expect(try !gone { x, parent in rename(x, parent + "/x") })
        #expect(
            try !gone { x, parent in
                rename(x, parent + "/x")
                make(parent + "/x/new")
            })
        #expect(
            try !gone { x, parent in
                rename(x, parent + "/x")
                remove(parent + "/x/sub")
            })
        #expect(try !gone { x, _ in make(x + "/new") })
    }

    /// The stamp is the folder's own device, inode and birth time, to the nanosecond, as `lstat`
    /// gives them; a file, a link to a folder, or nothing has none.
    @Test func stampIsTheFoldersOwn() throws {
        try scratch.makeFolder("t/P")
        try scratch.makeFile("t/f", bytes: 1)
        try FileManager.default.createSymbolicLink(atPath: try path("t") + "/link", withDestinationPath: try path("t/P"))
        let folder = try path("t/P")
        var info = stat()
        #expect(lstat(folder, &info) == 0)
        let stamp = try #require(FolderAncestry.stamp(at: folder))
        #expect(stamp.device == Int64(info.st_dev))
        #expect(stamp.device != 0)
        #expect(stamp.inode == UInt64(info.st_ino))
        #expect(stamp.birthSeconds == Int(info.st_birthtimespec.tv_sec))
        #expect(stamp.birthNanoseconds == Int(info.st_birthtimespec.tv_nsec))
        #expect(stamp == FolderAncestry.Stamp(info))
        // Another folder made in the same step has another stamp here (another inode).
        try scratch.makeFolder("t/Q")
        #expect(FolderAncestry.stamp(at: try path("t/Q")) != stamp)
        #expect(FolderAncestry.stamp(at: try path("t") + "/f") == nil)
        #expect(FolderAncestry.stamp(at: try path("t") + "/link") == nil)
        #expect(FolderAncestry.stamp(at: try path("t") + "/none") == nil)
    }

    /// Moves seen by several windows at once: each window's own move as it is, each folder above
    /// once, and one that the windows place differently (or that a window's own folder places
    /// elsewhere) not at all.
    @Test func movesSeenTogetherTellEachFolderAboveOnce() throws {
        func move(_ old: String, _ new: String) throws -> (old: FolderIdentity, new: FolderIdentity) {
            (try keyed(old), try keyed(new))
        }
        let base = try scratch.identity("").key.path
        let gathered = FolderAncestry.gathered(
            own: [try move("P/a", "Q/a"), try move("P/b", "Q/b"), try move("S", "T")],
            above: [
                try move("P", "Q"), try move("P", "Q"), try move("R", "R1"), try move("R", "R2"), try move("S", "U"),
            ])
        #expect(
            gathered.map { "\($0.old.key.path.dropFirst(base.count + 1))>\($0.new.key.path.dropFirst(base.count + 1))" }
                == ["P/a>Q/a", "P/b>Q/b", "S>T", "P>Q"])
    }

    // MARK: Windows

    /// P renamed Q while the window shows P/a: P's choices go to Q, P/b's to Q/b, and so on,
    /// in the session and after a relaunch; folders made later at the old names get nothing.
    @Test func ancestorRenamedInPlaceTakesEverythingInItAlong() async throws {
        do {
            let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
            defer { store.close() }
            try makeTree(store)
            let controller = try await window(store, at: "t/P/a")
            defer { controller.close() }
            try scratch.move("t/P", to: "t/Q")
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, "t/Q/a"), "\(controller.folder?.path ?? "-")")
            try treeFollowed(store, to: "t/Q")
            try scratch.makeFolder("t/P/b")
            #expect(try own(store, "t/P").isEmpty)
            #expect(try own(store, "t/P/b").isEmpty)
        }
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        try treeFollowed(store, to: "t/Q")
    }

    /// P moved into another folder (t/P/a now u/P/a): t, which stayed, keeps its own choice.
    @Test func ancestorMovedToAnotherParentTakesEverythingInItAlong() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        try scratch.move("t/P", to: "u/P")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "u/P/a"), "\(controller.folder?.path ?? "-")")
        try treeFollowed(store, to: "u/P")
        #expect(try own(store, "u").isEmpty)
    }

    /// The folder above and the shown folder both renamed before the window looks (P/a now Q/c).
    @Test func ancestorAndShownFolderBothRenamed() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        try scratch.move("t/P/a", to: "t/P/c2")
        try scratch.move("t/P", to: "t/Q")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Q/c2"), "\(controller.folder?.path ?? "-")")
        try treeFollowed(store, to: "t/Q", a: "c2")
        #expect(try own(store, "t/Q/a").isEmpty)
    }

    /// P renamed Q, and a new P/b (and, in one case, a new P/a where the window's folder was)
    /// made before the window looks: the new folders get nothing, Q and what it holds get it
    /// all. A window whose folder's old place is taken shows the folder there, as elsewhere.
    @Test(arguments: [false, true])
    func newFolderAtTheOldAncestorNameGetsNothing(alsoAtTheShownFoldersPlace: Bool) async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        try scratch.move("t/P", to: "t/Q")
        try scratch.makeFolder("t/P/b")
        if alsoAtTheShownFoldersPlace { try scratch.makeFolder("t/P/a") }
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, alsoAtTheShownFoldersPlace ? "t/P/a" : "t/Q/a"), "\(controller.folder?.path ?? "-")")
        try treeFollowed(store, to: "t/Q")
        #expect((controller.fileArea.settings.textSize == 11) == !alsoAtTheShownFoldersPlace)
    }

    /// P renamed away and the shown folder moved into a new folder Q: Q is not P, so neither it
    /// nor anything in it gets P's choices; the shown folder's own go with it, and P's (with
    /// P/b's) go where the descriptor the window holds on P says it went.
    @Test func newFolderTheShownFolderMovedIntoGetsNothing() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        try scratch.move("t/P", to: "t/P.old")
        try scratch.makeFolder("t/Q/b")
        try scratch.move("t/P.old/a", to: "t/Q/a")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Q/a"), "\(controller.folder?.path ?? "-")")
        #expect(try own(store, "t/Q/a").textSize == 11)
        #expect(try own(store, "t/Q/a/deep").iconSize == 32)
        #expect(try own(store, "t/Q").isEmpty)
        #expect(try own(store, "t/Q/b").isEmpty)
        #expect(try own(store, "t/P.old").sortKey == .size)
        #expect(try own(store, "t/P.old/b").textSize == 15)
        #expect(try own(store, "t/P").isEmpty)
        #expect(store.storedFolderCount == 5)
    }

    /// The folder above replaced while the shown folder stays at its path (P renamed X, a new P
    /// made, P/a moved into it, before the window looks): the window finds its folder in place and
    /// holds the folders above again, as they are now. P/a then moved into X takes only its own
    /// choices: the new P is still at t/P, and X (the old P) is not given the new P's choice.
    @Test func folderAboveReplacedWhileTheShownFolderStaysIsRecordedAgain() async throws {
        try scratch.makeFolder("t/P/a")
        try scratch.backdateFolders()
        let store = try FolderSettingsStore(databaseURL: nil)
        store.update(try keyed("t/P/a")) { $0.textSize = 11 }
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        try scratch.move("t/P", to: "t/X")
        try scratch.makeFolder("t/P")
        try scratch.move("t/X/a", to: "t/P/a")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/P/a"))
        store.update(try keyed("t/P")) { $0.layout = .thumbnails }  // the new P's own choice

        try scratch.move("t/P/a", to: "t/X/a")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/X/a"), "\(controller.folder?.path ?? "-")")
        #expect(try own(store, "t/X/a").textSize == 11)
        #expect(try own(store, "t/P").layout == .thumbnails)
        #expect(try own(store, "t/X").isEmpty)
        #expect(store.storedFolderCount == 2)
    }

    /// Two windows under the folder that moved (and one above it, which did not move): the first
    /// to look moves everything at once; the second finds nothing left to move.
    @Test func twoWindowsUnderTheSameAncestor() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        let first = try await window(store, at: "t/P/a")
        let second = try await window(store, at: "t/P/b")
        let above = try await window(store, at: "t")
        defer {
            first.close()
            second.close()
            above.close()
        }
        try scratch.move("t/P", to: "t/Q")
        first.folderMayHaveChangedForTesting()
        #expect(await shows(first, "t/Q/a"))
        #expect(await shows(second, "t/Q/b"))
        #expect(await shows(above, "t"))
        try treeFollowed(store, to: "t/Q")
        #expect(second.fileArea.settings.textSize == 15)
        second.folderMayHaveChangedForTesting()
        above.folderMayHaveChangedForTesting()
        try await Task.sleep(for: .milliseconds(100))
        try treeFollowed(store, to: "t/Q")
    }

    /// Apply to Subfolders from P (P/b had its own text size, which Apply replaced), the window
    /// then on a target, P renamed Q: undo gives Q/b its 15 back and leaves Q/a with nothing,
    /// redo applies to both again, at their new places; a new P/b made at the old place keeps
    /// nothing all along.
    @Test func undoAndRedoOfApplyAfterTheSourceWasRenamed() async throws {
        for folder in ["t/P/a", "t/P/b"] { try scratch.makeFolder(folder) }
        try scratch.backdateFolders()
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: "t/P/b")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged { $0.textSize = 15 } }
        #expect(controller.navigate(to: scratch.url("t/P")))
        await waitUntilIdle(controller)
        userAction(undo) {
            controller.userChanged {
                $0.sortKey = .size
                $0.sortAscending = false
            }
        }
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply did not run")
            return
        }
        await waitUntilIdle(controller)
        #expect(try own(store, "t/P/b").textSize == nil)
        #expect(try own(store, "t/P/b").sortKey == .size)
        #expect(controller.navigate(to: scratch.url("t/P/a")))
        await waitUntilIdle(controller)

        try scratch.move("t/P", to: "t/Q")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Q/a"))
        try scratch.makeFolder("t/P/b")

        undo.undo()
        await waitUntilIdle(controller)
        #expect(try own(store, "t/Q/a").isEmpty)
        #expect(try own(store, "t/Q/b").textSize == 15)
        #expect(try own(store, "t/Q/b").sortKey == nil)
        #expect(try own(store, "t/Q").sortKey == .size)
        #expect(try own(store, "t/P/b").isEmpty)
        #expect(try own(store, "t/P").isEmpty)
        #expect(store.storedFolderCount == 2)

        undo.redo()
        await waitUntilIdle(controller)
        #expect(try own(store, "t/Q/a").sortKey == .size)
        #expect(try own(store, "t/Q/b").sortKey == .size)
        #expect(try own(store, "t/Q/b").textSize == nil)
        #expect(try own(store, "t/P/b").isEmpty)
        #expect(store.storedFolderCount == 3)

        undo.undo()
        await waitUntilIdle(controller)
        #expect(try own(store, "t/Q/a").isEmpty)
        #expect(try own(store, "t/Q/b").textSize == 15)
        #expect(try own(store, "t/P/b").isEmpty)
        #expect(store.storedFolderCount == 2)
    }

    /// Restore to Defaults in P, the window then on P/a, P renamed Q, a new P made: undo gives
    /// Q its choices back, never the new P.
    @Test func undoOfRestoreAfterTheFolderAboveWasRenamed() async throws {
        try scratch.makeFolder("t/P/a")
        try scratch.backdateFolders()
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/P")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged { $0.textSize = 15 } }
        userAction(undo) { controller.userRestoredDefaults() }
        #expect(try own(store, "t/P").isEmpty)
        #expect(controller.navigate(to: scratch.url("t/P/a")))
        await waitUntilIdle(controller)

        try scratch.move("t/P", to: "t/Q")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Q/a"))
        try scratch.makeFolder("t/P")

        undo.undo()
        #expect(try own(store, "t/Q").textSize == 15)
        #expect(try own(store, "t/P").isEmpty)
        #expect(store.storedFolderCount == 1)
        undo.redo()
        #expect(try own(store, "t/Q").isEmpty)
        #expect(store.storedFolderCount == 0)
        undo.undo()
        #expect(try own(store, "t/Q").textSize == 15)
        #expect(try own(store, "t/P").isEmpty)
    }

    /// A window size given (Zoom, Fill) is recorded once it settles, here at the latest when the
    /// window closes, after its folder was renamed and the window followed: it is the renamed
    /// folder's, and a folder made later at the old name gets nothing. Before the fix it was
    /// written at the old name [fatfix round 3].
    @Test func windowSizeSettlingAfterARenameIsTheRenamedFolders() async throws {
        try scratch.makeFolder("t/X")
        try scratch.backdateFolders()
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/X")
        let frame = try #require(controller.window?.frame)
        controller.window?.setFrame(NSRect(x: frame.minX, y: frame.minY, width: 700, height: 500), display: false)
        try scratch.move("t/X", to: "t/Y")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Y"))
        controller.close()
        #expect(try own(store, "t/Y").windowWidth != nil)
        try scratch.makeFolder("t/X")
        #expect(try own(store, "t/X").isEmpty)
        #expect(store.storedFolderCount == 1)
    }

    /// As on FAT: a window on P/a (P sorted by size, P/a text 13); then, before the window
    /// looks, P/a moved out, P deleted, a new folder N made with P's whole stamp (FAT gives it
    /// P's inode, and P's birth time when it is made in P's 2 s step, or when its creation date is
    /// set to P's), and P/a moved into it. N is a new folder: it gets nothing, and P's choice stays
    /// where it was. Before the fix N got P's sort: P made just before [fatfix round 2,
    /// `falsematch.sh fat`, with the app held still], or P older, N's creation date set [round 3,
    /// `setbirth.sh fat`].
    @Test(arguments: [false, true])
    func folderMadeWithADeletedAncestorsStampGetsNothing(older: Bool) async throws {
        try scratch.makeFolder("t")
        try scratch.backdateFolders()
        try scratch.makeFolder("t/P/a")
        if older { try scratch.backdateFolders() }
        let store = try FolderSettingsStore(databaseURL: nil)
        store.update(try keyed("t/P")) { $0.sortKey = .size }
        store.update(try keyed("t/P/a")) { $0.textSize = 13 }
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        let p = try #require(FolderAncestry.stamp(at: try path("t/P")))

        try scratch.move("t/P/a", to: "t/x")
        try FileManager.default.removeItem(at: scratch.url("t/P"))
        try scratch.makeFolder("t/N")
        let n = try #require(FolderAncestry.stamp(at: try path("t/N")))
        controller.heldForTesting.stampsForTesting = { $0 == n ? p : $0 }
        try scratch.move("t/x", to: "t/N/a")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/N/a"), "\(controller.folder?.path ?? "-")")
        #expect(try own(store, "t/N/a").textSize == 13)
        #expect(try own(store, "t/N").isEmpty)
        #expect(try own(store, "t/P").sortKey == .size)
        #expect(store.storedFolderCount == 2)
        #expect(controller.fileArea.settings.textSize == 13)
    }

    /// P made just before the window shows P/a, and renamed Q at once (a script that makes a
    /// tree and renames in it, or P made and renamed within FAT's 2 s birth-time step): the
    /// descriptor the window holds on P follows it, so Q takes all it holds at once. Proven by
    /// stamps alone, P's choices stayed at P, for a folder made there later [fatfix round 2,
    /// first version: `parentmove.sh` and `parentundo.sh` on FAT and exFAT]. The window holds
    /// every folder above its own up to the volume's root, and none once closed.
    @Test func folderAboveMadeJustBeforeIsFollowedAtOnce() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        try FileManager.default.setAttributes([.creationDate: Date()], ofItemAtPath: try path("t/P"))
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        let keys = [try keyed("t/P").key.path, try keyed("t").key.path, try scratch.identity("").key.path]
        #expect(Array(controller.heldForTesting.above.map(\.key).prefix(3)) == keys)
        #expect(controller.heldForTesting.above.last?.key.split(separator: "/").count == 1)
        try scratch.move("t/P", to: "t/Q")
        try scratch.makeFolder("t/P/b")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Q/a"), "\(controller.folder?.path ?? "-")")
        try treeFollowed(store, to: "t/Q")
        controller.close()
        #expect(controller.heldForTesting.above.isEmpty)
        #expect(controller.heldForTesting.shown == nil)
    }

    /// A folder renamed to another spelling of its own name, where the volume ignores the
    /// difference: composed "Pé" to decomposed "Pé" (Unicode normalisation), or "Pc" to "PC"
    /// (case); then renamed Qé, and a new folder made at the first spelling (with a b in it). Qé
    /// and what it holds keep their choices, the new folder gets none. Whether the folder renamed
    /// is above the shown one or the shown one itself. The window compared the descriptor's path
    /// with its folder's decomposed path: the change of normalisation looked like none, the
    /// folder was shown as another one at a new key, its rows left at the composed paths for the
    /// new folder [fatfix round 2, `unicode.sh fat`]. The shown folder's own respelling is told
    /// to its kqueue as a deletion (NOTE_DELETE, with NOTE_RENAME): it must not be taken for one.
    @Test(arguments: [true, false], ["normalization", "case"])
    func nameRespelledIsFollowed(folderAbove: Bool, respelled: String) async throws {
        let first = respelled == "case" ? "Pc" : "P\u{E9}"
        let second = respelled == "case" ? "PC" : "Pe\u{301}"
        let renamed = "Q\u{E9}"
        #expect(Array(first.utf8) != Array(second.utf8))
        for folder in ["t", "t/" + first, "t/" + first + "/a", "t/" + first + "/b"] { try makeFolderSpelled(folder) }
        try scratch.backdateFolders()
        do {
            let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
            defer { store.close() }
            store.update(try keyed("t/" + first)) { $0.sortKey = .size }
            store.update(try keyed("t/" + first + "/a")) { $0.textSize = 11 }
            store.update(try keyed("t/" + first + "/b")) { $0.textSize = 13 }
            let shown = folderAbove ? "t/" + first + "/a" : "t/" + first
            let controller = try await window(store, at: shown)
            defer { controller.close() }
            let up = folderAbove ? 1 : 0
            #expect(lastComponentBytes(controller, up: up) == Array(first.utf8))

            try renameSpelled("t/" + first, "t/" + second)
            controller.folderMayHaveChangedForTesting()
            #expect(await eventually { lastComponentBytes(controller, up: up) == Array(second.utf8) && !controller.isBusy })
            try renameSpelled("t/" + second, "t/" + renamed)
            controller.folderMayHaveChangedForTesting()
            #expect(await eventually { lastComponentBytes(controller, up: up) == Array(renamed.utf8) && !controller.isBusy })
            #expect(controller.isWatchingFolder)
            try makeFolderSpelled("t/" + first)
            try makeFolderSpelled("t/" + first + "/b")
            if folderAbove {
                #expect(controller.fileArea.settings.textSize == 11)
            } else {
                #expect(controller.fileArea.settings.sortKey == .size)
            }
        }
        // What the settings file holds, byte for byte.
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        #expect(try own(store, "t/" + renamed).sortKey == .size)
        #expect(try own(store, "t/" + renamed + "/a").textSize == 11)
        #expect(try own(store, "t/" + renamed + "/b").textSize == 13)
        #expect(try own(store, "t/" + first).isEmpty)
        #expect(try own(store, "t/" + first + "/b").isEmpty)
        #expect(store.storedFolderCount == 3)
    }

    /// The same, the shown folder respelled where its descriptor cannot tell its path: its own
    /// path, which still names it, is believed then, its descriptor's folder being there.
    @Test func nameRespelledIsFollowedWhenTheDescriptorCannotTellItsPath() async throws {
        let first = "P\u{E9}"
        let second = "Pe\u{301}"
        try makeFolderSpelled("t")
        try makeFolderSpelled("t/" + first)
        try scratch.backdateFolders()
        let store = try FolderSettingsStore(databaseURL: nil)
        store.update(try keyed("t/" + first)) { $0.sortKey = .size }
        let controller = try await window(store, at: "t/" + first)
        defer { controller.close() }
        controller.heldForTesting.descriptorPathForTesting = { _ in nil }
        try renameSpelled("t/" + first, "t/" + second)
        controller.folderMayHaveChangedForTesting()
        #expect(await eventually { lastComponentBytes(controller) == Array(second.utf8) && !controller.isBusy })
        #expect(controller.fileArea.settings.sortKey == .size)
        try renameSpelled("t/" + second, "t/R")
        controller.heldForTesting.descriptorPathForTesting = nil
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/R"), "\(controller.folder?.path ?? "-")")
        #expect(try own(store, "t/R").sortKey == .size)
        #expect(store.storedFolderCount == 1)
    }

    /// Apply to Subfolders from a folder named with a composed "é" ("Pé", as Windows, Linux or
    /// Python write it): its subfolders (a, and a composed "Été" with c) get its sort at their
    /// keys and show it; P renamed Q takes them along; a new "Pé/a" made decomposed (as macOS
    /// writes names) gets nothing. Before the fix Apply wrote them under the decomposed "Pé", so
    /// they showed nothing, did not follow Q, and the new Pé/a took them [fatfix round 3,
    /// `applynfc.sh`, `applynfc2.sh` on FAT and exFAT].
    @Test func applyFromAComposedNameKeysSubfoldersAsOnDisk() async throws {
        let p = "t/P\u{E9}"
        let ete = "\u{C9}t\u{E9}"
        for folder in ["t", p, p + "/a", p + "/" + ete, p + "/" + ete + "/c"] { try makeFolderSpelled(folder) }
        try scratch.backdateFolders()
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = try await window(store, at: p)
        defer { controller.close() }
        controller.userChanged {
            $0.sortKey = .size
            $0.sortAscending = false
        }
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply did not run")
            return
        }
        await waitUntilIdle(controller)
        for folder in [p + "/a", p + "/" + ete, p + "/" + ete + "/c"] {
            #expect(try own(store, folder).sortKey == .size, "\(folder)")
        }
        #expect(controller.navigate(to: try scratch.identity(p + "/a").url))
        #expect(await shows(controller, p + "/a"))
        #expect(controller.fileArea.settings.sortKey == .size)

        try scratch.move(p, to: "t/Q")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Q/a"))
        try makeFolderSpelled("t/Pe\u{301}")
        try makeFolderSpelled("t/Pe\u{301}/a")
        for folder in ["t/Q", "t/Q/a", "t/Q/" + ete, "t/Q/" + ete + "/c"] {
            #expect(try own(store, folder).sortKey == .size, "\(folder)")
        }
        #expect(try own(store, "t/Pe\u{301}/a").isEmpty)
        #expect(try own(store, p + "/a").isEmpty)
        #expect(store.storedFolderCount == 4)
    }

    // MARK: Respellings, races, and folders replaced around the shown one (fatfix round 3)

    /// A respelling (case, or Unicode normalisation) told with a subfolder made in the folder:
    /// the shown folder respelled as a subfolder is made in it, or a folder above in which a
    /// subfolder was made respelled half a second later. Its kqueue then tells NOTE_DELETE with
    /// NOTE_RENAME and NOTE_LINK. The folder and what it holds are followed, as for a respelling
    /// alone, and renamed R later still. Before the fix that was taken for a deletion: the shown
    /// folder's rows were left at the old spelling, and a folder above made just before (held by
    /// its descriptor then) left its own [fatfix round 3, `caselink.sh fat|exfat`].
    @Test(arguments: [false, true], ["case", "normalization"])
    func nameRespelledWithASubfolderMadeIsFollowed(folderAbove: Bool, respelled: String) async throws {
        let first = respelled == "case" ? "Pc" : "P\u{E9}"
        let second = respelled == "case" ? "PC" : "Pe\u{301}"
        for folder in ["t", "t/" + first, "t/" + first + "/a"] { try makeFolderSpelled(folder) }
        try scratch.backdateFolders()
        try FileManager.default.setAttributes([.creationDate: Date()], ofItemAtPath: try path("t/" + first))
        let store = try FolderSettingsStore(databaseURL: nil)
        store.update(try keyed("t/" + first)) { $0.sortKey = .size }
        store.update(try keyed("t/" + first + "/a")) { $0.textSize = 11 }
        let controller = try await window(store, at: "t/" + first + (folderAbove ? "/a" : ""))
        defer { controller.close() }
        let up = folderAbove ? 1 : 0
        if folderAbove {
            // Not seen at a look: the window watches P/a.
            try makeFolderSpelled("t/" + first + "/new")
            try await Task.sleep(for: .milliseconds(500))
            try renameSpelled("t/" + first, "t/" + second)
        } else {
            try renameSpelled("t/" + first, "t/" + second)
            try makeFolderSpelled("t/" + second + "/new")
        }
        controller.folderMayHaveChangedForTesting()
        #expect(await eventually { lastComponentBytes(controller, up: up) == Array(second.utf8) && !controller.isBusy })
        #expect(try own(store, "t/" + second).sortKey == .size)
        try renameSpelled("t/" + second, "t/R")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, folderAbove ? "t/R/a" : "t/R"), "\(controller.folder?.path ?? "-")")
        try makeFolderSpelled("t/" + first)
        #expect(try own(store, "t/R").sortKey == .size)
        #expect(try own(store, "t/R/a").textSize == 11)
        #expect(try own(store, "t/" + first).isEmpty)
        #expect(store.storedFolderCount == 2)
    }

    /// The shown folder's volume about to be unmounted, and the unmount refused: the window lets
    /// go of its folder and of the folders above, watches its folder again a while later, and
    /// holds the folders above again too. P renamed Q then takes all it holds. Before the fix
    /// only the shown folder was held again: P (made just before) was followed by nothing, and
    /// its rows stayed at P [fatfix round 3].
    @Test func unmountRefusedHoldsTheFoldersAboveAgain() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        try FileManager.default.setAttributes([.creationDate: Date()], ofItemAtPath: try path("t/P"))
        let controller = try await window(store, at: "t/P/a")
        defer { controller.close() }
        controller.volumeWillUnmountForTesting(refusedFor: .milliseconds(50))
        #expect(!controller.isWatchingFolder)
        #expect(await eventually { controller.isWatchingFolder })
        try scratch.move("t/P", to: "t/Q")
        try scratch.makeFolder("t/P/b")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/Q/a"), "\(controller.folder?.path ?? "-")")
        try treeFollowed(store, to: "t/Q")
    }

    /// The shown folder respelled (case only) just as the window starts watching it where it
    /// followed it: p renamed P, a look, and P/a renamed P/A as the window starts watching P/a.
    /// `lstat` ignores case, so P/a looks in place; the kqueue of the descriptor the window keeps
    /// tells the rename and asks for another look: the window shows P/A, its rows there. Before
    /// the fix the rename was missed, the window left on P/a and its rows there [fatfix round 3,
    /// `parentcase.sh fat`, P/a renamed 0-5 ms after p].
    @Test func shownFolderRespelledAsItIsWatchedIsFollowed() async throws {
        try scratch.makeFolder("t/p/a")
        try scratch.backdateFolders()
        let store = try FolderSettingsStore(databaseURL: nil)
        store.update(try keyed("t/p")) { $0.sortKey = .size }
        store.update(try keyed("t/p/a")) { $0.textSize = 11 }
        let controller = try await window(store, at: "t/p/a")
        defer { controller.close() }
        try renameSpelled("t/p", "t/P")
        var renamed = false
        controller.onWatchForTesting = { _ in
            guard !renamed else { return }
            renamed = true
            try? renameSpelled("t/P/a", "t/P/A")
        }
        controller.folderMayHaveChangedForTesting()
        #expect(renamed)
        #expect(
            await eventually { lastComponentBytes(controller) == Array("A".utf8) && !controller.isBusy },
            "\(controller.folder?.key.path ?? "-")")
        #expect(lastComponentBytes(controller, up: 1) == Array("P".utf8))
        #expect(controller.isWatchingFolder)
        controller.onWatchForTesting = nil
        #expect(try own(store, "t/P").sortKey == .size)
        #expect(try own(store, "t/P/A").textSize == 11)
        #expect(try own(store, "t/P/a").isEmpty)
        #expect(try own(store, "t/p").isEmpty)
        #expect(store.storedFolderCount == 2)
    }

    /// A folder above replaced at its path: P renamed Q, a new P made, and Q/b moved back into it
    /// (`mv P Q; mkdir P; mv Q/b P/b`), before the windows look: windows on P/b and P/a ("two",
    /// the one on P/a looking first), or one on P/b alone ("shown"). P's rows and those of all it
    /// held go to Q, but b, back at its path, keeps its own; the new P gets nothing, nor a Q/b
    /// made later. Before the fix the window on P/a took b's rows to Q/b, and a window on P/b
    /// alone moved nothing: the new P kept the old P's choices [fatfix round 3, `hbackin.sh`].
    @Test(arguments: ["two", "shown"])
    func folderAboveReplacedAtItsPathKeepsWhatCameBack(windows: String) async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        store.update(try keyed("t/P/c")) { $0.textSize = 13 }
        var controllers = [try await window(store, at: "t/P/b")]
        if windows == "two" { controllers.append(try await window(store, at: "t/P/a")) }
        defer { for controller in controllers { controller.close() } }
        try scratch.move("t/P", to: "t/Q")
        try scratch.makeFolder("t/P")
        try scratch.move("t/Q/b", to: "t/P/b")
        for controller in controllers.reversed() { controller.folderMayHaveChangedForTesting() }
        #expect(await shows(controllers[0], "t/P/b"))
        if windows == "two" { #expect(await shows(controllers[1], "t/Q/a"), "\(controllers[1].folder?.path ?? "-")") }
        #expect(try own(store, "t/Q").sortKey == .size)
        #expect(try own(store, "t/Q/a").textSize == 11)
        #expect(try own(store, "t/Q/a/deep").iconSize == 32)
        #expect(try own(store, "t/Q/c").textSize == 13)
        #expect(try own(store, "t/P/b").textSize == 15)
        #expect(try own(store, "t/P").isEmpty)
        try scratch.makeFolder("t/Q/b")
        #expect(try own(store, "t/Q/b").isEmpty)
        #expect(store.storedFolderCount == 6)
        #expect(controllers[0].fileArea.settings.textSize == 15)
    }

    /// A folder above moved to a Trash, then put back where no window sees it (the window has left
    /// it): as for the shown folder moved to a Trash, nothing moves, so Put Back finds every
    /// choice at its path. A window on P/a with P trashed ("above"), on P/a/deep with P/a trashed
    /// ("deep"), or on P with P trashed ("shown", the rule the others follow). Told the move of
    /// the folder above, the store sent its rows and those of all it held into the Trash, where
    /// Put Back left them [fatfix round 3 check, `trash.sh`].
    @Test(arguments: ["above", "deep", "shown"])
    func folderMovedToATrashLeavesItsChoicesForPutBack(variant: String) async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        try makeTree(store)
        try scratch.makeFolder("t/.Trash")
        let (shown, trashed, left) =
            switch variant {
            case "above": ("t/P/a", "t/P", "t")
            case "deep": ("t/P/a/deep", "t/P/a", "t/P")
            default: ("t/P", "t/P", "t")
            }
        let controller = try await window(store, at: shown)
        defer { controller.close() }
        let inTrash = "t/.Trash/" + (trashed as NSString).lastPathComponent
        try scratch.move(trashed, to: inTrash)
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, left), "\(controller.folder?.path ?? "-")")
        try scratch.move(inTrash, to: trashed)
        try treeFollowed(store, to: "t/P")
    }

    // MARK: FAT and exFAT, for real

    /// A `-nobrowse` copy of the image `variable` names, attached under `MX_VOLUME_DIR`, its root
    /// passed to `body`, detached and removed after it (`withRealVolumes`, which also forgets
    /// the names remembered for keys at each attach). Opt-in: `MX_VOLUME_TESTS=1`.
    private func onRealVolume(_ variable: String, _ body: (String) async throws -> Void) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            try await body(volume.path)
        }
    }

    /// Opt-in (`MX_VOLUME_TESTS=1`, `MX_VOLUME_DIR`, `MX_FAT_IMAGE`, and `MX_EXFAT_IMAGE` for
    /// exFAT): on a `-nobrowse` copy of the image, whose folders are keyed by path for real, a
    /// window on P/a, P renamed Q and a new P/b made before the window looks. P was just made:
    /// renamed once it is a whole birth-time step old, or at once; the descriptor the window
    /// holds on it follows it either way.
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"),
        arguments: ["MX_FAT_IMAGE", "MX_EXFAT_IMAGE"], [true, false])
    func ancestorRenamedOnARealVolume(image variable: String, oldEnough: Bool) async throws {
        try await onRealVolume(variable) { volume in
            func url(_ relative: String) -> URL { URL(fileURLWithPath: volume + "/" + relative, isDirectory: true) }
            func identity(_ relative: String) throws -> FolderIdentity { try #require(FolderIdentity.resolve(url(relative))) }
            for folder in ["t/P/a", "t/P/b"] {
                try FileManager.default.createDirectory(at: url(folder), withIntermediateDirectories: true)
            }
            #expect(try !identity("t/P").supportsPersistentIDs)
            let store = try FolderSettingsStore(databaseURL: nil)
            store.update(try identity("t/P")) { $0.sortKey = .size }
            store.update(try identity("t/P/a")) { $0.textSize = 11 }
            store.update(try identity("t/P/b")) { $0.textSize = 15 }
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            defer { controller.close() }
            #expect(controller.navigate(to: url("t/P/a")))
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            #expect(controller.heldForTesting.above.map(\.key) == ["t/P", "t"])
            if oldEnough { try await Task.sleep(for: .seconds(2.2)) }

            try FileManager.default.moveItem(at: url("t/P"), to: url("t/Q"))
            try FileManager.default.createDirectory(at: url("t/P/b"), withIntermediateDirectories: true)
            controller.folderMayHaveChangedForTesting()
            #expect(await eventually { controller.folder?.key.path == "t/Q/a" }, "\(controller.folder?.key.path ?? "-")")
            #expect(store.overrides(for: try identity("t/Q")).sortKey == .size)
            #expect(store.overrides(for: try identity("t/Q/a")).textSize == 11)
            #expect(store.overrides(for: try identity("t/Q/b")).textSize == 15)
            #expect(store.overrides(for: try identity("t/P")).isEmpty)
            #expect(store.overrides(for: try identity("t/P/b")).isEmpty)
            #expect(store.storedFolderCount == 3)
        }
    }

    /// Opt-in, as above: FAT gives a folder made after one deleted that one's inode (its first
    /// cluster), and the descriptor of the deleted folder still answers with it. "again": the
    /// window on X, X deleted and made again, text size 15 chosen in the new X, X renamed W: W
    /// keeps 15. "moved": X (text 15) renamed Y, Y deleted, a new Y made, before the window
    /// looks: the new Y gets nothing, and X's choice stays at X, where a new X is not given it.
    /// The row was made for the folder renamed Y and deleted there: its kqueue told NOTE_DELETE
    /// with NOTE_RENAME, which proves no deletion at X, and the new X is another folder (another
    /// inode). Given by path alone, the row went to that new X. "above": P made just before the
    /// window shows P/a; P/a moved out, P deleted, N made (P's inode, and in P's 2 s birth-time
    /// step), P/a moved into N, before the window looks: N gets none of P's choice, and a new P
    /// takes it (P was held above the shown folder and told deleted alone: its row is given by
    /// path again). Before the fix all three failed on FAT [fatfix round 2: `reuse.sh`,
    /// `held-u09`, `falsematch.sh`].
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"),
        arguments: ["MX_FAT_IMAGE", "MX_EXFAT_IMAGE"], ["again", "moved", "above"])
    func folderMadeAfterOneDeletedOnARealVolume(image variable: String, case kind: String) async throws {
        try await onRealVolume(variable) { volume in
            func url(_ relative: String) -> URL { URL(fileURLWithPath: volume + "/" + relative, isDirectory: true) }
            func identity(_ relative: String) throws -> FolderIdentity { try #require(FolderIdentity.resolve(url(relative))) }
            func make(_ relative: String) throws {
                try FileManager.default.createDirectory(at: url(relative), withIntermediateDirectories: true)
            }
            func remove(_ relative: String) throws { try FileManager.default.removeItem(at: url(relative)) }
            func move(_ from: String, _ to: String) throws { try FileManager.default.moveItem(at: url(from), to: url(to)) }
            func inode(_ relative: String) -> UInt64? { FolderAncestry.stamp(at: volume + "/" + relative)?.inode }
            let store = try FolderSettingsStore(databaseURL: nil)
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            defer { controller.close() }
            switch kind {
            case "again":
                try make("t/X/sub")
                #expect(controller.navigate(to: url("t/X")))
                #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
                let before = inode("t/X")
                try remove("t/X")
                try make("t/X")
                print("informational: inode \(before ?? 0) -> \(inode("t/X") ?? 0)")
                controller.folderMayHaveChangedForTesting()
                #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
                controller.userChanged { $0.textSize = 15 }
                try move("t/X", "t/W")
                controller.folderMayHaveChangedForTesting()
                #expect(await eventually { controller.folder?.key.path == "t/W" }, "\(controller.folder?.key.path ?? "-")")
                #expect(store.overrides(for: try identity("t/W")).textSize == 15)
                try make("t/X")
                #expect(store.overrides(for: try identity("t/X")).isEmpty)
                #expect(store.storedFolderCount == 1)
            case "moved":
                try make("t/X/sub")
                #expect(controller.navigate(to: url("t/X")))
                #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
                controller.userChanged { $0.textSize = 15 }
                let before = inode("t/X")
                try move("t/X", "t/Y")
                try remove("t/Y")
                try make("t/Y")
                print("informational: inode \(before ?? 0) -> \(inode("t/Y") ?? 0)")
                controller.folderMayHaveChangedForTesting()
                try await Task.sleep(for: .milliseconds(600))
                #expect(store.overrides(for: try identity("t/Y")).isEmpty)
                try make("t/X")
                #expect(store.overrides(for: try identity("t/X")).isEmpty)
                #expect(store.storedFolderCount == 1)
            default:
                try make("t/W")
                // P made just after an even second, so that N (made within milliseconds) falls in
                // its 2 s birth-time step.
                let now = Date().timeIntervalSince1970
                try await Task.sleep(for: .seconds(2 - now.truncatingRemainder(dividingBy: 2) + 0.05))
                try make("t/P/a")
                store.update(try identity("t/P")) { $0.sortKey = .size }
                #expect(controller.navigate(to: url("t/P/a")))
                let p = FolderAncestry.stamp(at: volume + "/t/P")
                try move("t/P/a", "t/x")
                try remove("t/P")
                try make("t/N")
                try move("t/x", "t/N/a")
                let n = FolderAncestry.stamp(at: volume + "/t/N")
                print("informational: P \(String(describing: p)), N \(String(describing: n))")
                controller.folderMayHaveChangedForTesting()
                #expect(await eventually { controller.folder?.key.path == "t/N/a" }, "\(controller.folder?.key.path ?? "-")")
                #expect(store.overrides(for: try identity("t/N")).isEmpty)
                try make("t/P")
                #expect(store.overrides(for: try identity("t/P")).sortKey == .size)
            }
        }
    }

    /// Opt-in, as above: `applyFromAComposedNameKeysSubfoldersAsOnDisk` on FAT and exFAT, where
    /// a listing spells the composed names decomposed while `realpath` keeps them composed
    /// [measured, fatfix round 3, `spike/nfc`]. The window's key and the paths of the scan's
    /// targets are the listed bytes, whatever `realpath` says, and each subfolder reads its row
    /// after another process looked it up composed (a session in which another process is the
    /// first to look: `RealVolumeTests.applyRecordsTheListedInodesOnARealVolume`).
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"),
        arguments: ["MX_FAT_IMAGE", "MX_EXFAT_IMAGE"])
    func applyFromAComposedNameOnARealVolume(image variable: String) async throws {
        try await onRealVolume(variable) { volume in
            func identity(_ relative: String) throws -> FolderIdentity {
                try #require(FolderIdentity.resolve(URL(fileURLWithPath: volume + "/" + relative, isDirectory: true)))
            }
            let p = "t/P\u{E9}"
            let ete = "\u{C9}t\u{E9}"
            for folder in ["t", p, p + "/a", p + "/" + ete, p + "/" + ete + "/c"] {
                #expect(Darwin.mkdir(volume + "/" + folder, 0o755) == 0, "\(folder)")
            }
            #expect(try !identity(p).supportsPersistentIDs)
            let store = try FolderSettingsStore(databaseURL: nil)
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            defer { controller.close() }
            #expect(controller.navigate(to: try identity(p).url))
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            let listedP = "t/Pe\u{301}"
            let listedEte = "E\u{301}te\u{301}"
            #expect(controller.folder?.key.path.utf8.elementsEqual(listedP.utf8) == true, "\(controller.folder?.key.path ?? "-")")
            controller.userChanged { $0.sortKey = .size }
            guard case .applied(let record) = await controller.applyViewOptionsToSubfolders(answer: true) else {
                Issue.record("Apply did not run")
                return
            }
            await waitUntilIdle(controller)
            // By bytes: Strings call a composed and a decomposed name equal.
            #expect(
                Set(record.targets.map { Array($0.path.utf8) })
                    == Set([listedP + "/a", listedP + "/" + listedEte, listedP + "/" + listedEte + "/c"].map { Array($0.utf8) }))
            for folder in [p + "/a", p + "/" + ete, p + "/" + ete + "/c"] {
                #expect(lookedUpByAnotherProcess(volume + "/" + folder), "\(folder)")
                #expect(store.overrides(for: try identity(folder)).sortKey == .size, "\(folder)")
            }
            #expect(Darwin.rename(volume + "/" + p, volume + "/t/Q") == 0)
            controller.folderMayHaveChangedForTesting()
            #expect(await eventually { controller.folder?.key.path == "t/Q" }, "\(controller.folder?.key.path ?? "-")")
            #expect(Darwin.mkdir(volume + "/t/Pe\u{301}", 0o755) == 0)
            #expect(Darwin.mkdir(volume + "/t/Pe\u{301}/a", 0o755) == 0)
            for folder in ["t/Q", "t/Q/a", "t/Q/" + ete, "t/Q/" + ete + "/c"] {
                #expect(store.overrides(for: try identity(folder)).sortKey == .size, "\(folder)")
            }
            #expect(store.overrides(for: try identity("t/Pe\u{301}/a")).isEmpty)
            #expect(store.storedFolderCount == 4)
        }
    }
}
