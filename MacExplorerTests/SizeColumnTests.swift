import AppKit
import Foundation
import Testing

@testable import MacExplorer

@Suite("Size column & FileArea integration")
@MainActor
struct SizeColumnTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func makeArea(service: FolderSizeService) -> (window: NSWindow, area: FileAreaViewController) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let area = FileAreaViewController()
        area.countsWindowAsSeen = true
        area.sizeResortTiming = FileAreaViewController.SizeResortTiming(
            firstWait: .milliseconds(150), between: .milliseconds(80), retry: .milliseconds(40))
        area.list.scrollQuietPeriod = .milliseconds(80)
        area.list.selectionQuietPeriod = .milliseconds(80)
        area.list.pressedMouseButtons = { 0 }
        area.sizes = service
        let view = area.view
        view.frame = window.contentView?.bounds ?? .zero
        view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(view)
        window.contentView?.layoutSubtreeIfNeeded()
        return (window, area)
    }

    private func settings(
        calculateAllSizes: Bool, sortKey: SortKey = .name, ascending: Bool = true, layout: FolderLayout = .list
    ) -> FolderViewSettings {
        var overrides = FolderViewOverrides()
        overrides.calculateAllSizes = calculateAllSizes
        overrides.sortKey = sortKey
        overrides.sortAscending = ascending
        overrides.layout = layout
        return FolderViewSettings(overrides)
    }

    @Test func sizingRulesMatchDesign() throws {
        try scratch.makeFolder("dir")
        try scratch.makeFile("file.txt", bytes: 10)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.url("link").path, withDestinationPath: scratch.url("dir").path)

        let dirEntry = FileEntry(url: scratch.url("dir"), values: try? scratch.url("dir").resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let fileEntry = FileEntry(url: scratch.url("file.txt"), values: try? scratch.url("file.txt").resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let linkEntry = FileEntry(url: scratch.url("link"), values: try? scratch.url("link").resourceValues(forKeys: Set(FileEntry.resourceKeys)))

        #expect(FileAreaViewController.sizing(of: dirEntry, layout: .list, calculateAllSizes: false, onLocalVolume: true) == nil)
        #expect(FileAreaViewController.sizing(of: dirEntry, layout: .list, calculateAllSizes: true, onLocalVolume: true) == .walk)
        #expect(FileAreaViewController.sizing(of: dirEntry, layout: .thumbnails, calculateAllSizes: true, onLocalVolume: true) == nil)
        #expect(FileAreaViewController.sizing(of: fileEntry, layout: .list, calculateAllSizes: true, onLocalVolume: true) == nil)
        #expect(FileAreaViewController.sizing(of: linkEntry, layout: .list, calculateAllSizes: true, onLocalVolume: true) == nil)
    }

    @Test func listShowsAndSortsByComputedFolderSizes() async throws {
        try scratch.makeFolder("root/small")
        try scratch.makeFile("root/small/a.bin", bytes: 100)
        try scratch.makeFolder("root/large")
        try scratch.makeFile("root/large/b.bin", bytes: 50_000)

        let locations = ProtectedLocations(home: scratch.root.path + "/home")
        let service = FolderSizeService(locations: locations, grants: PrivacyGrants(locations: locations))
        let (window, area) = makeArea(service: service)
        defer {
            area.stopSizing()
            window.close()
        }

        let rootID = try scratch.identity("root")
        area.show(folder: rootID, settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false), selecting: [])

        #expect(await eventually(within: 5) {
            !area.isBusy && !service.hasPendingWork && !area.hasPendingSizeResort
                && area.displayedNodes.map(\.name) == ["large", "small"]
        })

        let largeNode = try #require(area.node(named: "large"))
        let cell = area.list.content(for: .size, of: largeNode)
        #expect(cell.text == FileSizeText.string(50_000))
    }

    /// Regression test: while an inline rename session is active in a size-sorted list,
    /// `resortBySizeWhenDue` sleeps cleanly for `retry` instead of spinning at 0ms / 100% CPU.
    @Test func inlineRenameDefersSizeResortWithoutSpinLoop() async throws {
        try scratch.makeFolder("root/alpha")
        try scratch.makeFile("root/alpha/a.bin", bytes: 100)
        try scratch.makeFolder("root/beta")
        try scratch.makeFile("root/beta/b.bin", bytes: 20_000)

        let locations = ProtectedLocations(home: scratch.root.path + "/home")
        let service = FolderSizeService(locations: locations, grants: PrivacyGrants(locations: locations))
        let (window, area) = makeArea(service: service)
        defer {
            area.stopSizing()
            window.close()
        }

        let rootID = try scratch.identity("root")
        area.show(folder: rootID, settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false), selecting: [])
        #expect(await eventually(within: 5) { !area.isBusy && area.displayedNodes.count == 2 })

        let ops = FileOperations(clipboard: FileClipboard(pasteboard: NSPasteboard.withUniqueName()))
        let alpha = try #require(area.node(named: "alpha"))
        let started = area.beginInlineRename(for: alpha, operations: ops)
        #expect(started)
        #expect(area.isRenaming)

        let displaysBefore = area.displayCount
        // Trigger a size invalidation while renaming; displayCount must not spin!
        try scratch.makeFile("root/alpha/more.bin", bytes: 90_000)
        service.invalidateSubtree(at: scratch.url("root/alpha").path)
        try await Task.sleep(for: .milliseconds(200))
        #expect(area.displayCount - displaysBefore <= 1)

        area.endInlineRename(quietly: false)
        #expect(!area.isRenaming)
    }
}
