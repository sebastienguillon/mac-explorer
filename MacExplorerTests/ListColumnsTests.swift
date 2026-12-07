import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import MacExplorer

/// A list in an offscreen window that is never ordered in, wired as a window wires it: what the
/// user does is recorded into `overrides` (the folder's record) and comes back as an `apply`, as
/// the store's change notification brings it back to every window.
@MainActor
private final class ListHarness {
    let window: NSWindow
    let list = ListViewController()
    var overrides = FolderViewOverrides()
    var visibility: [[String]] = []
    var widths: [[ListColumn: Double]] = []
    var orders: [[String]] = []
    /// Off: the list is shown settings but nothing comes back (a list without a store).
    var echoes = true

    init(width: CGFloat = 900, overrides record: FolderViewOverrides = FolderViewOverrides()) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 400), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        overrides = record
        let view = list.view
        view.frame = window.contentView?.bounds ?? .zero
        view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(view)
        list.onUserSetColumnVisibility = { [unowned self] changes in
            visibility.append(changes.map { "\($0.0.rawValue)=\($0.1)" })
            for (column, visible) in changes { overrides.setColumn(column, visible: visible) }
            if echoes { apply() }
        }
        list.onUserResizedColumns = { [unowned self] changes in
            widths.append(changes)
            for (column, width) in changes { overrides.setColumn(column, width: width) }
            if echoes { apply() }
        }
        list.onUserReorderedColumns = { [unowned self] order in
            orders.append(order)
            overrides.columnOrder = order
            if echoes { apply() }
        }
        layOut()
        apply(previous: nil)
        layOut()
    }

    var settings: FolderViewSettings { FolderViewSettings(overrides) }
    var recordedNothing: Bool { visibility.isEmpty && widths.isEmpty && orders.isEmpty }

    func apply(previous: ListAppearance? = nil) {
        list.apply(ListAppearance(settings), previous: previous ?? list.appearance)
    }

    func applyAll() { list.apply(ListAppearance(settings), previous: nil) }

    func layOut() { window.contentView?.layoutSubtreeIfNeeded() }

    func show(_ nodes: [FileNode]) {
        list.display(nodes, selecting: [], scrollToTop: true)
        layOut()
    }

    func liveWidth(_ column: ListColumn) -> CGFloat { list.width(of: column) ?? -1 }

    /// Every shown column's live width, Name included.
    var shownWidths: [String: Int] {
        var result: [String: Int] = [:]
        for tableColumn in list.outlineView.tableColumns where !tableColumn.isHidden {
            result[tableColumn.identifier.rawValue] = Int(tableColumn.width.rounded())
        }
        return result
    }

    var tableFillsTheClip: Bool { abs(list.tableWidth - list.clipWidth) < 1 }

    /// The shown columns take exactly the clip view's width (with the table's insets), as Name
    /// filling makes them.
    var columnsFillTheClip: Bool {
        let outline = list.outlineView
        guard let last = outline.tableColumns.indices.last(where: { !outline.tableColumns[$0].isHidden }) else {
            return false
        }
        return abs(outline.rect(ofColumn: last).maxX + outline.rect(ofColumn: 0).minX - list.clipWidth) < 1
    }

    var order: [String] { list.outlineView.tableColumns.map(\.identifier.rawValue) }

    func close() { window.close() }
}

