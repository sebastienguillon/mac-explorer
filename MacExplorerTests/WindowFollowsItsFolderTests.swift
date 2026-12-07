import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// A window follows its folder when it is renamed or moved, and goes to the nearest enclosing
/// folder when it is deleted or moved to a Trash. A folder renamed away and straight back (or a
/// folder above it), seen in between, stays shown at its path, listed and watched.
@Suite("Window follows its folder", .serialized)
@MainActor
struct WindowFollowsItsFolderTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
        try scratch.makeFolder("t/X/sub")
        for index in 1...5 { try scratch.makeFile("t/X/f\(index).txt", bytes: 1) }
    }

    /// An offscreen window (never ordered in) on `relative`, its items listed.
    private func window(at relative: String) async throws -> BrowserWindowController {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: try scratch.identity(relative).url))
        #expect(await eventually { !controller.isBusy && controller.fileArea.displayedNodes.count == 6 })
        return controller
    }

    private func path(_ relative: String) throws -> String { try scratch.identity(relative).path }

    /// An offscreen window on `relative` in `store`, its folders taken as on a volume keyed by
    /// path (FAT, exFAT, network shares) when `keyedByPath`, listed and watched.
    private func window(
        _ store: FolderSettingsStore, at relative: String, keyedByPath: Bool = true
    ) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.findsFoldersKeyedByPathForTesting = keyedByPath
        #expect(controller.navigate(to: try scratch.identity(relative).url))
        #expect(await shows(controller, relative))
        #expect(controller.folder?.supportsPersistentIDs == !keyedByPath)
        return controller
    }

    /// `relative` on a volume keyed by path, whether or not it exists now.
    private func keyed(_ relative: String) throws -> FolderIdentity {
        let root = try scratch.identity("")
        return FolderIdentity(
            key: FolderKey(volume: root.key.volume, path: root.key.path + "/" + relative),
            url: root.url.appendingPathComponent(relative, isDirectory: true), inode: 0,
            volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false)
    }

    /// Shows `relative`, its items listed (`count`), with a descriptor and a watcher on it.
    private func shows(_ controller: BrowserWindowController, _ relative: String, count: Int = 6) async -> Bool {
        guard let expected = try? path(relative) else { return false }
        return await eventually {
            controller.folder?.path == expected && controller.isWatchingFolder && !controller.isBusy
                && controller.fileArea.displayedNodes.count == count
        }
    }

    /// `mv X X.bak; mv X.bak X` (or the same for the folder above), the watcher reporting while
    /// the folder is away. The move back lands at the worst moments: once the window has read
    /// where the descriptor says the folder is, or once it has decided to follow it there and
    /// starts watching it. Before the fix the window went to the parent, or stayed on the
    /// vanished X.bak with an empty list and no watcher [review round 3, `stuck.sh`,
    /// `wabove-debug.sh`]. It must stay on X, listed, watched, and follow it later.
    @Test(arguments: [false, true], [false, true])
    func folderRenamedAwayAndStraightBackStaysShown(folderAbove: Bool, backAsItIsWatched: Bool) async throws {
        let controller = try await window(at: "t/X")
        defer { controller.close() }
        let renamed = folderAbove ? "t" : "t/X"
        try scratch.move(renamed, to: renamed + ".bak")
        var movedBack = false
        func moveBack() {
            guard !movedBack else { return }
            movedBack = true
            try? scratch.move(renamed + ".bak", to: renamed)
        }
        if backAsItIsWatched {
            controller.onWatchForTesting = { _ in moveBack() }
        } else {
            controller.heldForTesting.onDescriptorPathReadForTesting = { _ in moveBack() }
        }
        controller.folderMayHaveChangedForTesting()
        controller.onWatchForTesting = nil
        controller.heldForTesting.onDescriptorPathReadForTesting = nil
        #expect(movedBack)

        #expect(await shows(controller, "t/X"), "\(controller.folder?.path ?? "-") watching=\(controller.isWatchingFolder)")
        try await Task.sleep(for: .milliseconds(400))
        #expect(controller.folder?.path == (try path("t/X")))
        // Still watched: a new item is listed, and a later rename is followed.
        try scratch.makeFile("t/X/new.txt", bytes: 1)
        #expect(await shows(controller, "t/X", count: 7))
        try scratch.move("t/X", to: "t/Y")
        #expect(await shows(controller, "t/Y", count: 7), "\(controller.folder?.path ?? "-")")
    }

    /// The window follows a folder renamed or moved for good, itself or a folder above it, and
    /// keeps watching it there.
    @Test(arguments: [("t/X", "t/Y"), ("t/X", "elsewhere/X2"), ("t", "u")])
    func folderRenamedOrMovedIsFollowed(moved: String, to: String) async throws {
        try scratch.makeFolder("elsewhere")
        let controller = try await window(at: "t/X")
        defer { controller.close() }
        try scratch.move(moved, to: to)
        controller.folderMayHaveChangedForTesting()
        let now = moved == "t" ? to + "/X" : to
        #expect(await shows(controller, now), "\(controller.folder?.path ?? "-")")
        try scratch.makeFile(now + "/new.txt", bytes: 1)
        #expect(await shows(controller, now, count: 7))
    }

    /// Deleted, or moved to a Trash: the window shows the nearest enclosing folder.
    @Test(arguments: [false, true])
    func folderDeletedOrTrashedShowsItsParent(trashed: Bool) async throws {
        try scratch.makeFolder("t/.Trash")
        let controller = try await window(at: "t/X")
        defer { controller.close() }
        if trashed {
            try scratch.move("t/X", to: "t/.Trash/X")
        } else {
            try FileManager.default.removeItem(at: scratch.url("t/X"))
        }
        controller.folderMayHaveChangedForTesting()
        let parent = try path("t")
        #expect(await eventually { controller.folder?.path == parent && controller.isWatchingFolder })
    }

    /// Two folders that swapped names: the window stays at its path and shows the folder now
    /// there, so choices made there are stored for it.
    @Test func folderSwappedWithAnotherShowsTheOneNowAtItsPath() async throws {
        try scratch.makeFolder("t/W")
        let controller = try await window(at: "t/X")
        defer { controller.close() }
        let other = try scratch.identity("t/W")
        try scratch.move("t/X", to: "t/swap")
        try scratch.move("t/W", to: "t/X")
        try scratch.move("t/swap", to: "t/W")
        controller.folderMayHaveChangedForTesting()
        let x = try path("t/X")
        #expect(await eventually { controller.folder?.path == x && controller.folder?.inode == other.inode })
        #expect(await eventually { controller.isWatchingFolder && controller.fileArea.displayedNodes.isEmpty })
    }

    // MARK: Volumes keyed by path (fatfix round 1)

    /// A place the descriptor names is believed only when the descriptor's folder is there: X
    /// renamed Y, deleted there, and a new Y made before the window looks. The descriptor still
    /// names Y, where another folder stands: it gets none of X's choices, which stay at X.
    @Test func pathKeyedFolderDeletedWhereItWentLeavesItsChoicesBehind() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        try scratch.move("t/X", to: "t/Y")
        try FileManager.default.removeItem(at: scratch.url("t/Y"))
        try scratch.makeFolder("t/Y")
        controller.folderMayHaveChangedForTesting()
        // Looked at again a few times (50 ms apart), then taken as it appears.
        try await Task.sleep(for: .milliseconds(600))
        #expect(store.overrides(for: try keyed("t/X")).textSize == 15)
        #expect(store.overrides(for: try keyed("t/Y")).isEmpty)
        #expect(store.storedFolderCount == 1)
    }

    /// Moves the folder back the first time the store tells of a change of folder settings.
    private final class MoveBackWhenTheStoreChanges: NSObject {
        let from: URL
        let to: URL
        private(set) var moved = false

        init(from: URL, to: URL) {
            self.from = from
            self.to = to
        }

        @objc func storeChanged(_ notification: Notification) {
            guard !moved else { return }
            moved = true
            try? FileManager.default.moveItem(at: from, to: to)
        }
    }

    /// X renamed Y, and back to X just as the store moves its choices to Y (before the windows
    /// show where their folders went). The folder back at X is no other folder: the window
    /// follows it to Y, finds it back at X, and its choices come back with it. Taken for
    /// another folder, it was shown at X without them, and they stayed at Y.
    @Test func pathKeyedFolderBackAtItsPathAsItsChoicesMoveKeepsThem() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        try scratch.move("t/X", to: "t/Y")
        let moveBack = MoveBackWhenTheStoreChanges(from: scratch.url("t/Y"), to: scratch.url("t/X"))
        NotificationCenter.default.addObserver(
            moveBack, selector: #selector(MoveBackWhenTheStoreChanges.storeChanged(_:)),
            name: FolderSettingsStore.didChangeNotification, object: store)
        controller.folderMayHaveChangedForTesting()
        NotificationCenter.default.removeObserver(moveBack)
        #expect(moveBack.moved)
        #expect(await shows(controller, "t/X"), "\(controller.folder?.path ?? "-")")
        let x = try keyed("t/X")
        #expect(await eventually { store.overrides(for: x).textSize == 15 })
        #expect(store.overrides(for: try keyed("t/Y")).isEmpty)
        #expect(await eventually { controller.fileArea.settings.textSize == 15 })
    }

    /// A folder made again at the shown folder's path (`rm -r X; mkdir X`). On a volume keyed by
    /// path nothing tells it from the shown folder: the window's descriptor goes to it, so a
    /// later rename is followed, choices and all. Left on the deleted folder, it followed
    /// nothing: X renamed W took the window to X's parent, the choice made in X left at X. Elsewhere
    /// the folder is told apart by its inode and shown as the folder it is.
    @Test(arguments: [true, false])
    func folderMadeAgainAtItsPathIsFollowedLater(keyedByPath: Bool) async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/X", keyedByPath: keyedByPath)
        defer { controller.close() }
        try FileManager.default.removeItem(at: scratch.url("t/X"))
        try scratch.makeFolder("t/X")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/X", count: 0))
        controller.userChanged { $0.textSize = 15 }
        try scratch.move("t/X", to: "t/W")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/W", count: 0), "\(controller.folder?.path ?? "-")")
        let w = keyedByPath ? try keyed("t/W") : try scratch.identity("t/W")
        #expect(store.overrides(for: w).textSize == 15)
        if keyedByPath { #expect(store.overrides(for: try keyed("t/X")).isEmpty) }
        #expect(store.storedFolderCount == 1)
    }
    // MARK: FAT, where a folder made again gets the deleted one's inode (fatfix round 2)

    /// Makes `controller` see the scratch volume as FAT: the folder now standing where `deleted`
    /// was (`made`, another inode here) has `deleted`'s device and inode, and its birth time
    /// (`sameStep`, both made within FAT's 2 s step) or its own; the descriptor of the deleted
    /// folder answers with its old stamp, as FAT's does; and the kqueue's word that it was deleted
    /// is seen only when `seesDeletions` (a folder deleted from another computer on a network
    /// share is not told of).
    private func modelFAT(
        _ controller: BrowserWindowController, deleted: FolderAncestry.Stamp, made: FolderAncestry.Stamp,
        sameStep: Bool, seesDeletions: Bool
    ) {
        let reused = FolderAncestry.Stamp(
            device: deleted.device, inode: deleted.inode, birthSeconds: sameStep ? deleted.birthSeconds : made.birthSeconds,
            birthNanoseconds: sameStep ? deleted.birthNanoseconds : made.birthNanoseconds)
        controller.heldForTesting.stampsForTesting = { $0 == made ? reused : $0 }
        controller.heldForTesting.deletedFolderStampForTesting = deleted
        controller.heldForTesting.seesDeletionsForTesting = seesDeletions
    }

    private func stamp(_ relative: String) throws -> FolderAncestry.Stamp {
        try #require(FolderAncestry.stamp(at: try path(relative)))
    }

    /// `rm -r X; mkdir X` on FAT: the new X has the deleted one's inode, and the deleted one's
    /// descriptor still answers with it. Told apart by their birth times (the deletion not seen,
    /// as on a network share), or by the kqueue's word of the deletion (both made in one 2 s
    /// step), the window's descriptor goes to the new X, and its later rename is followed,
    /// choices and all. Compared by device and inode alone, the descriptor stayed on the deleted
    /// folder: X renamed W took the window to X's parent, W got nothing, and the choice stayed at
    /// X for a folder made there later [fatfix round 2, `u11.sh fat`, `reuse.sh fat again`].
    @Test(arguments: [(false, false), (true, true)])
    func folderMadeAgainWithTheDeletedOnesInodeIsFollowedLater(sameStep: Bool, seesDeletions: Bool) async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        let deleted = try stamp("t/X")
        try FileManager.default.removeItem(at: scratch.url("t/X"))
        try scratch.makeFolder("t/X")
        modelFAT(controller, deleted: deleted, made: try stamp("t/X"), sameStep: sameStep, seesDeletions: seesDeletions)
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/X", count: 0))
        controller.userChanged { $0.textSize = 15 }
        try scratch.move("t/X", to: "t/W")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/W", count: 0), "\(controller.folder?.path ?? "-")")
        #expect(store.overrides(for: try keyed("t/W")).textSize == 15)
        try scratch.makeFolder("t/X")
        #expect(store.overrides(for: try keyed("t/X")).isEmpty)
        #expect(store.storedFolderCount == 1)
    }

    /// X (its own text size) renamed Y, Y deleted, a new Y made, before the window looks, on
    /// FAT: the new Y has X's inode, and X's descriptor names Y still. Y is another folder: it
    /// gets nothing, and X's choice stays at X. Compared by device and inode alone, the new Y
    /// was taken for X and given its choice [fatfix round 2, `heldcases.sh fat u09`].
    @Test(arguments: [(false, false), (true, true)])
    func folderMadeWhereTheShownOneWentAndWasDeletedGetsNothing(sameStep: Bool, seesDeletions: Bool) async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "t/X")
        defer { controller.close() }
        controller.userChanged { $0.textSize = 15 }
        let deleted = try stamp("t/X")
        try scratch.move("t/X", to: "t/Y")
        try FileManager.default.removeItem(at: scratch.url("t/Y"))
        try scratch.makeFolder("t/Y")
        modelFAT(controller, deleted: deleted, made: try stamp("t/Y"), sameStep: sameStep, seesDeletions: seesDeletions)
        controller.folderMayHaveChangedForTesting()
        // Looked at again a few times (50 ms apart), then taken as it appears.
        try await Task.sleep(for: .milliseconds(600))
        #expect(store.overrides(for: try keyed("t/X")).textSize == 15)
        #expect(store.overrides(for: try keyed("t/Y")).isEmpty)
        #expect(store.storedFolderCount == 1)
    }
}
