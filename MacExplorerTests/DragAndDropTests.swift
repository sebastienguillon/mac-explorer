import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// A drag of files as a destination sees it. It stands in for the object AppKit hands over
/// during a real drag, so the tests go through the views' own entry points (`draggingEntered`,
/// `draggingUpdated`, `performDragOperation`) without a drag on the screen.
@MainActor final class FakeDrag: NSObject, NSDraggingInfo {
    private static var lastSequence = 0

    let draggingPasteboard: NSPasteboard
    var draggingSourceOperationMask: NSDragOperation
    /// Where the pointer is, in the window's coordinates.
    var draggingLocation = NSPoint.zero
    var draggingSequenceNumber: Int

    init(_ urls: [URL], allowed: NSDragOperation = FileDrop.offeredInApp) {
        draggingPasteboard = NSPasteboard.withUniqueName()
        draggingPasteboard.writeObjects(urls as [NSURL])
        draggingSourceOperationMask = allowed
        Self.lastSequence += 1
        draggingSequenceNumber = Self.lastSequence
    }

    isolated deinit {
        draggingPasteboard.releaseGlobally()
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

/// Notes what the views ask and tell their drop target, and does nothing with it.
@MainActor final class RecordingDropTarget: FileDropTarget {
    var answer: NSDragOperation = .copy
    var asked: [URL] = []
    var accepted: [URL] = []
    var trashed: [[URL]] = []

    func dragOperation(for info: any NSDraggingInfo, onto folder: URL) -> NSDragOperation {
        asked.append(folder)
        return answer
    }

    func acceptDrop(_ info: any NSDraggingInfo, onto folder: URL) -> Bool {
        accepted.append(folder)
        return true
    }

    func draggedToTrash(_ urls: [URL]) {
        trashed.append(urls)
    }
}

@Suite("Drag and drop")
@MainActor
struct DragAndDropTests {
    let scratch: Scratch
    let backend: MockFileBackend
    let ops: FileOperations
    let errors = ShownErrors()

    /// work/: Inbox/ (with Deep/ inside), Other/, a.txt, b.txt. Elsewhere/: c.txt.
    let work: URL
    let inbox: URL
    let other: URL
    let a: URL
    let b: URL
    let c: URL

    init() throws {
        scratch = try Scratch()
        backend = try MockFileBackend(trashDir: scratch.url(".MockTrash"))
        ops = FileOperations(clipboard: FileClipboard(pasteboard: NSPasteboard.withUniqueName()), backend: backend)
        ops.presentError = { [errors] message, detail, _, _ in errors.entries.append((message, detail)) }
        work = try scratch.makeFolder("work")
        inbox = try scratch.makeFolder("work/Inbox")
        try scratch.makeFolder("work/Inbox/Deep")
        other = try scratch.makeFolder("work/Other")
        a = try scratch.makeFile("work/a.txt", bytes: 3)
        b = try scratch.makeFile("work/b.txt", bytes: 4)
        c = try scratch.makeFile("Elsewhere/c.txt", bytes: 5)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// A window showing work/, listed and laid out.
    private func makeWindow(_ layout: FolderLayout = .list) async throws -> BrowserWindowController {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.operations = ops
        controller.open(folder: work, selecting: [], cascadingFrom: nil)
        if layout == .thumbnails { controller.userChoseLayout(.thumbnails) }
        #expect(await eventually { !controller.isBusy && controller.fileArea.displayedNodes.count == 4 })
        controller.window?.layoutIfNeeded()
        return controller
    }

    /// The middle of the row showing `name`, in the window's coordinates.
    private func rowPoint(_ name: String, in controller: BrowserWindowController) throws -> NSPoint {
        let list = controller.fileArea.list
        let node = try #require(controller.fileArea.node(named: name))
        let rect = list.outlineView.rect(ofRow: try #require(list.row(of: node)))
        return list.outlineView.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    }

    /// A place in the list below its last row.
    private func pointBelowRows(in controller: BrowserWindowController) -> NSPoint {
        let outline = controller.fileArea.list.outlineView
        let lastRow = outline.rect(ofRow: outline.numberOfRows - 1)
        return outline.convert(NSPoint(x: lastRow.midX, y: lastRow.maxY + 40), to: nil)
    }

    // MARK: The rules

    @Test func rulesFollowFinder() throws {
        let all = FileDrop.offeredInApp
        // The dragged items are on volume 1; the folder they are dropped on is on 1 or on 2.
        func dragged(_ urls: [URL]) -> DraggedFiles { DraggedFiles(urls: urls, volumeOf: { _ in 1 }) }
        func operation(_ files: DraggedFiles, _ folder: URL, _ allowed: NSDragOperation, sameVolume: Bool = true)
            -> NSDragOperation
        {
            FileDrop.operation(for: files, onto: folder, allowed: allowed, volumeOf: { _ in sameVolume ? 1 : 2 })
        }
        let file = dragged([a])
        // Within a volume files move, to another one they are copied.
        #expect(operation(file, inbox, all) == .move)
        #expect(operation(file, inbox, all, sameVolume: false) == .copy)
        #expect(FileDrop.operation(for: DraggedFiles(urls: [a]), onto: inbox, allowed: all) == .move)  // really one volume
        // Items from two volumes are copied: a move would only be one for some of them.
        var next: dev_t = 0
        let mixed = DraggedFiles(urls: [a, c], volumeOf: { _ in next += 1; return next })
        #expect(operation(mixed, inbox, all) == .copy)
        // ⌥ leaves the drag only copy, ⌘ only "generic": a copy and a move, whatever the volume.
        #expect(operation(file, inbox, .copy) == .copy)
        #expect(operation(file, inbox, .generic) == .generic)
        #expect(operation(file, inbox, .generic, sameVolume: false) == .generic)
        // A source that offers copies only gets a copy; one that offers neither gets nothing.
        #expect(operation(file, inbox, [.copy, .link]) == .copy)
        // One that leaves the choice to the destination without offering a move as such gets
        // a copy too: nothing is moved away from an app that did not say it could be.
        #expect(operation(file, inbox, [.copy, .generic]) == .copy)
        #expect(operation(file, inbox, [.copy, .link, .generic]) == .copy)
        #expect(operation(file, inbox, .link) == [])
        #expect(operation(file, inbox, []) == [])
        // Already in that folder: nothing to move, and ⌥ makes a copy next to the original.
        #expect(operation(file, work, all) == [])
        #expect(operation(file, work, .copy) == .copy)
        #expect(operation(dragged([a, c]), work, all) == .move)  // c is not there yet
        // Only onto a folder that exists.
        #expect(operation(file, b, all) == [])
        #expect(operation(file, scratch.url("work/Nowhere"), all) == [])
        #expect(operation(dragged([]), inbox, all) == [])
        // A folder goes neither onto itself nor into a folder it contains, copied or moved.
        let folder = dragged([inbox])
        #expect(operation(folder, inbox, all) == [])
        #expect(operation(folder, scratch.url("work/Inbox/Deep"), all) == [])
        #expect(operation(folder, scratch.url("work/Inbox/Deep"), .copy) == [])
        #expect(operation(folder, other, all) == .move)
        // What macOS requires where it is can be copied, never moved. (Nothing is dropped here.)
        let home = dragged([FileManager.default.homeDirectoryForCurrentUser])
        #expect(home.includesProtectedItem)
        #expect(operation(home, inbox, all) == [])
        #expect(operation(home, inbox, .copy) == .copy)
    }

    @Test func aFolderDraggedWithItemsInsideItTakesThemAlong() throws {
        // As a list with an expanded folder gives them: the folder, items inside it, and others.
        let deep = scratch.url("work/Inbox/Deep")
        let inside = try scratch.makeFile("work/Inbox/note.txt", bytes: 1)
        let lookalike = try scratch.makeFolder("work/Inbox-2")
        let files = DraggedFiles(urls: [inside, a, inbox, deep, lookalike, a])
        #expect(files.urls == [a, inbox, lookalike])
        #expect(DraggedFiles(urls: [deep, inside]).urls == [deep, inside])  // neither is inside the other
        #expect(FileDrop.outermost(["/x/F/a", "/x/F", "/x/F-1", "/x/F/a/b", "/x/G", "/x/F"]) == [1, 2, 4])
        #expect(FileDrop.outermost(["/x", "/"]) == [1])
        // Dropped on a folder that one of them holds, whatever the case of its name: refused.
        #expect(files.holds(folderAt: FileDrop.canonicalPath(deep)))
        #expect(files.holds(folderAt: FileDrop.canonicalPath(deep).uppercased()))
        #expect(!files.holds(folderAt: FileDrop.canonicalPath(other)))
        #expect(!files.holds(folderAt: FileDrop.canonicalPath(work)))
        // Names are compared as they are on disk, byte for byte: a name that begins with a
        // combining accent is inside its folder, and two spellings of "é" are two names.
        #expect(FileDrop.outermost(["/x/e", "/x/e/\u{301}a", "/x/z"]) == [0, 2])
        #expect(FileDrop.outermost(["/x/\u{E9}", "/x/e\u{301}", "/x/e\u{301}/a"]) == [0, 1])
        // Items are placed as the disk spells them, however the drag spells them: the same
        // folder in another case is the same folder.
        let shouting = URL(fileURLWithPath: work.path).appendingPathComponent("INBOX")
        if FileManager.default.fileExists(atPath: shouting.path) {  // a volume that ignores case, as most are
            #expect(DraggedFiles(urls: [shouting, inside, inbox]).urls == [shouting])
        }
    }

    /// A symbolic link is an item of its own: dragged with the folder it points to, or into,
    /// both are kept, whichever comes first.
    @Test func aLinkDraggedWithWhatItPointsToIsNotTakenForIt() async throws {
        let projects = try scratch.makeFolder("work/Projects")
        try scratch.makeFile("work/Projects/sub/plan.txt", bytes: 2)
        let latest = work.appendingPathComponent("Latest")
        try FileManager.default.createSymbolicLink(at: latest, withDestinationURL: projects)
        let shortcut = work.appendingPathComponent("zShortcut")
        try FileManager.default.createSymbolicLink(at: shortcut, withDestinationURL: projects.appendingPathComponent("sub"))
        #expect(DraggedFiles(urls: [latest, projects, shortcut]).urls == [latest, projects, shortcut])
        #expect(DraggedFiles(urls: [projects, shortcut, latest]).urls == [projects, shortcut, latest])
        // A folder reached through a dragged link is still inside what the link leads to.
        #expect(DraggedFiles(urls: [latest]).holds(folderAt: FileDrop.canonicalPath(latest.appendingPathComponent("sub"))))

        let drops = FileDropCoordinator()
        drops.operations = ops
        let drag = FakeDrag([latest, projects, shortcut])
        #expect(drops.dragOperation(for: drag, onto: other) == .move)
        #expect(drops.acceptDrop(drag, onto: other))
        #expect(await eventually { !ops.isTransferring })
        #expect(exists(other.appendingPathComponent("Projects/sub/plan.txt")))
        for name in ["Latest", "zShortcut"] {
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: other.appendingPathComponent(name).path)) != nil)
        }
        #expect(!exists(projects))
        #expect((try? FileManager.default.attributesOfItem(atPath: latest.path)) == nil)
        #expect(errors.entries.isEmpty)
    }

    @Test func theFolderAndWhatItHoldsArriveOnceWhenDroppedTogether() async throws {
        let inside = try scratch.makeFile("work/Inbox/note.txt", bytes: 1)
        let drops = FileDropCoordinator()
        drops.operations = ops
        let drag = FakeDrag([inside, inbox, a])
        #expect(drops.dragOperation(for: drag, onto: other) == .move)
        #expect(drops.acceptDrop(drag, onto: other))
        #expect(await eventually { !ops.isTransferring })
        #expect(exists(other.appendingPathComponent("Inbox/note.txt")))
        #expect(exists(other.appendingPathComponent("a.txt")))
        #expect(!exists(other.appendingPathComponent("note.txt")))  // not lifted out of its folder
        #expect(!exists(inbox) && !exists(a))
        #expect(errors.entries.isEmpty)
    }

    // MARK: The list

    @Test func everyViewThatTakesDropsIsRegisteredForFilesAndNothingStandsInTheirWay() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let list = controller.fileArea.list.outlineView
        let grid = controller.fileArea.thumbnails.collectionView
        let sidebar = controller.sidebar.outlineView
        #expect(await eventually { sidebar.numberOfRows > 2 })
        for view in [list, grid, controller.fileArea.view, sidebar] as [NSView] {
            #expect(view.registeredDraggedTypes.contains(.fileURL))
        }

        // AppKit gives a drag to the deepest view under the pointer that is registered for it,
        // and an image view is registered for files unless told otherwise: it would take the
        // drag and refuse it. So in both layouts, nothing inside these views may be registered.
        func registeredViews(in view: NSView) -> [NSView] {
            view.subviews.flatMap { ($0.registeredDraggedTypes.isEmpty ? [] : [$0]) + registeredViews(in: $0) }
        }
        func names(_ views: [NSView]) -> [String] { views.map { String(describing: type(of: $0)) } }
        controller.window?.layoutIfNeeded()
        #expect(list.numberOfRows == 4 && list.rowView(atRow: 0, makeIfNecessary: false) != nil)
        #expect(names(registeredViews(in: list)) == [])
        #expect(names(registeredViews(in: sidebar)) == [])
        #expect(names(registeredViews(in: controller.fileArea.view)) == ["FileOutlineView"])

        controller.userChoseLayout(.thumbnails)
        #expect(await eventually { !controller.isBusy && controller.fileArea.thumbnails.nodes.count == 4 })
        controller.window?.layoutIfNeeded()
        #expect(grid.visibleItems().count == 4)
        #expect(names(registeredViews(in: grid)) == [])
        #expect(names(registeredViews(in: controller.fileArea.view)) == ["FileCollectionView"])
    }