/// List columns and appearance: every column change is recorded only from the user's own
/// actions in the header, and what the window shows after a change is what the folder reopens
/// with.
@Suite("List columns", .serialized)
struct ListColumnsTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func nodes(_ folder: URL) async throws -> [FileNode] {
        let entries = try await FolderLoader.load(folder)
        return FileSorter.sorted(entries, by: .name, ascending: true).map { FileNode(entry: $0, parent: nil) }
    }

    // MARK: Nothing but the user records

    @Test func applyingSettingsRecordsNothing() throws {
        let harness = ListHarness()
        defer { harness.close() }
        var first = FolderViewOverrides()
        first.setColumn(.dateAdded, visible: true)
        first.setColumn(.size, width: 150)
        first.columnOrder = ["name", "kind", "size", "dateModified"]
        first.textSize = 15
        var second = FolderViewOverrides()
        second.setColumn(.kind, visible: false)
        second.setColumn(.name, width: 300)
        second.iconSize = 32
        second.useRelativeDates = false
        var third = FolderViewOverrides()
        third.setColumn(.comments, visible: true)
        third.setColumn(.comments, width: 420)
        third.showIconPreview = false
        for record in [first, second, third, FolderViewOverrides()] {
            harness.overrides = record
            harness.apply()
            harness.layOut()
            harness.overrides = record
            harness.applyAll()
            harness.layOut()
        }
        #expect(harness.recordedNothing)
    }

    @Test func programmaticWidthAndWindowResizeRecordNothing() throws {
        let harness = ListHarness()
        defer { harness.close() }
        harness.list.setWidthInCode(.kind, 200)
        harness.list.setWidthInCode(.name, 150)
        for width in [1400, 700, 1000] as [CGFloat] {
            harness.window.setContentSize(NSSize(width: width, height: 400))
            harness.layOut()
        }
        #expect(harness.recordedNothing)
        #expect(harness.overrides.isEmpty)
    }

    // MARK: Divider drags

    @Test func realDividerDragRecordsOnlyTheDraggedColumnOnce() throws {
        let harness = ListHarness()
        defer { harness.close() }
        var recordedDuringTracking = false
        let observer = NotificationCenter.default.addObserver(
            forName: NSOutlineView.columnDidResizeNotification, object: harness.list.outlineView, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                if harness.list.isTrackingHeader && !harness.widths.isEmpty { recordedDuringTracking = true }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        harness.list.simulateDividerDrag(.size, by: 60)
        #expect(harness.widths == [[.size: 157]])
        #expect(!recordedDuringTracking)
        #expect(harness.overrides.columns.keys.sorted() == ["size"])
        #expect(harness.visibility.isEmpty && harness.orders.isEmpty)
    }

    @Test func noNeighbourShrinksDuringADrag() throws {
        let harness = ListHarness()
        defer { harness.close() }
        var kindWidths: [CGFloat] = []
        var resized: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: NSOutlineView.columnDidResizeNotification, object: harness.list.outlineView, queue: nil
        ) { notification in
            // Posted on the main thread (queue nil: delivered where it is posted).
            let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn
            MainActor.assumeIsolated {
                guard harness.list.isTrackingHeader else { return }
                resized.append(column?.identifier.rawValue ?? "?")
                kindWidths.append(harness.liveWidth(.kind))
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        harness.list.simulateDividerDrag(.size, by: 60)
        #expect(!resized.isEmpty)
        #expect(Set(resized) == ["size"])
        #expect(kindWidths.allSatisfy { $0 == 115 })
        #expect(harness.liveWidth(.kind) == 115)
    }

    @Test func liveWidthsEqualEffectiveAfterADrag() throws {
        let harness = ListHarness()
        defer { harness.close() }
        harness.list.simulateDividerDrag(.size, by: 60)
        harness.layOut()
        let afterDrag = harness.shownWidths
        #expect(harness.list.nameFills)
        #expect(harness.tableFillsTheClip)
        // What reopening the folder shows: a fresh apply of the stored record.
        let reopened = ListHarness(overrides: harness.overrides)
        defer { reopened.close() }
        #expect(reopened.shownWidths == afterDrag)
        #expect(reopened.tableFillsTheClip)
        #expect(afterDrag["size"] == 157 && afterDrag["kind"] == 115 && afterDrag["dateModified"] == 181)
    }

    @Test func otherWindowMatchesAfterADrag() throws {
        let first = ListHarness()
        let second = ListHarness()
        defer {
            first.close()
            second.close()
        }
        first.list.simulateDividerDrag(.size, by: 60)
        first.list.simulateDividerDrag(.kind, by: -20)
        // The store's notification brings the change to the other window.
        second.overrides = first.overrides
        second.apply()
        second.layOut()
        #expect(second.shownWidths == first.shownWidths)
        #expect(second.tableFillsTheClip)
        #expect(second.recordedNothing)
    }

    @Test func draggingNameRecordsNameOnly() throws {
        let harness = ListHarness()
        defer { harness.close() }
        let before = harness.liveWidth(.name)
        harness.list.simulateDividerDrag(.name, by: -80)
        #expect(harness.widths == [[.name: Double(before - 80)]])
        #expect(!harness.list.nameFills)
        // A window resize then changes Name without recording anything.
        harness.window.setContentSize(NSSize(width: 1300, height: 400))
        harness.layOut()
        #expect(harness.widths.count == 1)
    }

    @Test func doubleClickOnDividerRecordsThatColumn() async throws {
        let folder = try scratch.makeFolder("A")
        FileManager.default.createFile(atPath: folder.path + "/a file with a rather long name.txt", contents: Data())
        let harness = ListHarness()
        defer { harness.close() }
        harness.show(try await nodes(folder))
        harness.list.simulateDividerDoubleClick(.kind)
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.widths.count == 1)
        #expect(harness.widths.first.map { Array($0.keys) } == [.kind])
        #expect(harness.overrides.columns.keys.sorted() == ["kind"])
        #expect(harness.tableFillsTheClip)
    }

    // MARK: Header menu and order

    @Test func systemMenuToggleRecordsVisibility() throws {
        let harness = ListHarness()
        defer { harness.close() }
        #expect(harness.list.outlineView.headerView is ListHeaderView)
        let menu = try #require(harness.list.headerMenu())
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(Array(titles.prefix(9)) == ListColumn.builtInOrder.map(\.title))
        let nameItem = try #require(menu.items.first { $0.title == ListColumn.name.title })
        #expect(!nameItem.isEnabled && nameItem.state == .on)
        let index = try #require(menu.items.firstIndex { $0.title == ListColumn.version.title })
        menu.performActionForItem(at: index)
        #expect(harness.visibility == [["version=true"]])
        #expect(harness.overrides.columns["version"]?.visible == true)
        #expect(harness.widths.isEmpty)
        #expect(harness.tableFillsTheClip)
    }

    @Test func headerDragRecordsWholeOrderAndNameStaysFirst() throws {
        let harness = ListHarness()
        defer { harness.close() }
        let outline = harness.list.outlineView
        #expect(!harness.list.outlineView(outline, shouldReorderColumn: 0, toColumn: 3))
        #expect(!harness.list.outlineView(outline, shouldReorderColumn: 0, toColumn: -1))
        #expect(!harness.list.outlineView(outline, shouldReorderColumn: 4, toColumn: 0))
        #expect(harness.list.outlineView(outline, shouldReorderColumn: 4, toColumn: -1))
        #expect(harness.list.outlineView(outline, shouldReorderColumn: 4, toColumn: 1))

        harness.list.simulateHeaderDrag(.name, to: 2)
        #expect(harness.orders.isEmpty)
        #expect(harness.order.first == "name")

        // Shown: name, dateModified, size, kind. Kind to the second place.
        harness.list.simulateHeaderDrag(.kind, to: 1)
        #expect(harness.orders.count == 1)
        let order = try #require(harness.orders.last)
        #expect(order.count == 9 && Set(order) == Set(ListColumn.allCases.map(\.rawValue)))
        #expect(order.first == "name")
        #expect(order.firstIndex(of: "kind") == 1)
        #expect(harness.order == order)

        harness.list.simulateHeaderDrag(.size, to: 0)
        #expect(harness.order.first == "name")
        #expect(harness.list.width(of: .name) != nil)
    }

    // MARK: Name

    @Test func nameFillsTheWindowWithoutAStoredWidth() throws {
        let harness = ListHarness()
        defer { harness.close() }
        #expect(harness.list.nameFills)
        #expect(harness.tableFillsTheClip)
        harness.window.setContentSize(NSSize(width: 1300, height: 400))
        harness.layOut()
        #expect(harness.tableFillsTheClip)
        var showsMore = harness.overrides
        showsMore.setColumn(.dateAdded, visible: true)
        harness.overrides = showsMore
        harness.apply()
        harness.layOut()
        #expect(harness.tableFillsTheClip)
        #expect(harness.recordedNothing)
    }

    @Test func storedNameWidthIsUsedAsIs() throws {
        var record = FolderViewOverrides()
        record.setColumn(.name, width: 300)
        let harness = ListHarness(overrides: record)
        defer { harness.close() }
        #expect(!harness.list.nameFills)
        #expect(harness.liveWidth(.name) == 300)
        #expect(harness.list.columnsDescription.first == "name:on:300")
    }

    /// A dragged Name width is applied as is, then follows the window: a narrower window takes
    /// as much from Name as the list's width shrank, within Name's limits, also while the table
    /// is wider than the list (AppKit's autoresizing leaves such a table alone, so it stayed
    /// wider at every smaller size, its last columns cut off). A window back at a size shows
    /// Name as it was at that size. Nothing is recorded.
    @Test func draggedNameFollowsTheWindowAlsoWhenTheTableOverflows() throws {
        var record = FolderViewOverrides()
        record.setColumn(.name, width: 500)
        let harness = ListHarness(width: 900, overrides: record)
        defer { harness.close() }
        #expect(harness.liveWidth(.name) == 500)
        let overflow = harness.list.tableWidth - harness.list.clipWidth
        #expect(overflow > 20, "table \(harness.list.tableWidth), clip \(harness.list.clipWidth)")
        // Name's minimum is 80: at 400 it would be 0.
        for (width, name) in [(800, 400), (600, 200), (900, 500), (400, 80), (700, 300), (900, 500)]
            as [(CGFloat, CGFloat)]
        {
            harness.window.setContentSize(NSSize(width: width, height: 400))
            harness.layOut()
            #expect(harness.liveWidth(.name) == name, "\(width): \(harness.list.columnsDescription)")
            if name > 80 {
                #expect(abs(harness.list.tableWidth - harness.list.clipWidth - overflow) < 1, "\(width)")
            }
        }
        #expect(!harness.list.nameFills)
        #expect(harness.recordedNothing)
    }

    /// A window that opened with the table wider than the list, then grows: the growth first
    /// takes up the overflow, Name keeping the folder's width until the columns fit, and only
    /// the rest widens Name. Back at the opening size, Name is as it opened, overflow included
    /// [review round 3: 146 opening 23 pt too wide stayed 23 pt too wide at every larger size].
    @Test func draggedNameTakesUpTheOverflowFirstWhenTheWindowGrows() throws {
        var record = FolderViewOverrides()
        record.setColumn(.name, width: 500)
        let harness = ListHarness(width: 900, overrides: record)
        defer { harness.close() }
        let overflow = harness.list.tableWidth - harness.list.clipWidth
        #expect(overflow > 20, "table \(harness.list.tableWidth), clip \(harness.list.clipWidth)")
        func resize(_ width: CGFloat) {
            harness.window.setContentSize(NSSize(width: width, height: 400))
            harness.layOut()
        }
        // Part of the overflow taken up: Name as it opened, the table 10 pt wider than the list.
        resize(900 + overflow - 10)
        #expect(harness.liveWidth(.name) == 500, "\(harness.list.columnsDescription)")
        #expect(abs(harness.list.tableWidth - harness.list.clipWidth - 10) < 1)
        // All of it and 100 pt more: the columns fit, and Name has the 100 pt.
        for growth in [100, 300] as [CGFloat] {
            resize(900 + overflow + growth)
            #expect(abs(harness.liveWidth(.name) - (500 + growth)) < 1, "\(growth): \(harness.list.columnsDescription)")
            #expect(harness.columnsFillTheClip && harness.tableFillsTheClip, "\(growth)")
        }
        resize(900)
        #expect(harness.liveWidth(.name) == 500)
        #expect(abs(harness.list.tableWidth - harness.list.clipWidth - overflow) < 1)
        resize(800)
        #expect(harness.liveWidth(.name) == 400)
        resize(900 + overflow + 50)
        #expect(abs(harness.liveWidth(.name) - 550) < 1, "\(harness.list.columnsDescription)")
        #expect(!harness.list.nameFills)
        #expect(harness.recordedNothing)
    }

    /// Another column's divider dragged (here, or in another window on the folder) leaves a
    /// Name that followed the window where it is, and Name goes on following the window from
    /// where its width was applied [review round 3: `colwidth kind +10` took Name from 646 back
    /// to the folder's 146]. Name 200 leaves a gap at 900 pt; Name 500 overflows.
    @Test func otherColumnDraggedLeavesAFollowedNameWhereItIs() throws {
        for (stored, resized, followed, drag) in [(200, 1100, 400, 10), (500, 700, 300, -10)]
            as [(Double, CGFloat, CGFloat, CGFloat)]
        {
            var record = FolderViewOverrides()
            record.setColumn(.name, width: stored)
            let harness = ListHarness(width: 900, overrides: record)
            let other = ListHarness(width: resized, overrides: record)
            defer {
                harness.close()
                other.close()
            }
            harness.window.setContentSize(NSSize(width: resized, height: 400))
            harness.layOut()
            #expect(harness.liveWidth(.name) == followed)
            harness.list.simulateDividerDrag(.kind, by: drag)
            harness.layOut()
            #expect(harness.widths == [[.kind: Double(115 + drag)]])
            #expect(harness.liveWidth(.name) == followed, "\(stored): \(harness.list.columnsDescription)")
            #expect(harness.liveWidth(.kind) == 115 + drag)
            harness.window.setContentSize(NSSize(width: 900, height: 400))
            harness.layOut()
            #expect(harness.liveWidth(.name) == CGFloat(stored), "\(stored): \(harness.list.columnsDescription)")

            // The other window, opened at the larger size, gets the change through the store.
            other.window.setContentSize(NSSize(width: 900, height: 400))
            other.layOut()
            let otherName = other.liveWidth(.name)
            other.overrides = harness.overrides
            other.apply()
            other.layOut()
            #expect(other.liveWidth(.name) == otherName, "\(stored): \(other.list.columnsDescription)")
            #expect(other.liveWidth(.kind) == 115 + drag)
            #expect(other.recordedNothing)
        }
    }

    /// The same without AppKit's autoresizing, as in the app's windows where the table is wider
    /// than the clip view: AppKit then changes nothing, and the table stayed wider than the
    /// clip at every smaller size (`check/namedrag.out`). A table narrower than the list
    /// follows the same way.
    @Test func draggedNameFollowsTheWindowWithoutAppKitsAutoresizing() throws {
        for (stored, steps) in [
            (500, [(800, 400), (600, 200), (900, 500)]), (200, [(800, 100), (1100, 400), (700, 80), (900, 200)]),
        ] as [(Double, [(CGFloat, CGFloat)])] {
            var record = FolderViewOverrides()
            record.setColumn(.name, width: stored)
            let harness = ListHarness(width: 900, overrides: record)
            defer { harness.close() }
            harness.list.outlineView.columnAutoresizingStyle = .noColumnAutoresizing
            for (width, name) in steps {
                harness.window.setContentSize(NSSize(width: width, height: 400))
                harness.layOut()
                #expect(harness.liveWidth(.name) == name, "\(stored) at \(width): \(harness.list.columnsDescription)")
            }
            #expect(harness.recordedNothing)
        }
    }

    /// A scroller shown when the rows arrive is not a resize: the folder shows its own Name
    /// width as is, whether or not its rows need a scroller, so it reopens as it was left.
    @Test func draggedNameStaysAsIsWhenAScrollerAppears() async throws {
        let folder = try scratch.makeFolder("Many")
        for index in 0..<60 { try scratch.makeFile("Many/file\(index).txt", bytes: 1) }
        var record = FolderViewOverrides()
        record.setColumn(.name, width: 250)
        let harness = ListHarness(width: 900, overrides: record)
        defer { harness.close() }
        let scrollView = try #require(harness.list.view as? NSScrollView)
        scrollView.scrollerStyle = .legacy
        harness.applyAll()
        harness.layOut()
        let emptyClip = harness.list.clipWidth
        harness.show(try await nodes(folder))
        #expect(harness.list.clipWidth < emptyClip)  // the vertical scroller takes room
        #expect(harness.liveWidth(.name) == 250)
        #expect(harness.recordedNothing)
    }

    /// A Name width dragged after a resize is the folder's at that window size, also when it is
    /// the width the folder already had (nothing changes, so nothing comes back to the list):
    /// later resizes change Name from there, never from where the folder's width was applied.
    @Test func draggedNameFollowsTheWindowFromWhereItWasDragged() throws {
        // Dragged back to the folder's own width, then to a new one.
        for (drag, chosen) in [(200, 500), (100, 400)] as [(CGFloat, CGFloat)] {
            var record = FolderViewOverrides()
            record.setColumn(.name, width: 500)
            let harness = ListHarness(width: 900, overrides: record)
            defer { harness.close() }
            harness.window.setContentSize(NSSize(width: 700, height: 400))
            harness.layOut()
            #expect(harness.liveWidth(.name) == 300)
            harness.list.simulateDividerDrag(.name, by: drag)
            harness.layOut()
            #expect(harness.widths == [[.name: Double(chosen)]])
            #expect(harness.liveWidth(.name) == chosen, "\(chosen): \(harness.list.columnsDescription)")
            // The table is wider than the list: a wider window takes that up first.
            let overflow = harness.list.tableWidth - harness.list.clipWidth
            #expect(overflow > 20)
            for (width, name) in [
                (690, chosen - 10), (500, chosen - 200), (700, chosen), (710, chosen), (700 + overflow + 50, chosen + 50),
                (700, chosen),
            ] as [(CGFloat, CGFloat)] {
                harness.window.setContentSize(NSSize(width: width, height: 400))
                harness.layOut()
                #expect(abs(harness.liveWidth(.name) - name) < 1, "\(chosen) at \(width): \(harness.list.columnsDescription)")
            }
            #expect(harness.widths.count == 1)
        }
    }

    /// The window resized while the mouse is down on a divider (the tracking loop runs main-queue
    /// work: a display change, another app resizing the window), released without moving: no
    /// width is recorded, nothing comes back to lay the columns out again, and no layout pass
    /// follows the window either. A Name width of the folder's own follows the window once the
    /// mouse is released [fatfix round 1: without it Name stayed at 200, the branch having
    /// survived as a mutant; a sort click lays the columns out by itself].
    @Test func windowResizedDuringADividerPressIsFollowedAfterIt() throws {
        var record = FolderViewOverrides()
        record.setColumn(.name, width: 200)
        let harness = ListHarness(width: 900, overrides: record)
        defer { harness.close() }
        #expect(harness.liveWidth(.name) == 200)
        harness.list.onHeaderTrackingBegan = {
            harness.window.setContentSize(NSSize(width: 1100, height: 400))
            harness.layOut()
        }
        harness.list.simulateDividerDrag(.kind, by: 0)
        harness.list.onHeaderTrackingBegan = nil
        harness.layOut()
        #expect(harness.liveWidth(.name) == 400, "\(harness.list.columnsDescription)")
        #expect(harness.liveWidth(.kind) == 115)
        #expect(harness.recordedNothing)
    }

    @Test func changeArrivingDuringHeaderTrackingWaitsForTheMouse() throws {
        let harness = ListHarness()
        defer { harness.close() }
        var widthDuringTracking: CGFloat = -1
        // A header click sorts; meanwhile another window's change arrives.
        harness.list.onSortChange = { _, _ in
            var other = harness.overrides
            other.setColumn(.kind, width: 200)
            harness.overrides = other
            harness.apply()
            widthDuringTracking = harness.liveWidth(.kind)
        }
        let kindIndex = harness.list.outlineView.column(withIdentifier: ListColumn.kind.identifier)
        let x = harness.list.outlineView.headerView?.headerRect(ofColumn: kindIndex).midX ?? 0
        let header = try #require(harness.list.outlineView.headerView)
        let point = header.convert(NSPoint(x: x, y: header.bounds.midY), to: nil)
        let up = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        let down = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: harness.window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        NSApp.postEvent(up, atStart: false)
        header.mouseDown(with: down)
        #expect(widthDuringTracking == 115)
        #expect(harness.liveWidth(.kind) == 200)
        #expect(harness.tableFillsTheClip)
    }

    /// Name keeps filling when the clip view's width changes on its own: a vertical scroller
    /// that takes room (legacy scrollers) once the rows arrive, the window shrinking or growing
    /// after Name was fitted in code. In the first window of a launch, AppKit's first-column
    /// autoresizing stops following the clip once the scroller style is known, and the table
    /// stayed wider than the clip, with a horizontal scroller [measured in the app, whose window
    /// is ordered in offscreen; a test window never is, and AppKit keeps resizing it]. Here it is
    /// turned off, as it then is in effect: Name must follow without it.
    @Test func nameKeepsFillingWithoutAppKitsAutoresizing() async throws {
        let folder = try scratch.makeFolder("Many")
        for index in 0..<60 { try scratch.makeFile("Many/file\(index).txt", bytes: 1) }
        let harness = ListHarness()
        defer { harness.close() }
        let scrollView = try #require(harness.list.view as? NSScrollView)
        scrollView.scrollerStyle = .legacy
        harness.list.outlineView.columnAutoresizingStyle = .noColumnAutoresizing
        harness.applyAll()
        harness.layOut()
        #expect(harness.tableFillsTheClip && harness.columnsFillTheClip)
        let emptyClip = harness.list.clipWidth

        harness.show(try await nodes(folder))
        #expect(harness.list.clipWidth < emptyClip)  // the vertical scroller takes room
        #expect(harness.tableFillsTheClip, "table \(harness.list.tableWidth), clip \(harness.list.clipWidth)")
        #expect(harness.columnsFillTheClip)
        for width in [800, 700, 1000, 760] as [CGFloat] {
            harness.window.setContentSize(NSSize(width: width, height: 400))
            harness.layOut()
            #expect(harness.tableFillsTheClip, "\(width): table \(harness.list.tableWidth), clip \(harness.list.clipWidth)")
            #expect(harness.columnsFillTheClip, "\(width): \(harness.list.columnsDescription)")
        }
        #expect(harness.list.nameFills)
        #expect(harness.recordedNothing)
    }

    /// AppKit keeps cells for rows next to the visible ones (responsive scrolling) and does not
    /// ask for them again when they scroll in. A display change formats every cell that exists,
    /// not only those on screen.
    @Test func displayChangesReachCellsOutsideTheVisibleRows() async throws {
        let folder = try scratch.makeFolder("Today")
        for index in 0..<60 { try scratch.makeFile(String(format: "Today/f%02d.txt", index), bytes: 1) }
        let harness = ListHarness()
        defer { harness.close() }
        harness.show(try await nodes(folder))
        let outline = harness.list.outlineView
        let visible = harness.list.visibleRowRange
        let row = 50
        #expect(!visible.contains(row), "\(visible)")
        let node = try #require(outline.item(atRow: row) as? FileNode)
        let column = outline.column(withIdentifier: ListColumn.dateModified.identifier)
        // A cell made for a row off screen, as AppKit makes them ahead of scrolling.
        let cell = try #require(outline.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView)
        let relative = cell.textField?.stringValue

        var record = harness.overrides
        record.useRelativeDates = false
        harness.overrides = record
        harness.apply()
        let absolute = harness.list.dateText(node.entry.modified, column: .dateModified)
        #expect(relative != absolute)
        let shown = outline.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView
        #expect((shown ?? cell).textField?.stringValue == absolute)
    }

    // MARK: Rows

    @Test func rowHeightFollowsTextAndIconSize() throws {
        let expected16: [Int: CGFloat] = [10: 22, 11: 22, 12: 22, 13: 22, 14: 23, 15: 25, 16: 25]
        let harness = ListHarness()
        defer { harness.close() }
        for (text, height) in expected16 {
            #expect(ListAppearance.rowHeight(textSize: text, iconSize: 16) == height)
            #expect(ListAppearance.rowHeight(textSize: text, iconSize: 32) == 38)
            var record = FolderViewOverrides()
            record.textSize = text
            record.iconSize = 32
            harness.overrides = record
            harness.apply()
            #expect(harness.list.outlineView.rowHeight == 38)
            record.iconSize = 16
            harness.overrides = record
            harness.apply()
            #expect(harness.list.outlineView.rowHeight == height)
        }
        #expect(harness.recordedNothing)
    }

    @Test func datesFitTheColumnAtTheirFormat() async throws {
        let folder = try scratch.makeFolder("D")
        let file = folder.appendingPathComponent("f.txt")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        // The widest sample: the day and time the tiers are measured with.
        let sample = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 28, hour: 23, minute: 58)))
        try FileManager.default.setAttributes([.modificationDate: sample], ofItemAtPath: file.path)
        let harness = ListHarness()
        defer { harness.close() }
        harness.show(try await nodes(folder))
        let column = harness.list.outlineView.column(withIdentifier: ListColumn.dateModified.identifier)
        for width in [100, 130, 160, 181, 200, 240] as [CGFloat] {
            harness.list.setWidthInCode(.dateModified, width)
            harness.layOut()
            let cell = harness.list.outlineView.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTableCellView
            let field = try #require(cell?.textField)
            harness.list.outlineView.layoutSubtreeIfNeeded()
            #expect(field.intrinsicContentSize.width <= field.frame.width + 0.5, "\(width): \(field.stringValue)")
        }
    }

    @Test func dayChangeReformatsVisibleDatesWithoutAReload() async throws {
        let folder = try scratch.makeFolder("E")
        FileManager.default.createFile(atPath: folder.path + "/today.txt", contents: Data())
        let harness = ListHarness()
        defer { harness.close() }
        harness.show(try await nodes(folder))
        let before = harness.list.dateCellRefreshes
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        try await Task.sleep(for: .milliseconds(20))
        #expect(harness.list.dateCellRefreshes == before + 1)
        #expect(harness.recordedNothing)
    }

    /// A picture shows its preview; a text file keeps its type icon, because its thumbnail is a
    /// blank page at list sizes (`IconPreview`), and so does a text file without an extension,
    /// which Quick Look draws by its content type; a folder keeps its icon.
    @Test func filesShowTheirPreviewFoldersKeepTheirIcon() async throws {
        let folder = try scratch.makeFolder("P")
        try Self.writePNG(width: 600, height: 400, to: folder.appendingPathComponent("a.png"))
        try Data("some text to preview\n".utf8).write(to: folder.appendingPathComponent("b.txt"))
        try Data("Permission is hereby granted\n".utf8).write(to: folder.appendingPathComponent("LICENSE"))
        try scratch.makeFolder("P/sub")
        let harness = ListHarness()
        defer { harness.close() }
        harness.show(try await nodes(folder))
        _ = harness.list.describeRows(4)
        let deadline = Date().addingTimeInterval(10)
        while harness.list.pendingPreviewLoads > 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let rows = harness.list.describeRows(4)
        func row(_ name: String) -> String? { rows.first { $0.hasPrefix(name + " ") } }
        #expect(rows.count == 4, "\(rows)")
        #expect(row("a.png")?.hasPrefix("a.png {preview} |") == true, "\(rows)")
        #expect(row("b.txt")?.hasPrefix("b.txt |") == true, "\(rows)")
        #expect(row("LICENSE")?.hasPrefix("LICENSE |") == true, "\(rows)")
        #expect(row("sub")?.hasPrefix("sub |") == true, "\(rows)")
        var record = harness.overrides
        record.showIconPreview = false
        harness.overrides = record
        harness.apply()
        #expect(!harness.list.describeRows(4).contains { $0.contains("{preview}") })
    }

    /// Scripts' `rows`: rows below the visible ones get their cells only when described, and
    /// their previews start then. They are made first and their previews waited for, so every
    /// picture is described with its preview, on screen or not (WP2 safety fixes).
    @Test func rowsOffScreenAreDescribedWithTheirPreview() async throws {
        let folder = try scratch.makeFolder("P")
        let count = 30
        for index in 0..<count {
            let name = String(format: "pic%02d.png", index)
            try Self.writePNG(width: 60, height: 40, to: folder.appendingPathComponent(name))
        }
        let harness = ListHarness()
        defer { harness.close() }
        harness.show(try await nodes(folder))
        let outline = harness.list.outlineView
        let onScreen = outline.rows(in: outline.visibleRect)
        // The window shows only some of the rows: the others have no cell yet.
        #expect(onScreen.location == 0 && onScreen.length > 0 && onScreen.length < count, "\(onScreen)")
        let rows = await harness.list.describeRowsOncePreviewsAreIn(count, timeout: 20)
        #expect(rows.count == count)
        let missing = rows.filter { !$0.contains("{preview}") }
        #expect(missing.isEmpty, "\(missing)")
        #expect(harness.list.pendingPreviewLoads == 0)
    }

    /// The minimum sizes Apple's own thumbnail extensions declare: text, source code and fonts
    /// keep their icon at both list sizes, web pages and Office documents at 16 pt only, and
    /// pictures, movies and PDFs always show their preview. A type two extensions could take
    /// goes to the one that names it.
    @Test func iconPreviewsFollowTheirThumbnailersMinimumSize() {
        func legible(_ name: String, _ size: CGFloat) -> Bool {
            IconPreview.isLegible(URL(fileURLWithPath: "/x/\(name)"), atPointSize: size)
        }
        for name in ["a.txt", "a.swift", "a.md", "a.json", "a.xml", "a.plist", "a.rtf", "a.sh", "a.ttf", "a.log"] {
            #expect(!legible(name, 16), "\(name)")
            #expect(!legible(name, 32), "\(name)")
            #expect(legible(name, 64), "\(name)")
        }
        for name in ["a.html", "a.xhtml", "a.docx", "a.xlsx", "a.csv", "a.vcf", "a.ics"] {
            #expect(!legible(name, 16), "\(name)")
            #expect(legible(name, 32), "\(name)")
        }
        for name in ["a.png", "a.jpg", "a.heic", "a.svg", "a.icns", "a.mov", "a.pdf", "a.zip", "a.yaml", "noextension"] {
            #expect(legible(name, 16), "\(name)")
        }
    }

    /// Quick Look picks the thumbnailer by the content type Launch Services gives the file, not
    /// by its extension: LICENSE, README and COPYING are plain text and Makefile is Make source,
    /// so the text thumbnailer draws them, blank at list sizes, and they keep their type icon.
    /// A name Launch Services does not know stays generic data, and a type that could not be
    /// read falls back to the extension.
    @Test func iconPreviewsFollowTheFilesContentType() throws {
        let folder = try scratch.makeFolder("T")
        func entry(_ name: String) throws -> FileEntry {
            let url = folder.appendingPathComponent(name)
            try Data("text\n".utf8).write(to: url)
            return FileEntry(url: url, values: try url.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        }
        for name in ["LICENSE", "README", "COPYING", "Makefile"] {
            let file = try entry(name)
            #expect(file.contentType?.conforms(to: .plainText) == true, "\(name): \(String(describing: file.contentType))")
            #expect(!IconPreview.isLegible(file, atPointSize: 16), "\(name)")
            #expect(!IconPreview.isLegible(file, atPointSize: 32), "\(name)")
            #expect(IconPreview.isLegible(file, atPointSize: 64), "\(name)")
        }
        let data = try entry("notes")
        #expect(data.contentType == .data)
        #expect(IconPreview.isLegible(data, atPointSize: 16))
        let picture = try entry("a.png")
        #expect(IconPreview.isLegible(picture, atPointSize: 16))
        let unread = FileEntry(url: folder.appendingPathComponent("a.swift"), values: nil)
        #expect(unread.contentType == nil)
        #expect(!IconPreview.isLegible(unread, atPointSize: 32))
    }

    /// The list asks for thumbnails drawn as icons, kept apart from the plain thumbnails the
    /// thumbnails layout and the preview pane show: a 3:2 picture comes back square, in a frame.
    @Test func iconModeThumbnailsHaveTheirOwnCacheEntry() async throws {
        let url = scratch.root.appendingPathComponent("wide.png")
        try Self.writePNG(width: 600, height: 400, to: url)
        let entry = FileEntry(url: url, values: try url.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let cache = ThumbnailCache()
        let icon = try #require(await cache.thumbnail(for: entry, pointSize: 16, scale: 2, iconMode: true))
        #expect(cache.cachedThumbnail(for: entry, pointSize: 16, scale: 2, iconMode: true) != nil)
        #expect(cache.cachedThumbnail(for: entry, pointSize: 16, scale: 2) == nil)
        let plain = try #require(await cache.thumbnail(for: entry, pointSize: 16, scale: 2))
        #expect(icon.size.width == icon.size.height, "\(icon.size)")
        #expect(plain.size.width > plain.size.height, "\(plain.size)")
    }

    private static func writePNG(width: CGFloat, height: CGFloat, to url: URL) throws {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])).write(to: url)
    }

    // MARK: Formats

    @Test func dateFormatterTiersAndEmptyValues() throws {
        let calendar = Calendar.current
        let todayAt947 = try #require(calendar.date(bySettingHour: 9, minute: 47, second: 0, of: Date()))
        let yesterdayAt947 = try #require(calendar.date(byAdding: .day, value: -1, to: todayAt947))
        let fixed = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 9, minute: 47)))

        let french = DateColumnFormatter(locale: Locale(identifier: "fr_FR"))
        #expect(french.string(from: todayAt947, tier: .mediumDateShortTime) == "aujourd’hui à 09:47")
        #expect(french.string(from: todayAt947, tier: .longDateShortTime) == "aujourd’hui à 09:47")
        #expect(french.string(from: yesterdayAt947, tier: .mediumDateShortTime) == "hier à 09:47")
        #expect(french.string(from: todayAt947, tier: .shortDateShortTime) == "aujourd’hui 09:47")
        #expect(french.string(from: todayAt947, tier: .shortDate) == "09:47")
        #expect(!DateColumnFormatter.capitalizesRelativeDays)
        french.useRelativeDates = false
        #expect(french.string(from: fixed, tier: .longDateShortTime) == "5 décembre 2026 à 09:47")
        #expect(french.string(from: fixed, tier: .mediumDateShortTime) == "5 déc. 2026 à 09:47")
        #expect(french.string(from: fixed, tier: .shortDateShortTime) == "05/12/2026 09:47")
        #expect(french.string(from: fixed, tier: .shortDate) == "05/12/2026")

        // The system separates "AM" with a narrow no-break space (U+202F).
        let english = DateColumnFormatter(locale: Locale(identifier: "en_US"))
        #expect(english.string(from: todayAt947, tier: .mediumDateShortTime) == "Today at 9:47\u{202F}AM")
        #expect(english.string(from: yesterdayAt947, tier: .mediumDateShortTime) == "Yesterday at 9:47\u{202F}AM")
        #expect(english.string(from: todayAt947, tier: .shortDate) == "9:47\u{202F}AM")
        english.useRelativeDates = false
        #expect(english.string(from: fixed, tier: .mediumDateShortTime) == "Dec 5, 2026 at 9:47\u{202F}AM")

        let zeroHFS = Date(timeIntervalSince1970: -2_082_844_800)
        for formatter in [french, english] {
            for tier in DateColumnFormatter.Tier.allCases {
                #expect(formatter.string(from: nil, tier: tier) == "--")
                #expect(formatter.string(from: .distantPast, tier: tier) == "--")
                #expect(formatter.string(from: .distantFuture, tier: tier) == "--")
                #expect(formatter.string(from: zeroHFS, tier: tier) == "--")
                #expect(formatter.string(from: zeroHFS.addingTimeInterval(-86_400), tier: tier) == "--")
                #expect(formatter.string(from: zeroHFS.addingTimeInterval(86_400), tier: tier) != "--")
            }
        }

        // The longest format whose widest sample fits: French's long one at Finder's 181 points.
        let font = NSFont.systemFont(ofSize: 13)
        #expect(french.tier(fitting: 181, font: font) == .longDateShortTime)
        #expect(english.tier(fitting: 181, font: font) == .mediumDateShortTime)
        #expect(french.tier(fitting: 125, font: font) == .shortDateShortTime)
        #expect(french.tier(fitting: 60, font: font) == .shortDate)
    }

    @Test func sizeFormatterMatchesFinder() {
        let french = Bundle.main.preferredLocalizations.first == "fr"
        let separator = Locale.current.decimalSeparator ?? "."
        #expect(FileSizeText.string(0) == (french ? "Zéro octet" : "Zero bytes"))
        #expect(FileSizeText.string(1) == (french ? "1 octet" : "1 byte"))
        #expect(FileSizeText.string(4096) == (french ? "4 ko" : "4 KB"))
        #expect(FileSizeText.string(95_300_000) == (french ? "95,3 Mo" : "95\(separator)3 MB"))
    }
}

