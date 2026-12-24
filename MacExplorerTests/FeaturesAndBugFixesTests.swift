import AppKit
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

@Suite("Features.md parity & verified bug-fix regressions")
@MainActor
struct FeaturesAndBugFixesTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    // MARK: Features.md parity

    @Test func sidebarIsResizableWithoutArbitraryUpperCap() throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        #expect(controller.sidebarItem.maximumThickness == NSSplitViewItem.unspecifiedDimension)
        #expect(controller.sidebarItem.minimumThickness == 140)
    }

    @Test func toolbarHoldsOpenInTerminalAndCopyPathSitsLeftOfThePath() throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        let toolbar = try #require(controller.window?.toolbar)
        let ids = Set(toolbar.items.map(\.itemIdentifier))
        #expect(ids.contains(BrowserToolbar.navigation))
        #expect(ids.contains(BrowserToolbar.layout))
        #expect(ids.contains(BrowserToolbar.terminal))
        #expect(ids.contains(BrowserToolbar.preview))
        // Copy Path left the toolbar for the path row. A toolbar layout saved by an earlier
        // build may still name it: the toolbar has nothing to offer for it and skips it.
        let retired = NSToolbarItem.Identifier("mx.copypath")
        #expect(!ids.contains(retired))
        let delegate = try #require(toolbar.delegate)
        #expect(delegate.toolbar?(toolbar, itemForItemIdentifier: retired, willBeInsertedIntoToolbar: true) == nil)

        let row = controller.pathRow
        row.view.layoutSubtreeIfNeeded()
        #expect(row.copyButton.superview === row.field.superview)
        #expect(row.copyButton.frame.width > 0)
        #expect(row.copyButton.frame.maxX <= row.field.frame.minX)
        #expect(!row.copyButton.isEnabled)  // no folder shown yet
    }

    @Test func listAndPreviewBothStartBelowThePathRow() throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        controller.open(folder: scratch.root, selecting: [], cascadingFrom: nil)
        let window = try #require(controller.window)
        #expect(!controller.previewItem.isCollapsed)

        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
        func check() {
            window.layoutIfNeeded()
            let pathRow = frame(controller.pathRow.view)
            let list = frame(controller.fileArea.view)
            let preview = frame(controller.preview.view)
            // Top to bottom: the toolbar, the path row, then the two panes, equally high.
            #expect(pathRow.maxY <= window.contentLayoutRect.maxY)
            #expect(list.maxY <= pathRow.minY)
            #expect(preview.maxY == list.maxY)
            #expect(preview.minY == list.minY)
            #expect(frame(controller.innerSplit.splitView).maxY == list.maxY)
            // What makes macOS back the toolbar and the path row in one piece: a scroll view
            // under them, as wide as both panes together and reaching the top of the window.
            let backdrop = frame(controller.contentArea.backdrop)
            #expect(backdrop.maxY == window.frame.height)
            #expect(backdrop.minX == list.minX)
            #expect(backdrop.maxX == preview.maxX)
        }
        check()

        // Hide Toolbar: the panes grow by its height and still start below the path row.
        let height = frame(controller.preview.view).height
        window.toolbar?.isVisible = false
        check()
        #expect(frame(controller.preview.view).height > height)
    }

    /// A tripwire on macOS itself, not on this app's code. The band behind the toolbar and the
    /// path row is painted by AppKit, by a private view per scroll view (`NSScrollPocket` on
    /// macOS 27.2). The window relies on there being one of them across the list and the preview
    /// pane together. If this fails after a macOS update, look at the top of a real window: a
    /// toolbar in two shades means `ContentAreaViewController` needs another way.
    @Test func macOSBacksTheToolbarAndPathRowInOnePieceAcrossBothPanes() throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        controller.open(folder: scratch.root, selecting: [], cascadingFrom: nil)
        let window = try #require(controller.window)
        window.layoutIfNeeded()
        window.displayIfNeeded()
        let frameView = try #require(window.contentView?.superview)

        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: nil) }
        func backings(in view: NSView) -> [NSRect] {
            let own = String(describing: type(of: view)).contains("ScrollPocket") ? [frame(view)] : []
            return own + view.subviews.flatMap(backings)
        }
        let panes = frame(controller.innerSplit.splitView)
        let band = NSRect(x: panes.minX, y: panes.maxY, width: panes.width, height: window.frame.height - panes.maxY)
        #expect(band.height > 60)
        #expect(backings(in: frameView).contains(band))
    }

    @Test func defaultTerminalPreferenceAndLauncherDiscovery() throws {
        let suiteName = "com.sebastienguillon.MacExplorer.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferences(defaults: defaults)
        #expect(prefs.defaultTerminalPath == nil)

        let available = TerminalLauncher.availableTerminals(preferences: prefs)
        #expect(!available.isEmpty)
        let resolved = TerminalLauncher.resolvedTerminalURL(preferences: prefs)
        #expect(resolved != nil)

        // Setting a valid custom app path overrides resolution.
        if let first = available.first {
            prefs.defaultTerminalPath = first.url.path
            #expect(TerminalLauncher.resolvedTerminalURL(preferences: prefs)?.path == first.url.path)
        }
    }

    @Test func contextMenusContainRequiredActionsAndCarryEntrySnapshot() throws {
        let file = try scratch.makeFile("ctx/note.txt", bytes: 4)
        let entry = FileEntry(url: file, values: try? file.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let node = FileNode(entry: entry, parent: nil)
        let ops = FileOperations(clipboard: FileClipboard(pasteboard: NSPasteboard.withUniqueName()))

        let itemMenu = ContextMenuBuilder.itemMenu(for: [node], operations: ops)
        let itemSelectors = Set(itemMenu.items.compactMap(\.action))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.openSelection(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.renameSelection(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.duplicateSelection(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.cut(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.copy(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.copyPathToClipboard(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.moveToTrash(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.deleteImmediately(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.toggleQuickLook(_:))))
        #expect(itemSelectors.contains(#selector(BrowserWindowController.revealInFinder(_:))))

        // Every item action carries the clicked [FileEntry] snapshot so Open/Rename/Delete act on the clicked item.
        let openItem = try #require(itemMenu.items.first { $0.action == #selector(BrowserWindowController.openSelection(_:)) })
        let snapshot = try #require(openItem.representedObject as? [FileEntry])
        #expect(snapshot == [entry])

        let bgMenu = ContextMenuBuilder.backgroundMenu(operations: ops)
        let bgSelectors = Set(bgMenu.items.compactMap(\.action))
        #expect(bgSelectors.contains(#selector(BrowserWindowController.newFolder(_:))))
        #expect(bgSelectors.contains(#selector(BrowserWindowController.newFile(_:))))
        #expect(bgSelectors.contains(#selector(BrowserWindowController.paste(_:))))
        #expect(bgSelectors.contains(#selector(BrowserWindowController.openInTerminal(_:))))
        #expect(bgSelectors.contains(#selector(BrowserWindowController.copyPathToClipboard(_:))))
    }

    @Test func copyPathCopiesSelectionOrCurrentFolderAndTheButtonCopiesThePathShown() async throws {
        let dir = try scratch.makeFolder("cp")
        let file = try scratch.makeFile("cp/alpha.txt", bytes: 3)
        let pb = NSPasteboard.withUniqueName()
        let ops = FileOperations(clipboard: FileClipboard(pasteboard: pb))
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.operations = ops
        defer { controller.close() }

        #expect(controller.navigate(to: dir))
        #expect(await eventually { !controller.isBusy && controller.fileArea.displayedNodes.count == 1 })

        // Nothing selected -> copies current folder path.
        controller.copyPathToClipboard(nil)
        #expect(pb.string(forType: .string) == controller.folder?.path)

        // Item selected -> copies item path.
        controller.fileArea.select(names: ["alpha.txt"])
        controller.copyPathToClipboard(nil)
        #expect(pb.string(forType: .string) == FolderIdentity.canonicalPath(of: file))

        // The button next to the path copies the path it sits next to, selection or not.
        #expect(controller.pathRow.copyButton.isEnabled)
        controller.pathRow.copyButton.performClick(nil)
        #expect(pb.string(forType: .string) == controller.folder?.path)
        #expect(pb.string(forType: .string) == controller.pathRow.field.stringValue)
    }

    @Test func inlineRenameWorksInBothListAndThumbnailViews() async throws {
        let dir = try scratch.makeFolder("both")
        _ = try scratch.makeFile("both/sample.txt", bytes: 5)
        let store = try FolderSettingsStore(databaseURL: nil)
        let ops = FileOperations(clipboard: FileClipboard(pasteboard: NSPasteboard.withUniqueName()))
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.operations = ops
        defer { controller.close() }

        #expect(controller.navigate(to: dir))
        #expect(await eventually { !controller.isBusy && controller.fileArea.displayedNodes.count == 1 })

        // List view inline rename.
        let listNode = try #require(controller.fileArea.node(named: "sample.txt"))
        #expect(controller.fileArea.beginInlineRename(for: listNode, operations: ops))
        #expect(controller.fileArea.isRenaming)
        controller.fileArea.endInlineRename(quietly: false)
        #expect(!controller.fileArea.isRenaming)

        // Switch to Thumbnail view and ensure inline rename works there too!
        controller.userChoseLayout(.thumbnails)
        controller.window?.layoutIfNeeded()
        #expect(await eventually { !controller.isBusy })
        let thumbNode = try #require(controller.fileArea.node(named: "sample.txt"))
        #expect(controller.fileArea.beginInlineRename(for: thumbNode, operations: ops))
        #expect(controller.fileArea.isRenaming)
        controller.fileArea.endInlineRename(quietly: false)
        #expect(!controller.fileArea.isRenaming)
    }

    // MARK: Verified Audit Bug-Fix Regressions

    /// Regression: a failed SQLite write must NOT poison the in-memory cache, so a subsequent
    /// retry after the database lock clears actually writes to disk.
    @Test func failedSettingsWriteDoesNotPoisonCache() throws {
        let dir = try scratch.makeFolder("locktest")
        let folder = try #require(FolderIdentity.resolve(dir))
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }

        // Hold an exclusive lock on the database from a second connection.
        var blocker: OpaquePointer?
        try #require(sqlite3_open(scratch.databaseURL.path, &blocker) == SQLITE_OK)
        defer { sqlite3_close(blocker) }
        try #require(sqlite3_exec(blocker, "BEGIN EXCLUSIVE;", nil, nil, nil) == SQLITE_OK)

        let wroteWhileLocked = store.update(folder) { $0.textSize = 15 }
        #expect(!wroteWhileLocked)
        // Cache must still reflect the persisted state (not the failed optimistic value).
        #expect(store.overrides(for: folder).textSize == nil)

        try #require(sqlite3_exec(blocker, "ROLLBACK;", nil, nil, nil) == SQLITE_OK)

        // Retrying the exact same choice now succeeds and persists!
        let wroteAfterUnlock = store.update(folder) { $0.textSize = 15 }
        #expect(wroteAfterUnlock)
        #expect(store.overrides(for: folder).textSize == 15)

        let reopened = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { reopened.close() }
        #expect(reopened.overrides(for: folder).textSize == 15)
    }

    /// Regression: `ThumbnailItemView.nameLines` must never split a 2-UTF-16-unit emoji surrogate pair.
    @Test func thumbnailNameLinesNeverSplitsSurrogatePairEmoji() {
        let emoji = "😀😀😀😀😀😀"
        let (first, second) = ThumbnailItemView.nameLines(emoji, font: ThumbnailItemView.nameFont, width: 10)
        #expect(!first.isEmpty)
        // Valid UTF-8 roundtrip proves no unpaired UTF-16 surrogates were produced.
        #expect(String(data: Data(first.utf8), encoding: .utf8) == first)
        if let second {
            #expect(String(data: Data(second.utf8), encoding: .utf8) == second)
            #expect(first + second == emoji)
        }
    }

    /// Regression: relative typed path with nil folder returns nil rather than probing process CWD.
    @Test func relativeTypedPathWithoutCurrentFolderReturnsNil() {
        #expect(BrowserWindowController.destination(ofTypedPath: ".", relativeTo: nil) == nil)
        #expect(BrowserWindowController.destination(ofTypedPath: "relative-name", relativeTo: nil) == nil)
        #expect(BrowserWindowController.destination(ofTypedPath: "/", relativeTo: nil) == .folder(URL(fileURLWithPath: "/")))
    }

    /// Regression: `FileSizeText.string(0)` formats cleanly as zero bytes (used in Preview pane too).
    @Test func zeroByteFormattingIsNotEmptyOrDash() {
        let text = FileSizeText.string(0)
        #expect(!text.isEmpty && text != "--")
    }

    /// Regression: `openSelection` honors `menuItem.representedObject` snapshot and refuses to open
    /// a different replacement folder that took the same path after the menu was built.
    @Test func openSelectionHonorsMenuItemSnapshotAndRejectsReplacedFolder() async throws {
        let dir = try scratch.makeFolder("snap")
        let sub = try scratch.makeFolder("snap/box")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }

        #expect(controller.navigate(to: dir))
        #expect(await eventually { !controller.isBusy && controller.fileArea.displayedNodes.count == 1 })

        let originalNode = try #require(controller.fileArea.node(named: "box"))
        let originalFileID = originalNode.entry.fileID
        let menu = ContextMenuBuilder.itemMenu(for: [originalNode], operations: nil)
        let openItem = try #require(menu.items.first { $0.action == #selector(BrowserWindowController.openSelection(_:)) })

        // Replace `snap/box` with a brand-new folder (different inode) and reload.
        try FileManager.default.removeItem(at: sub)
        try scratch.makeFolder("snap/box")
        controller.fileArea.reload()
        #expect(await eventually {
            !controller.isBusy && controller.fileArea.node(named: "box")?.entry.fileID != originalFileID
        })

        // Triggering the stale menu item must NOT open the replacement folder!
        controller.openSelection(openItem)
        #expect(controller.folder?.path == FolderIdentity.canonicalPath(of: dir))
    }

    /// Regression: canonically equivalent NFC/NFD names produce distinct `FileNode` instances.
    @Test func nfcAndNfdFileEntriesProduceDistinctFileNodes() {
        let nfc = "/tmp/caf\u{00E9}.txt".withCString {
            URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil)
        }
        let nfd = "/tmp/cafe\u{0301}.txt".withCString {
            URL(fileURLWithFileSystemRepresentation: $0, isDirectory: false, relativeTo: nil)
        }
        let e1 = FileEntry(url: nfc, values: nil)
        let e2 = FileEntry(url: nfd, values: nil)
        #expect(Array(e1.name.utf8) != Array(e2.name.utf8))
        let sorted = FileSorter.sorted([e2, e1], by: .name, ascending: true)
        #expect(sorted.count == 2)
        #expect(Array(sorted[0].name.utf8) != Array(sorted[1].name.utf8))
    }
}