    /// AppKit finds these methods by their Objective-C names: one written with another
    /// signature would compile and never be called.
    @Test func appKitFindsTheDragAndDropMethods() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let list = controller.fileArea.list
        for selector in [
            #selector(NSOutlineViewDataSource.outlineView(_:pasteboardWriterForItem:)),
            #selector(NSOutlineViewDataSource.outlineView(_:draggingSession:willBeginAt:forItems:)),
            #selector(NSOutlineViewDataSource.outlineView(_:draggingSession:endedAt:operation:)),
            #selector(NSOutlineViewDataSource.outlineView(_:validateDrop:proposedItem:proposedChildIndex:)),
            #selector(NSOutlineViewDataSource.outlineView(_:acceptDrop:item:childIndex:)),
        ] {
            #expect(list.responds(to: selector), "\(selector)")
        }
        for selector in [
            #selector(NSOutlineViewDataSource.outlineView(_:validateDrop:proposedItem:proposedChildIndex:)),
            #selector(NSOutlineViewDataSource.outlineView(_:acceptDrop:item:childIndex:)),
        ] {
            #expect(controller.sidebar.responds(to: selector), "\(selector)")
        }
        let thumbnails = controller.fileArea.thumbnails
        // By name: the delegate protocol has two methods for some of these Swift names.
        for name in [
            "collectionView:canDragItemsAtIndexPaths:withEvent:",
            "collectionView:pasteboardWriterForItemAtIndexPath:",
            "collectionView:draggingSession:willBeginAtPoint:forItemsAtIndexPaths:",
            "collectionView:draggingSession:endedAtPoint:dragOperation:",
        ] {
            #expect(thumbnails.responds(to: NSSelectorFromString(name)), "\(name)")
        }
    }

    @Test func droppingOnAFolderRowMovesIntoItAndUndoBringsItBack() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let outline = controller.fileArea.list.outlineView
        let drag = FakeDrag([a])
        drag.draggingLocation = try rowPoint("Inbox", in: controller)

        #expect(outline.draggingEntered(drag) == .move)
        #expect(outline.draggingUpdated(drag) == .move)
        #expect(outline.performDragOperation(drag))
        let moved = inbox.appendingPathComponent("a.txt")
        #expect(await eventually { exists(moved) && !exists(a) })
        // The window showing the folder it left follows.
        #expect(await eventually { controller.fileArea.node(named: "a.txt") == nil })
        #expect(errors.entries.isEmpty)

        #expect(ops.undoManager.undoActionName == String(localized: "Move"))
        ops.undoManager.undo()
        await ops.waitForPendingUndoWork()
        #expect(exists(a) && !exists(moved))
    }

    @Test func holdingOptionCopiesAndUndoSendsTheCopyToTheTrash() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let outline = controller.fileArea.list.outlineView
        let drag = FakeDrag([a], allowed: .copy)
        drag.draggingLocation = try rowPoint("Inbox", in: controller)

        #expect(outline.draggingEntered(drag) == .copy)
        #expect(outline.performDragOperation(drag))
        let copy = inbox.appendingPathComponent("a.txt")
        #expect(await eventually { exists(copy) })
        #expect(exists(a))

        ops.undoManager.undo()
        await ops.waitForPendingUndoWork()
        #expect(!exists(copy) && exists(a))
        #expect(exists(backend.trashDir.appendingPathComponent("a.txt")))
    }

    @Test func droppingOnAFileRowOrBelowTheRowsGoesIntoTheFolderShown() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let list = controller.fileArea.list
        let outline = list.outlineView

        // From another folder, over a file's row: the whole list is the target.
        let drag = FakeDrag([c])
        drag.draggingLocation = try rowPoint("b.txt", in: controller)
        #expect(list.dropFolder(under: drag) == nil)
        #expect(outline.draggingEntered(drag) == .move)
        drag.draggingLocation = pointBelowRows(in: controller)
        #expect(list.dropFolder(under: drag) == nil)
        #expect(outline.draggingUpdated(drag) == .move)
        #expect(outline.performDragOperation(drag))
        #expect(await eventually { exists(work.appendingPathComponent("c.txt")) && !exists(c) })
        // The window selects what arrived.
        #expect(await eventually { controller.fileArea.selectedNodes.map(\.name) == ["c.txt"] })
    }

    @Test func nothingIsDroppedWhereItAlreadyIsNorAFolderIntoItself() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let outline = controller.fileArea.list.outlineView

        // a.txt is in the folder shown: over a file or below the rows there is nothing to do.
        let file = FakeDrag([a])
        file.draggingLocation = pointBelowRows(in: controller)
        #expect(outline.draggingEntered(file) == [])
        #expect(!outline.performDragOperation(file))
        // …but ⌥ makes a copy next to it.
        let copying = FakeDrag([a], allowed: .copy)
        copying.draggingLocation = pointBelowRows(in: controller)
        #expect(outline.draggingEntered(copying) == .copy)

        // A folder over its own row, then over another folder's.
        let folder = FakeDrag([inbox])
        folder.draggingLocation = try rowPoint("Inbox", in: controller)
        #expect(outline.draggingEntered(folder) == [])
        folder.draggingLocation = try rowPoint("Other", in: controller)
        #expect(outline.draggingUpdated(folder) == .move)

        try await Task.sleep(for: .milliseconds(100))
        #expect(exists(a) && exists(inbox) && !exists(other.appendingPathComponent("Inbox")))
    }

    @Test func nothingCanBeDroppedWhileACopyOrMoveIsUnderWay() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let outline = controller.fileArea.list.outlineView
        let first = FakeDrag([a])
        first.draggingLocation = try rowPoint("Inbox", in: controller)
        let second = FakeDrag([b])
        second.draggingLocation = try rowPoint("Inbox", in: controller)

        var answerDuringTransfer: NSDragOperation?
        ops.transferWillBegin = { _ in answerDuringTransfer = outline.draggingEntered(second) }
        #expect(outline.draggingEntered(first) == .move)
        #expect(outline.performDragOperation(first))
        #expect(await eventually { exists(inbox.appendingPathComponent("a.txt")) })
        #expect(answerDuringTransfer == [])
        #expect(await eventually { !ops.isTransferring })
        #expect(outline.draggingUpdated(second) == .move)
        #expect(exists(b))
    }

    @Test func aDropAsksTheSameQuestionsAsAPasteAndLeavesTheClipboardAlone() async throws {
        try Data("other".utf8).write(to: inbox.appendingPathComponent("a.txt"))
        ops.clipboard.cut([b])
        var asked: [String] = []
        ops.resolveConflict = { name, _, _ in
            asked.append(name)
            return ConflictDecision(choice: .skip, applyToAll: false)
        }
        #expect(await ops.drop([a], into: inbox, moving: true, window: nil).isEmpty)
        #expect(asked == ["a.txt"])
        #expect(exists(a))  // skipped: it stays where it was

        #expect(await ops.drop([a], into: other, moving: true, window: nil) == [other.appendingPathComponent("a.txt")])
        #expect(!exists(a))
        // b.txt is still cut, and a paste still moves it.
        #expect(ops.clipboard.isCutMode)
        #expect(ops.clipboard.fileURLs() == [b])
        #expect(await ops.paste(into: other, window: nil) == [other.appendingPathComponent("b.txt")])
    }

    // MARK: Thumbnails and the rest of the file area

    @Test func thumbnailsTakeDropsOnAFolderOrOnTheFolderShown() async throws {
        let controller = try await makeWindow(.thumbnails)
        defer { controller.close() }
        let thumbnails = controller.fileArea.thumbnails
        let grid = thumbnails.collectionView
        let inboxIndex = try #require(thumbnails.nodes.firstIndex { $0.name == "Inbox" })
        let inboxItem = IndexPath(item: inboxIndex, section: 0)
        let overInbox = grid.convert(
            NSPoint(x: grid.frameForItem(at: inboxIndex).midX, y: grid.frameForItem(at: inboxIndex).midY), to: nil)
        let overNothing = grid.convert(NSPoint(x: grid.bounds.maxX - 4, y: grid.bounds.maxY - 4), to: nil)
        #expect(grid.indexPathForItem(at: grid.convert(overNothing, from: nil)) == nil)

        // Over a folder's thumbnail: that folder, drawn as the target.
        let drag = FakeDrag([a])
        drag.draggingLocation = overInbox
        #expect(grid.draggingEntered(drag) == .move)
        #expect(thumbnails.dropTargetNode?.name == "Inbox")
        #expect((grid.item(at: inboxItem) as? ThumbnailItem)?.isDropTarget == true)
        #expect(controller.fileArea.dropFrame.isHidden)
        // Over the background: a.txt is already in the folder shown, so nothing.
        drag.draggingLocation = overNothing
        #expect(grid.draggingUpdated(drag) == [])
        #expect(thumbnails.dropTargetNode == nil)
        #expect((grid.item(at: inboxItem) as? ThumbnailItem)?.isDropTarget == false)
        #expect(controller.fileArea.dropFrame.isHidden)
        // Back over the folder, and released.
        drag.draggingLocation = overInbox
        #expect(grid.draggingUpdated(drag) == .move)
        #expect(grid.performDragOperation(drag))
        #expect(thumbnails.dropTargetNode == nil)
        #expect(await eventually { exists(inbox.appendingPathComponent("a.txt")) && !exists(a) })

        // A file from elsewhere over the background: into the folder shown, with its outline.
        #expect(await eventually { !ops.isTransferring })
        let incoming = FakeDrag([c])
        incoming.draggingLocation = overNothing
        #expect(grid.draggingEntered(incoming) == .move)
        #expect(!controller.fileArea.dropFrame.isHidden)
        grid.draggingExited(incoming)
        #expect(controller.fileArea.dropFrame.isHidden)
        #expect(grid.draggingEntered(incoming) == .move)
        #expect(grid.performDragOperation(incoming))
        #expect(controller.fileArea.dropFrame.isHidden)
        #expect(await eventually { exists(work.appendingPathComponent("c.txt")) && !exists(c) })
    }

    @Test func theRestOfTheFileAreaTakesDropsIntoTheFolderShown() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let area = try #require(controller.fileArea.view as? FileAreaView)

        let drag = FakeDrag([c])
        #expect(area.draggingEntered(drag) == .move)
        #expect(!controller.fileArea.dropFrame.isHidden)
        area.draggingExited(drag)
        #expect(controller.fileArea.dropFrame.isHidden)
        #expect(area.draggingUpdated(drag) == .move)
        #expect(area.performDragOperation(drag))
        #expect(controller.fileArea.dropFrame.isHidden)
        #expect(await eventually { exists(work.appendingPathComponent("c.txt")) && !exists(c) })

        // What is already there has nowhere to go.
        #expect(await eventually { !ops.isTransferring })
        let same = FakeDrag([b])
        #expect(area.draggingEntered(same) == [])
        #expect(controller.fileArea.dropFrame.isHidden)
    }

    // MARK: Dragging out

    @Test func itemsAreDraggedOutAsTheirFiles() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let list = controller.fileArea.list
        let node = try #require(controller.fileArea.node(named: "a.txt"))
        let writer = try #require(list.outlineView(list.outlineView, pasteboardWriterForItem: node))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.writeObjects([writer])
        #expect(FileDrop.files(on: pasteboard).map(FileDrop.canonicalPath) == [FileDrop.canonicalPath(a)])
        #expect(pasteboard.types?.contains(.fileURL) == true)

        controller.userChoseLayout(.thumbnails)
        #expect(await eventually { !controller.isBusy && controller.fileArea.thumbnails.nodes.count == 4 })
        let thumbnails = controller.fileArea.thumbnails
        let index = try #require(thumbnails.nodes.firstIndex { $0.name == "b.txt" })
        let other = try #require(
            thumbnails.collectionView(thumbnails.collectionView, pasteboardWriterForItemAt: IndexPath(item: index, section: 0)))
        pasteboard.clearContents()
        pasteboard.writeObjects([other])
        #expect(FileDrop.files(on: pasteboard).map(FileDrop.canonicalPath) == [FileDrop.canonicalPath(b)])
    }

    @Test func aDragThatEndsOnTheTrashSendsTheItemsThere() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let list = controller.fileArea.list

        // The list reports the files the drag began with, whatever is on a pasteboard by then.
        var ended: [([URL], NSDragOperation)] = []
        let wired = list.onDragEnded
        list.onDragEnded = { ended.append(($0, $1)) }
        let node = try #require(controller.fileArea.node(named: "a.txt"))
        let session = NSDraggingSession()  // never looked at
        list.outlineView(list.outlineView, draggingSession: session, willBeginAt: .zero, forItems: [node])
        list.outlineView(list.outlineView, draggingSession: session, endedAt: .zero, operation: .delete)
        list.outlineView(list.outlineView, draggingSession: session, endedAt: .zero, operation: .delete)
        #expect(ended.map(\.0) == [[node.url], []])
        list.onDragEnded = wired

        // Any other ending leaves the files alone: the destination did the work.
        list.onDragEnded?([a], .move)
        list.onDragEnded?([a], .copy)
        list.onDragEnded?([a], [])
        try await Task.sleep(for: .milliseconds(100))
        #expect(exists(a))

        let gone = work.appendingPathComponent("gone.txt")
        list.onDragEnded?([a, gone], .delete)
        #expect(await eventually { !exists(a) })
        #expect(exists(backend.trashDir.appendingPathComponent("a.txt")))
        #expect(errors.entries.isEmpty)  // the one that was no longer there is no error
        ops.undoManager.undo()
        await ops.waitForPendingUndoWork()
        #expect(exists(a))

        // Nothing left in place: nothing to do, and nothing said.
        controller.drops.draggedToTrash([gone])
        try await Task.sleep(for: .milliseconds(100))
        #expect(errors.entries.isEmpty)
    }

    /// While a name is being typed or applied, nothing is dragged out and nothing is dropped
    /// in: a drag would carry the old name, and a drop could aim at a folder about to change its.
    @Test func noDragBeginsAndNoDropLandsDuringAnInlineRename() async throws {
        for layout in [FolderLayout.list, .thumbnails] {
            let controller = try await makeWindow(layout)
            defer { controller.close() }
            let area = controller.fileArea
            let list = area.list
            let thumbnails = area.thumbnails
            let node = try #require(area.node(named: "b.txt"))
            let first = IndexPath(item: 0, section: 0)
            let event = try #require(
                NSEvent.mouseEvent(
                    with: .leftMouseDragged, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
            func canDrag() -> Bool {
                layout == .list
                    ? list.outlineView(list.outlineView, pasteboardWriterForItem: node) != nil
                    : thumbnails.collectionView(thumbnails.collectionView, canDragItemsAt: [first], with: event)
            }
            // A drag from elsewhere, over the rest of the area and, in the list, over a folder's row.
            let drag = FakeDrag([c])
            let root = try #require(area.view as? FileAreaView)
            func overAFolder() throws -> NSDragOperation? {
                guard layout == .list else { return nil }
                // Left and entered again: a list only asks again when the pointer has moved.
                list.outlineView.draggingExited(drag)
                drag.draggingLocation = try rowPoint("Inbox", in: controller)
                return list.outlineView.draggingEntered(drag)
            }

            #expect(canDrag())
            #expect(root.draggingEntered(drag) == .move)
            #expect(try overAFolder() ?? .move == .move)
            #expect(area.beginInlineRename(for: node, operations: ops))
            #expect(!canDrag())
            #expect(root.draggingUpdated(drag) == [])
            #expect(try overAFolder() ?? [] == [])
            #expect(!root.performDragOperation(drag))
            if layout == .list { #expect(!list.outlineView.performDragOperation(drag)) }
            #expect(area.isRenaming)  // and the rename goes on

            // The same while the name is applied, which takes a moment.
            let host: NSView = layout == .list ? list.outlineView : thumbnails.collectionView
            let field = try #require(host.subviews.compactMap { $0 as? NSTextField }.last { $0.isEditable })
            let newName = layout == .list ? "b in the list.txt" : "b in the grid.txt"
            field.currentEditor()?.string = newName
            field.stringValue = newName
            area.renameSession?.commit()
            #expect(area.isRenaming)
            #expect(!canDrag())
            #expect(root.draggingUpdated(drag) == [])
            #expect(try overAFolder() ?? [] == [])
            #expect(await eventually { !area.isRenaming })
            #expect(exists(work.appendingPathComponent(newName)) && !exists(b))
            // Until the folder is read again its row still bears the old name: it is not
            // dragged as a file that is no longer there.
            let writer = list.outlineView(list.outlineView, pasteboardWriterForItem: node) as? NSURL
            #expect(writer.map { exists($0 as URL) } ?? true)
            #expect(await eventually { area.node(named: newName) != nil && !controller.isBusy })
            let renamed = try #require(area.node(named: newName))
            #expect((list.outlineView(list.outlineView, pasteboardWriterForItem: renamed) as? NSURL)?.lastPathComponent == newName)
            #expect(root.draggingUpdated(drag) == .move)
            #expect(exists(c))
            try FileManager.default.moveItem(at: work.appendingPathComponent(newName), to: b)
        }
    }

    @Test func anItemThatIsNoLongerThereIsNotDraggedOut() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let list = controller.fileArea.list
        let node = try #require(controller.fileArea.node(named: "a.txt"))
        #expect(list.outlineView(list.outlineView, pasteboardWriterForItem: node) != nil)
        try FileManager.default.removeItem(at: a)
        // Whether or not the list has been read again by now, the file is not offered.
        #expect(list.outlineView(list.outlineView, pasteboardWriterForItem: node) == nil)

        controller.userChoseLayout(.thumbnails)
        #expect(await eventually { !controller.isBusy && controller.fileArea.thumbnails.nodes.count == 3 })
        let thumbnails = controller.fileArea.thumbnails
        let index = try #require(thumbnails.nodes.firstIndex { $0.name == "b.txt" })
        let path = IndexPath(item: index, section: 0)
        #expect(thumbnails.collectionView(thumbnails.collectionView, pasteboardWriterForItemAt: path) != nil)
        try FileManager.default.removeItem(at: b)
        #expect(thumbnails.collectionView(thumbnails.collectionView, pasteboardWriterForItemAt: path) == nil)
    }

    @Test func itemsAreOfferedAsIntendedInsideTheAppAndToOtherApps() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        let session = NSDraggingSession()  // never looked at
        for view in [controller.fileArea.list.outlineView, controller.fileArea.thumbnails.collectionView] as [any NSDraggingSource] {
            #expect(view.draggingSession(session, sourceOperationMaskFor: .withinApplication) == FileDrop.offeredInApp)
            #expect(view.draggingSession(session, sourceOperationMaskFor: .outsideApplication) == FileDrop.offeredToOtherApps)
        }
        // Only the Trash in the Dock deletes; other apps get a copy or a move, nothing else.
        #expect(!FileDrop.offeredInApp.contains(.delete))
        #expect(FileDrop.offeredToOtherApps == [.copy, .move, .delete])
    }

    /// Released on the Trash, a drag from the grid sends there the files it began with,
    /// whatever the grid shows by then.
    @Test func aDragFromTheGridThatEndsOnTheTrashSendsItsFilesThere() async throws {
        let controller = try await makeWindow(.thumbnails)
        defer { controller.close() }
        let thumbnails = controller.fileArea.thumbnails
        let grid = thumbnails.collectionView
        let session = NSDraggingSession()  // never looked at
        let indexA = try #require(thumbnails.nodes.firstIndex { $0.name == "a.txt" })
        let indexB = try #require(thumbnails.nodes.firstIndex { $0.name == "b.txt" })
        let dragged: Set<IndexPath> = [IndexPath(item: indexB, section: 0), IndexPath(item: indexA, section: 0)]

        // Ended anywhere else, nothing happens to the files.
        thumbnails.collectionView(grid, draggingSession: session, willBeginAt: .zero, forItemsAt: dragged)
        thumbnails.collectionView(grid, draggingSession: session, endedAt: .zero, dragOperation: .move)
        try await Task.sleep(for: .milliseconds(100))
        #expect(exists(a) && exists(b))

        thumbnails.collectionView(grid, draggingSession: session, willBeginAt: .zero, forItemsAt: dragged)
        thumbnails.clear()  // the grid shows nothing any more
        thumbnails.collectionView(grid, draggingSession: session, endedAt: .zero, dragOperation: .delete)
        #expect(await eventually { !exists(a) && !exists(b) })
        #expect(exists(backend.trashDir.appendingPathComponent("a.txt")))
        #expect(exists(backend.trashDir.appendingPathComponent("b.txt")))
        // A second ending without a beginning has no files to send.
        thumbnails.collectionView(grid, draggingSession: session, endedAt: .zero, dragOperation: .delete)
        try await Task.sleep(for: .milliseconds(100))
        #expect(exists(inbox) && exists(other))
        #expect(errors.entries.isEmpty)
    }

    // MARK: The drop itself

    @Test func whatIsDroppedIsWhatTheDragCarriesAtThatMoment() async throws {
        let drops = FileDropCoordinator()
        drops.operations = ops
        // A drag that only hovered, then another one that happens to bear the same number.
        let hovered = FakeDrag([a])
        #expect(drops.dragOperation(for: hovered, onto: inbox) == .move)
        let dropped = FakeDrag([b])
        dropped.draggingSequenceNumber = hovered.draggingSequenceNumber
        #expect(drops.acceptDrop(dropped, onto: inbox))
        #expect(await eventually { !ops.isTransferring })
        #expect(exists(inbox.appendingPathComponent("b.txt")) && !exists(b))
        #expect(exists(a) && !exists(inbox.appendingPathComponent("a.txt")))
    }

    @Test func aDropIsTakenOrRefusedThereAndThen() async throws {
        let drops = FileDropCoordinator()
        drops.operations = ops
        // Two drops and a paste in the same instant: the first is under way before the others
        // are asked, and they are refused.
        ops.clipboard.copy([c])
        #expect(drops.acceptDrop(FakeDrag([a]), onto: inbox))
        #expect(ops.isTransferring)
        #expect(!drops.acceptDrop(FakeDrag([b]), onto: inbox))
        #expect(await ops.paste(into: other, window: nil).isEmpty)
        #expect(await eventually { !ops.isTransferring })
        #expect(exists(inbox.appendingPathComponent("a.txt")))
        #expect(exists(b))
        #expect(!exists(other.appendingPathComponent("c.txt")))
        // Once it is over, the paste goes through.
        #expect(await ops.paste(into: other, window: nil).count == 1)
        // Refused too where the rules refuse it, and without file operations.
        #expect(!drops.acceptDrop(FakeDrag([b]), onto: work))
        #expect(!FileDropCoordinator().acceptDrop(FakeDrag([b]), onto: inbox))
        #expect(!ops.isTransferring)
    }

    @Test func arrivalsThatAreNotShownLeaveTheSelectionAlone() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        controller.fileArea.showHiddenFiles = false
        #expect(await eventually { !controller.isBusy })
        controller.fileArea.select(names: ["b.txt"])
        let shown = try #require(controller.folder?.url)
        let hidden = try scratch.makeFile("Elsewhere/.secret", bytes: 2)
        #expect(await ops.drop([hidden], into: shown, moving: true, window: nil).count == 1)
        #expect(await eventually { !controller.isBusy })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await eventually { !controller.isBusy })
        #expect(controller.fileArea.selectedNodes.map(\.name) == ["b.txt"])
        // One that is shown is selected.
        #expect(await ops.drop([c], into: shown, moving: true, window: nil).count == 1)
        #expect(await eventually { controller.fileArea.selectedNodes.map(\.name) == ["c.txt"] })
    }

    /// The rows are drawn again from the listing already read (here: hidden files turned on)
    /// while the listing that will show the arrival is still being read: the arrival is
    /// selected when that one comes, not forgotten.
    @Test func arrivalsWaitForAListingReadAfterTheyCame() async throws {
        let controller = try await makeWindow()
        defer { controller.close() }
        try Data("new".utf8).write(to: work.appendingPathComponent("new.txt"))
        controller.fileArea.reload(selectingArrivals: ["new.txt"])
        controller.fileArea.showHiddenFiles.toggle()
        #expect(await eventually { controller.fileArea.selectedNodes.map(\.name) == ["new.txt"] })
    }

    // MARK: The sidebar

    /// The window is given no file operations and the sidebar a target that only takes notes:
    /// nothing is dropped into the real folders the sidebar lists.
    @Test func theSidebarTakesDropsOnItsFoldersOnly() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        let recorder = RecordingDropTarget()
        controller.sidebar.dropTarget = recorder
        controller.open(folder: work, selecting: [], cascadingFrom: nil)
        let outline = controller.sidebar.outlineView
        #expect(await eventually { outline.numberOfRows > 2 })
        controller.window?.layoutIfNeeded()

        func point(row: Int) -> NSPoint {
            let rect = outline.rect(ofRow: row)
            return outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        }
        let rows = 0..<outline.numberOfRows
        let folderRow = try #require(rows.first { outline.item(atRow: $0) is SidebarViewController.Item })
        let headerRow = try #require(rows.first { outline.item(atRow: $0) is SidebarViewController.Section })
        let folder = try #require(outline.item(atRow: folderRow) as? SidebarViewController.Item)

        let drag = FakeDrag([a])
        drag.draggingLocation = point(row: headerRow)
        #expect(outline.draggingEntered(drag) == [])
        #expect(recorder.asked.isEmpty)

        drag.draggingLocation = point(row: folderRow)
        #expect(outline.draggingUpdated(drag) == .copy)
        #expect(recorder.asked.last == folder.url)
        #expect(outline.performDragOperation(drag))
        #expect(recorder.accepted == [folder.url])
        #expect(exists(a))

        // With the window's own target and no file operations, nothing is taken.
        controller.sidebar.dropTarget = controller.drops
        #expect(outline.draggingUpdated(drag) == [])
    }
}