/// The column actions of a browser window: what they record for the folder.
@Suite("List column actions", .serialized)
struct ListColumnActionTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func window() throws -> (BrowserWindowController, FolderSettingsStore) {
        let store = try FolderSettingsStore(databaseURL: nil)
        return (BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true), store)
    }

    private func waitUntilIdle(_ controller: BrowserWindowController) async throws {
        let deadline = Date().addingTimeInterval(10)
        try await Task.sleep(for: .milliseconds(20))
        while controller.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func stored(_ store: FolderSettingsStore, _ folder: FolderIdentity) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(store.overrides(for: folder)), as: UTF8.self)
    }

    /// Three files whose creation dates run opposite to their names.
    private func makeFilesCreatedInReverse(_ folder: URL) throws {
        let now = Date()
        for (offset, name) in ["a.txt", "b.txt", "c.txt"].enumerated() {
            let path = folder.appendingPathComponent(name).path
            FileManager.default.createFile(atPath: path, contents: Data())
            try FileManager.default.setAttributes(
                [.creationDate: now.addingTimeInterval(Double(offset) * -86_400)], ofItemAtPath: path)
        }
    }

    @Test func hidingTheSortColumnSortsByName() async throws {
        let folder = try scratch.makeFolder("A")
        let (controller, store) = try window()
        defer { controller.close() }
        #expect(controller.navigate(to: folder))
        let identity = try scratch.identity("A")
        controller.fileArea.list.simulateHeaderClick(.kind, ascending: false)
        #expect(store.overrides(for: identity).sortKey == .kind)
        controller.userSetColumns([(.kind, false)])
        #expect(try stored(store, identity) == #"{"columns":{"kind":{"visible":false}},"sortAscending":true,"sortKey":"name"}"#)
        #expect(controller.fileArea.settings.sortKey == .name)
        // Hiding another column leaves the sort alone.
        controller.userSetColumns([(.size, false)])
        #expect(store.overrides(for: identity).sortKey == .name)
        #expect(store.storedFolderCount == 1)
    }

    @Test func listSortByShowsAHiddenColumn() async throws {
        let folder = try scratch.makeFolder("A")
        try makeFilesCreatedInReverse(folder)
        let (controller, store) = try window()
        defer { controller.close() }
        #expect(controller.navigate(to: folder))
        try await waitUntilIdle(controller)
        controller.userChoseSortBy(.dateCreated)
        try await waitUntilIdle(controller)
        let identity = try scratch.identity("A")
        #expect(
            try stored(store, identity)
                == #"{"columns":{"dateCreated":{"visible":true}},"sortAscending":false,"sortKey":"dateCreated"}"#)
        #expect(controller.fileArea.list.sortArrowColumn == .dateCreated)
        #expect(controller.fileArea.displayedNodes.map(\.name) == ["a.txt", "b.txt", "c.txt"])
        // Choosing the current key keeps its direction.
        controller.fileArea.list.simulateHeaderClick(.dateCreated, ascending: true)
        controller.userChoseSortBy(.dateCreated)
        #expect(controller.fileArea.settings.sortAscending)
    }

    @Test func thumbnailsSortByRecordsOnlyTheSort() async throws {
        let folder = try scratch.makeFolder("A")
        try makeFilesCreatedInReverse(folder)
        let (controller, store) = try window()
        defer { controller.close() }
        #expect(controller.navigate(to: folder))
        let identity = try scratch.identity("A")
        controller.userChoseLayout(.thumbnails)
        controller.userChoseSortBy(.dateCreated)
        #expect(
            try stored(store, identity) == #"{"layout":"thumbnails","sortAscending":false,"sortKey":"dateCreated"}"#)
        controller.userChoseLayout(.list)
        try await waitUntilIdle(controller)
        #expect(store.overrides(for: identity).columns.isEmpty)
        #expect(controller.fileArea.settings.column(.dateCreated)?.isVisible == false)
        #expect(controller.fileArea.list.width(of: .dateCreated) != nil)
        #expect(controller.fileArea.list.sortArrowColumn == nil)
        #expect(controller.fileArea.displayedNodes.map(\.name) == ["a.txt", "b.txt", "c.txt"])
    }

    @Test func columnOrderIsRecordedOnlyWhenItChanges() async throws {
        let folder = try scratch.makeFolder("A")
        let (controller, store) = try window()
        defer { controller.close() }
        #expect(controller.navigate(to: folder))
        let identity = try scratch.identity("A")
        let builtIn = ListColumn.builtInOrder.map(\.rawValue)
        controller.fileArea(controller.fileArea, userReorderedColumns: builtIn)
        #expect(store.storedFolderCount == 0)
        var moved = builtIn
        moved.swapAt(1, 3)
        controller.fileArea(controller.fileArea, userReorderedColumns: moved)
        #expect(store.overrides(for: identity).columnOrder == moved)
        #expect(controller.fileArea.list.outlineView.tableColumns.map(\.identifier.rawValue) == moved)
    }

    // MARK: Another folder shown while the mouse is down in the header

    /// A window on A, and B next to it.
    private func windowOnA() async throws -> (BrowserWindowController, FolderSettingsStore, URL) {
        let a = try scratch.makeFolder("A")
        let b = try scratch.makeFolder("B")
        let (controller, store) = try window()
        #expect(controller.navigate(to: a))
        try await waitUntilIdle(controller)
        return (controller, store, b)
    }

    /// The shown folder is deleted, replaced or moved to the Trash while the user drags a
    /// divider: its watcher's event runs during AppKit's tracking loop and the window shows
    /// another folder. The width is recorded for no folder, and the new folder shows its own.
    @Test func folderChangeDuringADividerDragRecordsNothing() async throws {
        let (controller, store, b) = try await windowOnA()
        defer { controller.close() }
        let list = controller.fileArea.list
        @MainActor final class Probe {
            let controller: BrowserWindowController
            let folder: URL
            var navigated = false
            init(_ controller: BrowserWindowController, _ folder: URL) {
                self.controller = controller
                self.folder = folder
            }
        }
        let probe = Probe(controller, b)
        // After the first step of the drag: a width the user gave A is pending.
        let observer = NotificationCenter.default.addObserver(
            forName: NSOutlineView.columnDidResizeNotification, object: list.outlineView, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard probe.controller.fileArea.list.isTrackingHeader, !probe.navigated else { return }
                probe.navigated = true
                probe.controller.navigate(to: probe.folder)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        list.simulateDividerDrag(.size, by: 60)
        #expect(probe.navigated)
        #expect(controller.folder == (try scratch.identity("B")))
        #expect(store.storedFolderCount == 0)
        #expect(list.width(of: .size) == 97)
    }

    @Test func folderChangeAsADividerDragBeginsRecordsNothing() async throws {
        let (controller, store, b) = try await windowOnA()
        defer { controller.close() }
        let list = controller.fileArea.list
        list.onHeaderTrackingBegan = { controller.navigate(to: b) }
        list.simulateDividerDrag(.size, by: 60)
        list.onHeaderTrackingBegan = nil
        #expect(controller.folder == (try scratch.identity("B")))
        #expect(store.storedFolderCount == 0)
        #expect(list.width(of: .size) == 97)
    }

    @Test func folderChangeDuringAHeaderClickRecordsNoSort() async throws {
        let (controller, store, b) = try await windowOnA()
        defer { controller.close() }
        let list = controller.fileArea.list
        list.onHeaderTrackingBegan = { controller.navigate(to: b) }
        list.simulateHeaderMouseClick(.kind)
        list.onHeaderTrackingBegan = nil
        #expect(controller.folder == (try scratch.identity("B")))
        #expect(store.storedFolderCount == 0)
        #expect(controller.fileArea.settings.sortKey == .name)
        #expect(list.sortArrowColumn == .name)
        #expect(list.outlineView.sortDescriptors.first?.key == SortKey.name.rawValue)
        // The same click with nothing in between sorts the folder shown.
        list.simulateHeaderMouseClick(.kind)
        #expect(store.overrides(for: try scratch.identity("B")).sortKey == .kind)
    }

    @Test func folderChangeDuringAHeaderDragRecordsNoOrder() async throws {
        let (controller, store, b) = try await windowOnA()
        defer { controller.close() }
        let list = controller.fileArea.list
        list.onHeaderTrackingBegan = { controller.navigate(to: b) }
        list.simulateHeaderDrag(.kind, to: 1)
        list.onHeaderTrackingBegan = nil
        #expect(controller.folder == (try scratch.identity("B")))
        #expect(store.storedFolderCount == 0)
        #expect(list.outlineView.tableColumns.map(\.identifier.rawValue) == ListColumn.builtInOrder.map(\.rawValue))
    }
}
