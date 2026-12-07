import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// The View Options panel shows the main window's folder and records only what the user
/// changes in it; Use as Defaults and Restore to Defaults are undoable; the confirmation's
/// wording in English and French.
@Suite("View Options panel")
@MainActor
struct ViewOptionsPanelTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func window(_ store: FolderSettingsStore, at relative: String) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: try scratch.identity(relative).url))
        try await waitUntilIdle(controller)
        return controller
    }

    private func waitUntilIdle(_ controller: BrowserWindowController) async throws {
        let deadline = Date().addingTimeInterval(10)
        try await Task.sleep(for: .milliseconds(20))
        while controller.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// One user action, as one event makes it: the undo actions it registers form one group.
    /// (Without an event AppKit leaves its automatic group open, and the next action would
    /// join it.)
    private func userAction(_ undoManager: UndoManager, _ body: () -> Void) {
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = true
    }

    @Test func panelRefreshRecordsNothing() async throws {
        for name in ["A/sub", "B", "C"] { try scratch.makeFolder(name) }
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        var windows: [BrowserWindowController] = []
        for name in ["A", "B", "C"] { windows.append(try await window(store, at: name)) }
        defer { for window in windows { window.close() } }
        store.update(try scratch.identity("B")) { $0.textSize = 15 }
        #expect(store.storedFolderCount == 1)

        let panel = ViewOptionsPanelController()
        for window in windows + windows.reversed() + windows {
            panel.target = window
            panel.toggle()  // tests and scripted runs never put it on screen
            panel.refresh()
            #expect(!panel.isShown)
            #expect(panel.scriptState().contains("title=\(window.folder?.url.lastPathComponent ?? "-")"))
        }
        panel.target = windows[1]
        #expect(panel.scriptState().contains("textsize=15"))
        // Everything that makes it refresh, then no target at all.
        NotificationCenter.default.post(name: FolderSettingsStore.defaultsDidChangeNotification, object: store)
        NotificationCenter.default.post(name: FolderSettingsStore.didChangeNotification, object: store)
        NotificationCenter.default.post(name: AppPreferences.showHiddenFilesDidChange, object: nil)
        panel.target = nil
        #expect(panel.scriptState().contains("disabled"))
        #expect(store.storedFolderCount == 1)
        #expect(store.overrides(for: try scratch.identity("A")).isEmpty)
        #expect(store.overrides(for: try scratch.identity("C")).isEmpty)
        #expect(store.appDefaults[.list].isEmpty && store.appDefaults[.thumbnails].isEmpty)
    }

    /// A control records the user's choice for the panel's folder, and for no other.
    @Test func panelControlsRecordForTheirFolderOnly() async throws {
        for name in ["A/sub", "B"] { try scratch.makeFolder(name) }
        let store = try FolderSettingsStore(databaseURL: nil)
        let a = try await window(store, at: "A")
        let b = try await window(store, at: "B")
        defer {
            a.close()
            b.close()
        }
        let panel = ViewOptionsPanelController()
        panel.target = a
        #expect(panel.simulate("textsize", "11"))
        #expect(panel.simulate("column", "dateCreated on"))
        #expect(panel.simulate("sortby", "kind"))
        #expect(!panel.simulate("sortby", "version"))  // offered only while it is the sort
        #expect(!panel.simulate("thumbsize", "300"))  // not a list option
        var expected = FolderViewOverrides()
        expected.textSize = 11
        expected.setColumn(.dateCreated, visible: true)
        expected.sortKey = .kind
        expected.sortAscending = true
        #expect(store.overrides(for: try scratch.identity("A")) == expected)
        #expect(a.fileArea.settings.textSize == 11)
        #expect(store.overrides(for: try scratch.identity("B")).isEmpty)
        #expect(store.overrides(for: try scratch.identity("A/sub")).isEmpty)

        // Retargeted, it shows the other folder's options (the defaults) without recording.
        panel.target = b
        #expect(panel.scriptState().contains("textsize=13"))
        #expect(store.storedFolderCount == 1)
        #expect(panel.simulate("iconsize", "32"))
        #expect(store.overrides(for: try scratch.identity("B")).iconSize == 32)
        #expect(store.overrides(for: try scratch.identity("A")) == expected)
    }

    @Test(arguments: ViewOptionsScope.allCases)
    func useAsDefaultsAndRestoreAreUndoable(scope: ViewOptionsScope) async throws {
        try scratch.makeFolder("A")
        try scratch.makeFolder("B")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        let folder = try scratch.identity("A")
        let undo = try #require(controller.window?.undoManager)
        switch scope {
        case .list:
            controller.userChanged { $0.textSize = 15 }
        case .thumbnails:
            controller.userChoseLayout(.thumbnails)
            controller.fileArea.userSetThumbnailSize(300, final: true)
        }
        let own = store.overrides(for: folder)
        let other: ViewOptionsScope = scope == .list ? .thumbnails : .list

        userAction(undo) { controller.userUsedAsDefaults() }
        let defaults = store.appDefaults[scope]
        #expect(scope == .list ? defaults.textSize == 15 : defaults.thumbnailSize == 300)
        #expect(defaults.layout == nil && defaults.windowWidth == nil)
        #expect(store.appDefaults[other].isEmpty)
        #expect(store.overrides(for: folder) == own)  // nothing copied into the folder
        #expect(store.storedFolderCount == 1)
        #expect(undo.undoActionName == String(localized: "Use as Defaults"))
        undo.undo()
        #expect(store.appDefaults[scope].isEmpty)
        undo.redo()
        #expect(store.appDefaults[scope] == defaults)

        // A folder without choices follows the defaults; Restore on it has nothing to do.
        try await waitUntilIdle(controller)
        userAction(undo) { controller.userRestoredDefaults() }
        #expect(!store.overrides(for: folder).hasChoices(in: scope))
        #expect(store.overrides(for: folder).layout == (scope == .thumbnails ? .thumbnails : nil))
        #expect(undo.undoActionName == String(localized: "Restore to Defaults"))
        undo.undo()
        #expect(store.overrides(for: folder) == own)
        undo.redo()
        #expect(!store.overrides(for: folder).hasChoices(in: scope))
        undo.undo()
        undo.undo()
        #expect(store.appDefaults[scope].isEmpty)
        #expect(store.overrides(for: folder) == own)
        #expect(!undo.canUndo)
    }

    /// On a volume keyed by path (FAT, exFAT, network shares), a folder renamed between Restore to
    /// Defaults and its undo gets its choices back at its new name; nothing is written at the old
    /// one, where a folder made later would otherwise find them.
    @Test func undoOfRestoreFollowsAPathKeyedFolderRenamedSince() async throws {
        try scratch.makeFolder("Card/F")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        func pathKeyed(_ relative: String) throws -> FolderIdentity {
            let identity = try scratch.identity(relative)
            return FolderIdentity(
                key: identity.key, url: identity.url, inode: identity.inode, volumeRootPath: identity.volumeRootPath,
                supportsPersistentIDs: false)
        }
        let f = try pathKeyed("Card/F")
        controller.show(identityForTesting: f)
        try await waitUntilIdle(controller)
        let undo = try #require(controller.window?.undoManager)
        controller.userChanged { $0.textSize = 15 }
        userAction(undo) { controller.userRestoredDefaults() }
        #expect(store.overrides(for: f).isEmpty)

        try scratch.move("Card/F", to: "Card/G")
        let g = try pathKeyed("Card/G")
        store.foldersMoved([(f, g)])  // as the windows following the rename tell the store
        undo.undo()
        #expect(store.overrides(for: g).textSize == 15)
        #expect(store.overrides(for: f).isEmpty)
        #expect(store.storedFolderCount == 1)
        undo.redo()
        #expect(store.overrides(for: g).isEmpty)
        #expect(store.storedFolderCount == 0)

        // Renamed back between the redo and the next undo: found again.
        try scratch.move("Card/G", to: "Card/F")
        let back = try pathKeyed("Card/F")
        store.foldersMoved([(g, back)])
        undo.undo()
        #expect(store.overrides(for: back).textSize == 15)
        #expect(store.storedFolderCount == 1)
    }

    /// Undo and redo of Apply to Subfolders on a volume keyed by path, from the window: a
    /// subfolder renamed since (the windows following it tell the store) is found at its new
    /// name, and a folder made at its old name keeps its own choice.
    @Test func undoAndRedoOfApplyFollowAPathKeyedSubfolderRenamedSince() async throws {
        try scratch.makeFolder("Card/P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        func pathKeyed(_ relative: String) throws -> FolderIdentity {
            let identity = try scratch.identity(relative)
            return FolderIdentity(
                key: identity.key, url: identity.url, inode: identity.inode, volumeRootPath: identity.volumeRootPath,
                supportsPersistentIDs: false)
        }
        controller.show(identityForTesting: try pathKeyed("Card/P"))
        try await waitUntilIdle(controller)
        let undo = try #require(controller.window?.undoManager)
        userAction(undo) { controller.userChanged { $0.layout = .thumbnails } }
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply did not run")
            return
        }
        let a = try pathKeyed("Card/P/a")
        #expect(store.overrides(for: a).layout == .thumbnails)

        try scratch.move("Card/P/a", to: "Card/P/a2")
        let a2 = try pathKeyed("Card/P/a2")
        store.foldersMoved([(a, a2)])
        try scratch.makeFolder("Card/P/a")
        store.update(a) { $0.layout = .thumbnails }  // a new folder's own choice, the same as Apply's
        undo.undo()
        try await waitUntilIdle(controller)
        #expect(store.overrides(for: a2).isEmpty)
        #expect(store.overrides(for: a).layout == .thumbnails)

        try scratch.move("Card/P/a2", to: "Card/P/a3")
        let a3 = try pathKeyed("Card/P/a3")
        store.foldersMoved([(a2, a3)])
        undo.redo()
        try await waitUntilIdle(controller)
        #expect(store.overrides(for: a3).layout == .thumbnails)
        #expect(store.overrides(for: a2).isEmpty)
        undo.undo()
        try await waitUntilIdle(controller)
        #expect(store.overrides(for: a3).isEmpty)
        #expect(store.overrides(for: a).layout == .thumbnails)
        #expect(store.storedFolderCount == 2)  // P and the new a
    }

    /// Moves told before a folder was captured do not move it: a folder made later where another
    /// was renamed away from is a folder of its own.
    @Test func pathKeyedFolderFollowsOnlyTheMovesSinceItWasCaptured() throws {
        try scratch.makeFolder("Card/F/sub")
        try scratch.makeFolder("Card/G")
        let store = try FolderSettingsStore(databaseURL: nil)
        func pathKeyed(_ relative: String) throws -> FolderIdentity {
            let identity = try scratch.identity(relative)
            return FolderIdentity(
                key: identity.key, url: identity.url, inode: identity.inode, volumeRootPath: identity.volumeRootPath,
                supportsPersistentIDs: false)
        }
        let f = try pathKeyed("Card/F")
        let g = try pathKeyed("Card/G")
        let sub = try pathKeyed("Card/F/sub")
        let before = store.pathKeyedMoveMark
        store.foldersMoved([(f, g), (g, f)])  // swapped names, told together
        let after = store.pathKeyedMoveMark
        #expect(store.folder(f, followedSince: before)?.key == g.key)
        #expect(store.folder(g, followedSince: before)?.key == f.key)
        #expect(store.folder(sub, followedSince: before)?.key.path == g.key.path + "/sub")
        #expect(store.folder(f, followedSince: after) == f)
        let persistent = try scratch.identity("Card/F")
        #expect(store.folder(persistent, followedSince: before) == persistent)
    }

    /// While the confirmation is up the panel floats above the window's sheet: its Apply button is
    /// disabled, and a second Apply is refused, from the click to the end of the write. One Apply
    /// gives one undo step.
    @Test func applyIsRefusedFromItsClickToItsEnd() async throws {
        try scratch.makeFolder("A/x")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let a = try await window(store, at: "A")
        defer { a.close() }
        let panel = ViewOptionsPanelController()
        panel.target = a
        #expect(panel.scriptState().contains("applysubfolders=enabled"))

        final class Probe {
            var confirmations = 0
            var secondRefused = false
            var panelState = ""
            var busy = false
        }
        let probe = Probe()
        a.confirmationStandIn = { [weak a] in
            probe.confirmations += 1
            // A second Apply that is let through would ask again: decline it, do not recurse.
            guard let a, probe.confirmations == 1 else { return false }
            if case .unavailable = await a.applyViewOptionsToSubfolders(answer: true) { probe.secondRefused = true }
            probe.panelState = panel.scriptState()
            probe.busy = a.isBusy
            return true
        }
        let outcome = await a.applyViewOptionsToSubfolders()
        a.confirmationStandIn = nil
        guard case .applied(let record) = outcome else {
            Issue.record("Apply did not run: \(outcome)")
            return
        }
        #expect(record.targets.count == 1)
        #expect(probe.confirmations == 1)
        #expect(probe.secondRefused)
        #expect(probe.panelState.contains("applysubfolders=disabled"))
        #expect(probe.busy)
        try await waitUntilIdle(a)
        #expect(panel.scriptState().contains("applysubfolders=enabled"))

        let undoManager = try #require(a.window?.undoManager)
        #expect(undoManager.canUndo)
        undoManager.undo()
        try await waitUntilIdle(a)
        #expect(!undoManager.canUndo)
    }

    @Test func skippedNamesAreListFormatted() {
        let en = Locale(identifier: "en_US")
        let fr = Locale(identifier: "fr_FR")
        #expect(BrowserWindowController.skippedNames(["Desktop", "Library"], locale: en) == "Desktop and Library")
        #expect(
            BrowserWindowController.skippedNames(["Desktop", "Documents", "Downloads", "Library"], locale: en)
                == "Desktop, Documents, Downloads, and Library")
        #expect(
            BrowserWindowController.skippedNames(
                ["Desktop", "Documents", "Downloads", "Library", "Mail", "Safari"], locale: en)
                == "Desktop, Documents, Downloads, and 3 other folders")
        #expect(BrowserWindowController.skippedNames(["Bureau", "Bibliothèque"], locale: fr) == "Bureau et Bibliothèque")
        #expect(
            BrowserWindowController.skippedNames(
                ["Bureau", "Documents", "Téléchargements", "Bibliothèque", "Mail", "Safari"], locale: fr)
                == "Bureau, Documents, Téléchargements et 3 autres dossiers")
        #expect(
            BrowserWindowController.skippedNames(["A", "B", "C", "D", "E"], locale: fr)
                == "A, B, C et 2 autres dossiers")
    }

    @Test func confirmationWording() {
        func scan(_ count: Int, skipped: [ProtectedLocations.Root] = []) -> SubfolderScan {
            let target = SubfolderTarget(path: "x", inode: 1, parentInode: 2, name: "x")
            return SubfolderScan(targets: Array(repeating: target, count: count), skipped: skipped, unreadable: 0)
        }
        let en = Locale(identifier: "en_US")
        let fr = Locale(identifier: "fr_FR")
        #expect(
            BrowserWindowController.confirmation(for: scan(1), locale: en).message
                == "Apply this folder’s view options to its 1 subfolder?")
        #expect(
            BrowserWindowController.confirmation(for: scan(2), locale: en).message
                == "Apply this folder’s view options to its 2 subfolders?")
        #expect(
            BrowserWindowController.confirmation(for: scan(1), locale: fr).message
                == "Appliquer les options de présentation de ce dossier à son 1 sous-dossier\u{00A0}?")
        #expect(
            BrowserWindowController.confirmation(for: scan(3), locale: fr).message
                == "Appliquer les options de présentation de ce dossier à ses 3 sous-dossiers\u{00A0}?")

        let roots = [
            ProtectedLocations.Root(path: "/h/Desktop", kind: .prompting, displayName: "Desktop"),
            ProtectedLocations.Root(path: "/h/Library", kind: .guarded, displayName: "Library"),
        ]
        let informative = BrowserWindowController.confirmation(for: scan(2, skipped: roots), locale: en).informative
        #expect(
            informative == """
                Subfolders that have their own view options will lose them. Folders created later will use \
                the defaults. Window sizes don’t change.

                These folders and their contents aren’t changed: Desktop and Library.
                """)
        let french = BrowserWindowController.confirmation(for: scan(2, skipped: roots), locale: fr).informative
        #expect(french.hasSuffix("Ces dossiers et leur contenu ne sont pas modifiés\u{00A0}: Desktop et Library."))

        // Only a very large Apply says how much the settings file grows.
        #expect(!BrowserWindowController.confirmation(for: scan(50_000), locale: en).informative.contains("grow"))
        let large = BrowserWindowController.confirmation(for: scan(50_001), locale: en).informative
        #expect(large.hasSuffix("The settings file will grow by about 19.5 MB."))
        let largeFrench = BrowserWindowController.confirmation(for: scan(50_001), locale: fr).informative
        #expect(largeFrench.hasSuffix("Le fichier de réglages augmentera d’environ 19,5\u{202F}Mo."))
    }
}
