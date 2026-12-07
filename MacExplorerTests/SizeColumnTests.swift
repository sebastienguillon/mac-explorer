import AppKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// A file area sized by a test's size service, in an offscreen window (never ordered in), so
/// its list has rows on screen. The window counts as seen, as a scripted run's do; the user's
/// own mouse never counts (`pressedMouseButtons`), and the re-sort timings are shortened.
@MainActor
private final class SizedArea {
    let window: NSWindow
    let area = FileAreaViewController()
    var mouseButtons = 0

    init(_ harness: SizeHarness, height: CGFloat = 400) {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: height), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        area.countsWindowAsSeen = true
        area.sizeResortTiming = FileAreaViewController.SizeResortTiming(
            firstWait: .milliseconds(400), between: .milliseconds(150), retry: .milliseconds(50))
        area.list.scrollQuietPeriod = .milliseconds(150)
        area.list.selectionQuietPeriod = .milliseconds(150)
        area.list.pressedMouseButtons = { [unowned self] in self.mouseButtons }
        area.sizes = harness.service
        let view = area.view
        view.frame = window.contentView?.bounds ?? .zero
        view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(view)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func close() {
        area.stopSizing()
        window.close()
    }

    var names: [String] { area.displayedNodes.map(\.name) }

    func node(_ name: String) -> FileNode? { area.displayedNodes.first { $0.name == name } }

    /// The state the row's Size cell shows (nil: no such folder or package row).
    func state(_ name: String) -> SizeState? { area.sizedRowStates.first { $0.name == name }?.state }

    /// The Size cell's content, as the list formats it.
    func sizeCell(_ name: String) -> CellContent? { node(name).map { area.list.content(for: .size, of: $0) } }

    var clip: NSClipView { area.list.outlineView.enclosingScrollView!.contentView }

    /// The row's distance from the top of what the list shows.
    func offset(_ name: String) -> CGFloat? {
        guard let node = node(name), let row = area.list.row(of: node) else { return nil }
        return area.list.outlineView.rect(ofRow: row).minY - clip.bounds.minY
    }

    /// Until the listing is shown, no walk runs and no re-sort waits.
    func settle(_ harness: SizeHarness, seconds: Double = 10) async {
        let deadline = Date().addingTimeInterval(seconds)
        try? await Task.sleep(for: .milliseconds(30))
        while Date() < deadline {
            let idle =
                !area.isBusy && !area.list.hasPendingVisibleRowsReport && !area.hasPendingSizeResort
                && harness.service.runningWalkCount == 0 && harness.fake.running == 0
            if idle { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Until the folder's listing is displayed.
    func waitForListing(seconds: Double = 10) async {
        let deadline = Date().addingTimeInterval(seconds)
        while area.isLoading || area.displayCount == 0, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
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

@MainActor
private func identity(_ harness: SizeHarness, _ relative: String) throws -> FolderIdentity {
    try #require(FolderIdentity.resolve(URL(fileURLWithPath: harness.path(relative), isDirectory: true)))
}

/// A harness whose service starts every row's walk, whatever the Mac's power state (Low Power
/// Mode starts only the rows on screen).
@MainActor
private func harness() throws -> SizeHarness {
    let harness = try SizeHarness()
    harness.service.isEnergyConstrained = { false }
    return harness
}

/// The Size column (§4.8–§4.9, §6.2): which rows are sized, how observations follow the
/// listing, sorting by size while sizes arrive, and that none of it is a user's choice.
@Suite("Size column", .serialized)
@MainActor struct SizeColumnTests {
    // MARK: Which rows are sized

    @Test func calculateAllSizesOffShowsDashForFoldersButSizesLocalPackages() async throws {
        let h = try harness()
        try h.scratch.makeFolder("t/A/sub")
        try h.scratch.makeFolder("t/p.app/Contents")
        try h.scratch.makeFile("t/f.txt", bytes: 5)
        try FileManager.default.createSymbolicLink(atPath: h.path("t/link"), withDestinationPath: h.path("t/A"))
        let folder = h.path("t/A")
        let package = h.path("t/p.app")
        h.fake.respond { job in FakeWalker.completed(job.root == package ? 10 : 100) }
        let s = SizedArea(h)
        defer { s.close() }
        s.area.show(folder: try identity(h, "t"), settings: settings(calculateAllSizes: false), selecting: [])
        #expect(await eventually { s.state("p.app") == SizeHarness.ready(10) })
        await s.settle(h)
        #expect(h.fake.roots == [package])
        #expect(s.area.sizeObservationCount == 1)
        #expect(s.state("A") == .unknown)
        #expect(s.sizeCell("A") == .dash)
        #expect(s.sizeCell("p.app") == CellContent(FileSizeText.string(10)))
        #expect(s.sizeCell("f.txt") == CellContent(FileSizeText.string(5)))

        // On: the folder too. The symbolic link to it is never followed.
        s.area.apply(settings: settings(calculateAllSizes: true))
        #expect(await eventually { s.state("A") == SizeHarness.ready(100) })
        await s.settle(h)
        #expect(Set(h.fake.roots) == [package, folder])
        #expect(h.fake.roots.count == 2)
        #expect(s.state("link") == nil)
        #expect(s.sizeCell("A") == CellContent(FileSizeText.string(100)))
    }

    @Test func sortBySizeWithCalculateOffNeverWalks() async throws {
        let h = try harness()
        try h.scratch.makeFolder("t/C/deep")
        try h.scratch.makeFile("t/C/deep/big", bytes: 5000)
        try h.scratch.makeFolder("t/B")
        try h.scratch.makeFile("t/a.txt", bytes: 3)
        try h.scratch.makeFile("t/z.txt", bytes: 50)
        let s = SizedArea(h)
        defer { s.close() }
        s.area.show(
            folder: try identity(h, "t"), settings: settings(calculateAllSizes: false, sortKey: .size, ascending: false),
            selecting: [])
        await s.waitForListing()
        // Longer than the first re-sort's wait.
        try await Task.sleep(for: .milliseconds(600))
        await s.settle(h)
        #expect(h.fake.jobs.isEmpty)
        #expect(s.area.sizeObservationCount == 0)
        #expect(s.area.sizeResortCount == 0)
        // Files by size, then the folders, unknown, by name.
        #expect(s.names == ["z.txt", "a.txt", "B", "C"])
        #expect(s.sizeCell("C") == .dash)
    }

    @Test func thumbnailsNeverObserveSizes() async throws {
        let h = try harness()
        try h.scratch.makeFolder("t/A")
        try h.scratch.makeFolder("t/p.app/Contents")
        let s = SizedArea(h)
        defer { s.close() }
        s.area.show(
            folder: try identity(h, "t"),
            settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false, layout: .thumbnails),
            selecting: [])
        await s.waitForListing()
        try await Task.sleep(for: .milliseconds(300))
        await s.settle(h)
        #expect(s.names.count == 2)
        #expect(s.area.sizeObservationCount == 0)
        #expect(h.fake.jobs.isEmpty)

        // The list sizes them; back to the thumbnails, every observation ends at once.
        s.area.apply(settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false))
        #expect(await eventually { s.area.sizeObservationCount == 2 })
        await s.settle(h)
        let observations = [h.path("t/A"), h.path("t/p.app")].compactMap { s.area.sizeObservation(at: $0) }
        #expect(observations.count == 2)
        s.area.apply(
            settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false, layout: .thumbnails))
        #expect(s.area.sizeObservationCount == 0)
        #expect(observations.allSatisfy { $0.isCancelled })
    }

    @Test func packagesFollowTheOptionOnNetworkVolumes() throws {
        let h = try harness()
        try h.scratch.makeFolder("t/A")
        try h.scratch.makeFolder("t/p.app/Contents")
        try h.scratch.makeFile("t/f.txt", bytes: 5)
        try FileManager.default.createSymbolicLink(atPath: h.path("t/link"), withDestinationPath: h.path("t/A"))
        func entry(_ path: String) throws -> FileEntry {
            let url = URL(fileURLWithPath: path)
            return FileEntry(url: url, values: try url.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        }
        let folder = try entry(h.path("t/A"))
        let package = try entry(h.path("t/p.app"))
        let file = try entry(h.path("t/f.txt"))
        let link = try entry(h.path("t/link"))
        // The startup disk's root: a mount point (only its metadata is read).
        let volume = try entry("/")
        #expect(package.isPackage)
        #expect(link.isSymbolicLink)
        #expect(volume.isVolume)
        func sizing(_ entry: FileEntry, calculates: Bool, local: Bool, layout: FolderLayout = .list)
            -> FileAreaViewController.RowSizing?
        {
            FileAreaViewController.sizing(of: entry, layout: layout, calculateAllSizes: calculates, onLocalVolume: local)
        }
        // Local volume: packages always; folders and mount points with the option.
        #expect(sizing(package, calculates: false, local: true) == .walk)
        #expect(sizing(folder, calculates: false, local: true) == nil)
        #expect(sizing(volume, calculates: false, local: true) == nil)
        #expect(sizing(folder, calculates: true, local: true) == .walk)
        #expect(sizing(volume, calculates: true, local: true) == .capacity)
        // Network volume: packages follow the option, like folders.
        #expect(sizing(package, calculates: false, local: false) == nil)
        #expect(sizing(package, calculates: true, local: false) == .walk)
        #expect(sizing(folder, calculates: true, local: false) == .walk)
        // Never a file or a symbolic link; nothing in the thumbnails layout.
        for calculates in [false, true] {
            for local in [false, true] {
                #expect(sizing(file, calculates: calculates, local: local) == nil)
                #expect(sizing(link, calculates: calculates, local: local) == nil)
                for entry in [folder, package, volume] {
                    #expect(sizing(entry, calculates: calculates, local: local, layout: .thumbnails) == nil)
                }
            }
        }
    }

    // MARK: Observations follow the listing

    @Test func observationsAreDiffedAcrossReloads() async throws {
        let h = try harness()
        for name in ["A", "B", "C"] { try h.scratch.makeFolder("t/" + name) }
        let s = SizedArea(h)
        defer { s.close() }
        s.area.show(folder: try identity(h, "t"), settings: settings(calculateAllSizes: true), selecting: [])
        #expect(await eventually { ["A", "B", "C"].allSatisfy { s.state($0) == SizeHarness.ready(100) } })
        await s.settle(h)
        func observations() -> [String: ObjectIdentifier] {
            var found: [String: ObjectIdentifier] = [:]
            for name in ["A", "B", "C", "D"] {
                if let observation = s.area.sizeObservation(at: h.path("t/" + name)) {
                    found[name] = ObjectIdentifier(observation)
                }
            }
            return found
        }
        let before = observations()
        #expect(before.count == 3)
        let reads = s.area.listingReads
        #expect(h.fake.jobs.count == 3)

        // Two reloads of the same listing: the same observations, no walk.
        s.area.reload()
        await s.settle(h)
        s.area.reload()
        await s.settle(h)
        #expect(s.area.listingReads == reads + 2)
        #expect(observations() == before)
        #expect(h.fake.jobs.count == 3)
        #expect(s.state("A") == SizeHarness.ready(100))

        // A new row is observed, the others are kept. A row that left the listing keeps its walk
        // for the grace period (it may come back with the next reload).
        h.fake.hold(true)
        try h.scratch.makeFolder("t/D")
        s.area.reload()
        #expect(await eventually { h.fake.jobs.count == 4 && h.fake.running == 1 })
        let walkOfD = try #require(h.fake.jobs.last)
        #expect(walkOfD.root == h.path("t/D"))
        let observationOfD = try #require(s.area.sizeObservation(at: h.path("t/D")))
        try FileManager.default.removeItem(atPath: h.path("t/D"))
        s.area.reload()
        #expect(await eventually { !s.area.isBusy && s.node("D") == nil })
        #expect(observationOfD.isCancelled)
        #expect(s.area.sizeObservation(at: h.path("t/D")) == nil)
        #expect(!walkOfD.cancel.isSet)
        #expect(observations() == before)
        // The grace period over, it stops.
        h.clock.advance(.seconds(11))
        h.service.tick()
        #expect(await eventually { walkOfD.cancel.isSet })
        h.fake.hold(false)
        await s.settle(h)
    }

    @Test func optionOffCancelsFolderObservationsAtOnce() async throws {
        let h = try harness()
        try h.scratch.makeFolder("t/A")
        try h.scratch.makeFolder("t/B")
        try h.scratch.makeFolder("t/p.app/Contents")
        h.fake.hold(true)
        let s = SizedArea(h)
        defer { s.close() }
        s.area.show(folder: try identity(h, "t"), settings: settings(calculateAllSizes: true), selecting: [])
        #expect(await eventually { h.fake.jobs.count == 3 && h.fake.running == 3 })
        let walks = Dictionary(uniqueKeysWithValues: h.fake.jobs.map { ($0.root, $0) })

        s.area.apply(settings: settings(calculateAllSizes: false))
        // Without the grace period: no time passes.
        #expect(s.area.sizeObservationCount == 1)
        #expect(s.area.sizeObservation(at: h.path("t/p.app")) != nil)
        #expect(walks[h.path("t/A")]?.cancel.isSet == true)
        #expect(walks[h.path("t/B")]?.cancel.isSet == true)
        #expect(walks[h.path("t/p.app")]?.cancel.isSet == false)
        #expect(s.state("A") == .unknown)
        #expect(s.sizeCell("A") == .dash)
        h.fake.hold(false)
        h.fake.release()
        #expect(await eventually { s.state("p.app") == SizeHarness.ready(100) })
        await s.settle(h)
        #expect(h.fake.jobs.count == 3)
    }

    /// Opt-in (`MX_VOLUME_TESTS=1`, `MX_VOLUME_DIR`, `MX_FAT_IMAGE`): a mounted FAT image shown
    /// as a row of its parent folder shows its volume's used capacity, never walked.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
    func volumeRootRowShowsUsedCapacity() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = try #require(environment["MX_VOLUME_DIR"])
        let image = try #require(environment["MX_FAT_IMAGE"])
        let base = URL(fileURLWithPath: directory).appendingPathComponent("capacity-\(UUID().uuidString)")
        let mountPoint = base.appendingPathComponent("fat")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let copy = base.appendingPathComponent("fat.dmg")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)
        try #require(hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", mountPoint.path, copy.path]) == 0)
        var mounted = true
        defer { if mounted { _ = hdiutil(["detach", mountPoint.path, "-force"]) } }
        try Data(count: 300_000).write(to: mountPoint.appendingPathComponent("payload"))

        let h = try harness()
        let s = SizedArea(h)
        let folder = try #require(FolderIdentity.resolve(base))
        s.area.show(folder: folder, settings: settings(calculateAllSizes: true), selecting: [])
        #expect(await eventually { s.state("fat")?.size != nil })
        let values = try mountPoint.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        let used = Int64(try #require(values.volumeTotalCapacity)) - Int64(try #require(values.volumeAvailableCapacity))
        #expect(s.state("fat")?.size?.logical == used)
        #expect(h.fake.jobs.isEmpty)
        #expect(s.sizeCell("fat") == CellContent(FileSizeText.string(used)))
        // Off: "--", as for a folder.
        s.area.apply(settings: settings(calculateAllSizes: false))
        #expect(s.state("fat") == .unknown)
        #expect(s.area.sizeObservationCount == 0)
        s.close()
        await s.settle(h)
        if hdiutil(["detach", mountPoint.path]) == 0 { mounted = false }
        #expect(!mounted)
    }

    // MARK: Sorting by size while sizes arrive

    /// Sixty folders whose sizes run in another order than their names.
    private static let folderCount = 60

    private static func folderName(_ index: Int) -> String { String(format: "F%02d", index) }

    private static func folderSize(_ index: Int) -> Int64 { Int64((index * 37) % folderCount + 1) * 1000 }

    private func makeSixtyFolders(_ h: SizeHarness) throws {
        for index in 0..<Self.folderCount { try h.scratch.makeFolder("t/" + Self.folderName(index)) }
        let sizes = Dictionary(
            uniqueKeysWithValues: (0..<Self.folderCount).map { (h.path("t/" + Self.folderName($0)), Self.folderSize($0)) })
        h.fake.respond { job in
            usleep(2000)
            return FakeWalker.completed(sizes[job.root] ?? 1)
        }
    }

    private static var largestFirst: [String] {
        (0..<folderCount).sorted { folderSize($0) > folderSize($1) }.map(folderName)
    }

    @Test func sortBySizeResortsInBatchesAndKeepsSelection() async throws {
        let h = try harness()
        try makeSixtyFolders(h)
        h.fake.hold(true)
        let s = SizedArea(h, height: 300)
        defer { s.close() }
        s.area.show(
            folder: try identity(h, "t"), settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false),
            selecting: ["F02"])
        await s.waitForListing()
        try await Task.sleep(for: .milliseconds(200))
        // Nothing known yet: by name, the selected row on screen.
        #expect(s.names == (0..<Self.folderCount).map(Self.folderName))
        #expect(s.area.sizeResortCount == 0)
        let visible = s.area.list.visibleRowRange
        #expect(visible.contains(2))
        #expect(visible.count < 20)
        let offset = try #require(s.offset("F02"))

        for _ in 0..<Self.folderCount { h.fake.release() }
        #expect(await eventually(within: 10) { s.area.sizedRowStates.allSatisfy { $0.state.size != nil } })
        await s.settle(h)
        #expect(s.names == Self.largestFirst)
        // Sixty sizes, sorted again a few times only.
        #expect(s.area.sizeResortCount >= 1)
        #expect(s.area.sizeResortCount <= 10)
        // The selection survives, and the selected row stays where it was on screen.
        #expect(s.area.selectedNodes.map(\.name) == ["F02"])
        #expect(s.names.firstIndex(of: "F02") == 45)
        let after = try #require(s.offset("F02"))
        #expect(abs(after - offset) < 0.5)
    }

    @Test func resortKeepsTheTopOfTheListOrTheTopRow() async throws {
        // At the top with nothing selected: the list stays at the top, the largest items first.
        do {
            let h = try harness()
            try makeSixtyFolders(h)
            h.fake.hold(true)
            let s = SizedArea(h, height: 300)
            defer { s.close() }
            s.area.show(
                folder: try identity(h, "t"),
                settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false), selecting: [])
            await s.waitForListing()
            let top = s.clip.bounds.minY
            for _ in 0..<Self.folderCount { h.fake.release() }
            #expect(await eventually(within: 10) { s.area.sizedRowStates.allSatisfy { $0.state.size != nil } })
            await s.settle(h)
            #expect(s.names == Self.largestFirst)
            #expect(s.area.sizeResortCount >= 1)
            #expect(abs(s.clip.bounds.minY - top) < 0.5)
            #expect(s.area.list.visibleRowRange.lowerBound == 0)
        }
        // Scrolled down with nothing selected: the top row on screen keeps its place.
        do {
            let h = try harness()
            try makeSixtyFolders(h)
            h.fake.hold(true)
            let s = SizedArea(h, height: 300)
            defer { s.close() }
            s.area.show(
                folder: try identity(h, "t"),
                settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false), selecting: [])
            await s.waitForListing()
            let outline = s.area.list.outlineView
            s.clip.scroll(to: NSPoint(x: s.clip.bounds.minX, y: outline.rect(ofRow: 12).minY))
            outline.enclosingScrollView?.reflectScrolledClipView(s.clip)
            try await Task.sleep(for: .milliseconds(250))
            #expect(s.area.list.visibleRowRange.lowerBound == 12)
            #expect(s.names[12] == "F12")
            let offset = try #require(s.offset("F12"))
            for _ in 0..<Self.folderCount { h.fake.release() }
            #expect(await eventually(within: 10) { s.area.sizedRowStates.allSatisfy { $0.state.size != nil } })
            await s.settle(h)
            #expect(s.names == Self.largestFirst)
            // 25,000 bytes: the 36th largest.
            #expect(s.names.firstIndex(of: "F12") == 35)
            let after = try #require(s.offset("F12"))
            #expect(abs(after - offset) < 0.5)
        }
    }

    @Test func noResortWhileInteracting() async throws {
        let h = try harness()
        // Thirty folders, larger as their names go up: largest first is the reverse.
        for index in 0..<30 { try h.scratch.makeFolder("t/" + Self.folderName(index)) }
        let byName = (0..<30).map(Self.folderName)
        h.fake.respond { job in
            let index = Int(job.root.suffix(2)) ?? 0
            return FakeWalker.completed(Int64(index + 1) * 1000)
        }
        h.fake.hold(true)
        let s = SizedArea(h, height: 300)
        defer { s.close() }
        s.area.show(
            folder: try identity(h, "t"), settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false),
            selecting: [])
        await s.waitForListing()
        let list = s.area.list

        // A mouse button held: the sizes arrive, the rows do not move.
        s.mouseButtons = 1
        #expect(list.isInteracting)
        for _ in 0..<30 { h.fake.release() }
        #expect(await eventually { s.area.sizedRowStates.allSatisfy { $0.state.size != nil } })
        try await Task.sleep(for: .milliseconds(700))
        #expect(s.area.sizeResortCount == 0)
        #expect(s.names == byName)
        #expect(s.area.hasPendingSizeResort)
        s.mouseButtons = 0
        #expect(await eventually { s.area.sizeResortCount == 1 })
        #expect(s.names == Array(byName.reversed()))

        // A menu open: the folders' sizes leave (the option turned off), the rows stay.
        let menu = NSMenu()
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        #expect(list.isInteracting)
        s.area.apply(settings: settings(calculateAllSizes: false, sortKey: .size, ascending: false))
        try await Task.sleep(for: .milliseconds(500))
        #expect(s.area.sizeResortCount == 1)
        #expect(s.names == Array(byName.reversed()))
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        #expect(await eventually { s.area.sizeResortCount == 2 })
        #expect(s.names == byName)
        await s.settle(h)

        // The selection moved from the keyboard, or the list scrolled: working, for a moment.
        #expect(!list.isInteracting)
        list.outlineView.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
        #expect(list.isInteracting)
        #expect(await eventually { !list.isInteracting })
        s.clip.scroll(to: NSPoint(x: s.clip.bounds.minX, y: s.clip.bounds.minY + 40))
        #expect(list.isInteracting)
        #expect(await eventually { !list.isInteracting })
    }

    /// Sorted by size in the list, then shown as thumbnails: the thumbnails layout sizes nothing
    /// (Q7, D21), so its folders and packages sort by name below the files, not in the order the
    /// list's sizes gave. Back in the list, the sizes it knows order the rows again at once.
    /// (WP6's verifier: the thumbnails kept the list's order until the folder was opened again.)
    @Test func switchingLayoutSortsBySizeForTheNewLayout() async throws {
        let h = try harness()
        for name in ["Big", "Mid", "Small"] { try h.scratch.makeFolder("t/" + name) }
        try h.scratch.makeFolder("t/z.app/Contents")
        try h.scratch.makeFile("t/a.txt", bytes: 500)
        try h.scratch.makeFile("t/b.txt", bytes: 50_000)
        let sizes: [String: Int64] = [
            h.path("t/Big"): 1_000_000, h.path("t/Mid"): 10_000, h.path("t/Small"): 1, h.path("t/z.app"): 2_000_000,
        ]
        h.fake.respond { job in FakeWalker.completed(sizes[job.root] ?? 0) }
        let s = SizedArea(h)
        defer { s.close() }
        let inList = settings(calculateAllSizes: true, sortKey: .size, ascending: false)
        let asThumbnails = settings(calculateAllSizes: true, sortKey: .size, ascending: false, layout: .thumbnails)
        let bySize = ["z.app", "Big", "b.txt", "Mid", "a.txt", "Small"]
        let filesThenByName = ["b.txt", "a.txt", "Big", "Mid", "Small", "z.app"]
        var listRows: [String] {
            let outline = s.area.list.outlineView
            return (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? FileNode)?.name }
        }
        s.area.show(folder: try identity(h, "t"), settings: inList, selecting: [])
        #expect(await eventually { s.names == bySize })
        await s.settle(h)
        #expect(listRows == bySize)
        let walks = h.fake.jobs.count
        let resorts = s.area.sizeResortCount

        s.area.apply(settings: asThumbnails)
        #expect(await eventually { s.names == filesThenByName })
        await s.settle(h)
        #expect(s.names == filesThenByName)
        #expect(s.area.thumbnails.nodes.map(\.name) == filesThenByName)
        #expect(s.area.sizeObservationCount == 0)
        #expect(s.area.sizedRowStates.allSatisfy { $0.state == .unknown })
        // A display in the new layout, not a re-sort as sizes arrive.
        #expect(s.area.sizeResortCount == resorts)

        s.area.apply(settings: inList)
        #expect(await eventually { s.names == bySize })
        await s.settle(h)
        #expect(listRows == bySize)
        #expect(h.fake.jobs.count == walks)
    }

    /// A folder first shown as thumbnails (nothing sized there), then in the list sorted by size:
    /// the list's display starts the wait for the first re-sort, so a row on screen whose walk
    /// takes long holds the re-sort back `firstWait` at most (§4.9), not until its walk ends.
    /// (WP6's verifier: no display sorted by size had been made, so that wait never ran out.)
    @Test func switchingToTheListStartsTheFirstResortWait() async throws {
        let h = try harness()
        for name in ["A", "B", "C", "D"] { try h.scratch.makeFolder("t/" + name) }
        let slow = h.path("t/A")
        let sizes: [String: Int64] = [slow: 2500, h.path("t/B"): 3000, h.path("t/C"): 2000, h.path("t/D"): 1000]
        // Every walk waits until the list has displayed (sizes known before its sort would leave
        // nothing to re-sort); A's waits longer.
        let othersGo = Locked(false)
        let slowGoes = Locked(false)
        h.fake.respond { job in
            let gate = job.root == slow ? slowGoes : othersGo
            while !gate.value {
                if job.cancel.isSet { return .cancelled(checkpoints: [], rootChildren: []) }
                usleep(1000)
            }
            return FakeWalker.completed(sizes[job.root] ?? 0)
        }
        let s = SizedArea(h)
        defer { s.close() }
        s.area.show(
            folder: try identity(h, "t"),
            settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false, layout: .thumbnails),
            selecting: [])
        await s.waitForListing()
        await s.settle(h)
        #expect(s.names == ["A", "B", "C", "D"])
        #expect(h.fake.jobs.isEmpty)
        let displays = s.area.displayCount

        let switched = ContinuousClock.now
        s.area.apply(settings: settings(calculateAllSizes: true, sortKey: .size, ascending: false))
        // The list shows the folder sorted by size: a display, which the first wait counts from.
        #expect(await eventually { s.area.displayCount > displays && !s.area.isBusy })
        #expect(await eventually { h.fake.running == 4 })
        othersGo.withLock { $0 = true }
        #expect(await eventually { ["B", "C", "D"].allSatisfy { s.state($0)?.size != nil } })
        #expect(await eventually { s.area.sizeResortCount == 1 })
        let waited = ContinuousClock.now - switched
        #expect(waited >= s.area.sizeResortTiming.firstWait)
        #expect(waited < .seconds(3))
        // A is still being sized: it sorts below every known size.
        #expect(s.state("A")?.size == nil)
        #expect(h.fake.running == 1)
        #expect(s.names == ["B", "C", "D", "A"])

        slowGoes.withLock { $0 = true }
        #expect(await eventually { s.names == ["B", "A", "C", "D"] })
        await s.settle(h)
        #expect(s.area.sizeResortCount == 2)
    }

    /// The user sorts by size again: the display of that choice is the one shown. A size that
    /// changes while it sorts does not start a re-sort on the timing of the earlier sort by size,
    /// which would replace that display with a re-sort (one the user's clicking or scrolling by
    /// then would hold back, leaving the rows in the old order under the new header arrow).
    @Test func sortingBySizeAgainIsShownAsTheUsersDisplay() async throws {
        let h = try harness()
        for name in ["A", "B", "C"] { try h.scratch.makeFolder("t/" + name) }
        let sizes: [String: Int64] = [h.path("t/A"): 1000, h.path("t/B"): 3000, h.path("t/C"): 2000]
        h.fake.respond { job in FakeWalker.completed(sizes[job.root] ?? 0) }
        let s = SizedArea(h)
        defer { s.close() }
        let bySize = settings(calculateAllSizes: true, sortKey: .size, ascending: false)
        s.area.show(folder: try identity(h, "t"), settings: bySize, selecting: [])
        #expect(await eventually { s.names == ["B", "C", "A"] })
        await s.settle(h)
        await h.startStream()
        // The sizes came after the first display: they were sorted in by a re-sort.
        let resorts = s.area.sizeResortCount
        #expect(resorts >= 1)

        s.area.apply(settings: settings(calculateAllSizes: true, sortKey: .name))
        #expect(await eventually { s.names == ["A", "B", "C"] })
        await s.settle(h)
        // Longer than the time between two re-sorts: the earlier one's timing has run out.
        try await Task.sleep(for: .milliseconds(300))

        s.area.apply(settings: bySize)
        // While that display sorts: a change inside A, whose size is now stale.
        h.feed.change(h.path("t/A"))
        #expect(s.state("A")?.isStale == true)
        #expect(await eventually { s.names == ["B", "C", "A"] })
        await s.settle(h)
        #expect(s.area.sizeResortCount == resorts)
    }

    // MARK: Never a setting

    @Test func sizesNeverWriteSettings() async throws {
        let h = try harness()
        try h.scratch.makeFolder("t/A")
        try h.scratch.makeFolder("t/B/c")
        try h.scratch.makeFolder("t/p.app/Contents")
        try h.scratch.makeFile("t/f.txt", bytes: 10)
        h.fake.respond { job in FakeWalker.completed(Int64(job.root.utf8.count) * 10) }
        let store = try FolderSettingsStore(databaseURL: nil)
        var defaults = FolderViewOverrides()
        defaults.calculateAllSizes = true
        defaults.sortKey = .size
        defaults.sortAscending = false
        store.setAppDefaults(defaults, for: .list)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.sizes = h.service
        controller.fileArea.sizeResortTiming = FileAreaViewController.SizeResortTiming(
            firstWait: .milliseconds(300), between: .milliseconds(100), retry: .milliseconds(50))
        controller.fileArea.list.pressedMouseButtons = { 0 }
        defer { controller.close() }
        #expect(store.storedFolderCount == 0)
        #expect(controller.navigate(to: URL(fileURLWithPath: h.path("t"), isDirectory: true)))
        let area = controller.fileArea
        #expect(
            await eventually {
                area.sizedRowStates.count == 3 && area.sizedRowStates.allSatisfy { $0.state.size != nil }
            })
        #expect(await eventually { !area.hasPendingSizeResort && !controller.isBusy })
        #expect(area.settings.calculateAllSizes)
        #expect(area.settings.sortKey == .size)
        #expect(store.storedFolderCount == 0)
        #expect(store.overrides(for: try identity(h, "t")).isEmpty)

        // Closing the window stops its walks without a grace period.
        h.fake.hold(true)
        try h.scratch.makeFolder("t/E")
        area.reload()
        #expect(await eventually { h.fake.running == 1 })
        let walk = try #require(h.fake.jobs.last)
        controller.close()
        #expect(area.sizeObservationCount == 0)
        #expect(walk.cancel.isSet)
        #expect(store.storedFolderCount == 0)
    }
}

// MARK: - What the Size cell says

@Suite("Size cell")
@MainActor struct SizeCellContentTests {
    @Test func tooltipsSayWhyThereIsNoTotal() throws {
        let scratch = try Scratch()
        let home = try #require(FolderIdentity.canonicalPath(of: scratch.root)) + "/home"
        let locations = ProtectedLocations(home: home)
        let library = try #require(locations.root(containing: home + "/Library"))
        let documents = try #require(locations.root(containing: home + "/Documents"))
        let containers = try #require(locations.root(containing: home + "/Library/Containers/c"))
        let mail = try #require(locations.root(containing: home + "/Library/Mail"))
        let en = Locale(identifier: "en_US")
        let fr = Locale(identifier: "fr_FR")
        #expect(SizeCellContent.toolTip(.notGranted(library), locale: en) == "Open this folder to include its size.")
        #expect(
            SizeCellContent.toolTip(.notGranted(documents), locale: en)
                == "macOS protects this folder. Open it to include its size.")
        #expect(SizeCellContent.toolTip(.notGranted(containers), locale: en) == "macOS protects other apps’ data.")
        #expect(SizeCellContent.toolTip(.protectedData(mail), locale: en) == "macOS protects other apps’ data.")
        #expect(
            SizeCellContent.toolTip(.unreadable(EACCES), locale: en) == "You don’t have permission to read this folder.")
        #expect(SizeCellContent.toolTip(.tooLarge, locale: en) == "Too large to calculate on a network volume.")
        #expect(SizeCellContent.toolTip(.notGranted(library), locale: fr) == "Ouvrez ce dossier pour inclure sa taille.")
        #expect(
            SizeCellContent.toolTip(.notGranted(documents), locale: fr)
                == "macOS protège ce dossier. Ouvrez-le pour inclure sa taille.")
        #expect(SizeCellContent.toolTip(.protectedData(mail), locale: fr) == "macOS protège les données des autres apps.")
        #expect(
            SizeCellContent.toolTip(.unreadable(EPERM), locale: fr) == "Vous n’avez pas l’autorisation de lire ce dossier.")
        #expect(
            SizeCellContent.toolTip(.tooLarge, locale: fr) == "Trop volumineux pour être calculé sur un volume réseau.")

        // "--", with the reason.
        let refused = SizeCellContent.content(for: .unavailable(.notGranted(documents)), locations: locations, locale: en)
        #expect(refused == CellContent("--", toolTip: "macOS protects this folder. Open it to include its size."))
        #expect(SizeCellContent.content(for: .unknown, locations: locations, locale: en) == .dash)
        #expect(SizeCellContent.content(for: .computing, locations: locations, locale: en) == .dash)
    }

    @Test func partialTotalsSayWhatTheyLeaveOut() throws {
        let scratch = try Scratch()
        let home = try #require(FolderIdentity.canonicalPath(of: scratch.root)) + "/home"
        let locations = ProtectedLocations(home: home)
        var exclusions = Exclusions()
        for relative in ["Documents", "Library/Containers", "Library/Mail"] { exclusions.addSkippedRoot(home + "/" + relative) }
        exclusions.unreadableFolders = 2
        exclusions.placeholderFolders = 1
        exclusions.entryErrors = 4
        let en = Locale(identifier: "en_US")
        let fr = Locale(identifier: "fr_FR")
        #expect(
            SizeCellContent.leftOut(exclusions, locations: locations, locale: en)
                == """
                Not included until you open them: Documents
                Not included because macOS protects them: Containers and Mail
                2 folders couldn’t be read.
                1 folder that isn’t downloaded isn’t included.
                """)
        #expect(
            SizeCellContent.leftOut(exclusions, locations: locations, locale: fr)
                == """
                Non compris tant que vous ne les avez pas ouverts\u{a0}: Documents
                Non compris car protégés par macOS\u{a0}: Containers et Mail
                2 dossiers n’ont pas pu être lus.
                1 dossier non téléchargé n’est pas compris.
                """)
        var one = Exclusions()
        one.unreadableFolders = 1
        #expect(SizeCellContent.leftOut(one, locations: locations, locale: en) == "1 folder couldn’t be read.")
        #expect(SizeCellContent.leftOut(one, locations: locations, locale: fr) == "1 dossier n’a pas pu être lu.")
        #expect(SizeCellContent.leftOut(Exclusions(), locations: locations, locale: en) == nil)

        // A stale, partial total shows as it is: the tooltip alone says what it leaves out.
        let size = FolderSize(logical: 2048, files: 3, exclusions: one)
        let cell = SizeCellContent.content(for: .ready(size, stale: true), locations: locations, locale: en)
        #expect(cell == CellContent(FileSizeText.string(2048), toolTip: "1 folder couldn’t be read."))
    }
}

// MARK: - A volume going away (WP5's verifier)

/// Stands in for DiskArbitration: the test says when a volume goes.
nonisolated final class FakeEjectGuard: VolumeEjectGuarding {
    private let handler = Mutex<(@Sendable (String) -> Void)?>(nil)

    func setVolumeGoneHandler(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler.withLock { $0 = handler }
    }

    func fire(_ path: String) {
        handler.withLock { $0 }?(path)
    }
}

@Suite("Size service: a volume going away")
@MainActor struct SizeVolumeGoingTests {
    /// A walk stopped because its volume went away, that ends with "retry later" (out of
    /// descriptors before it saw the stop), is not started again: it would walk a volume that
    /// has no state any more, or another one mounted in its place.
    @Test func retryLaterAfterTheVolumeWentAwayIsNotRestarted() async throws {
        let h = try harness()
        let a = h.path("ctx/a")
        let b = h.path("ctx/b")
        h.fake.respond { job in
            switch job.root {
            case a: return .volumeGone
            case b:
                while !job.cancel.isSet { usleep(1000) }
                return .retryLater
            default: return FakeWalker.completed(100)
            }
        }
        let ob = try h.observe("ctx/b")
        #expect(await eventually { h.fake.jobs.count == 1 })
        let oa = try h.observe("ctx/a")
        await h.settle()
        #expect(h.fake.jobs.count == 2)
        h.fake.respond { _ in FakeWalker.completed(100) }
        // Past the first retry delay (5 s).
        await h.advance(6)
        #expect(h.fake.roots == [b, a])
        #expect(ob.state == .unknown)
        withExtendedLifetime((oa, ob)) {}
    }

    /// A refusal from a walk whose volume went away says nothing of the folder at that path
    /// now: it is not remembered, and the folder is walked when it is observed again.
    @Test func refusalAfterTheVolumeWentAwayIsNotRemembered() async throws {
        let h = try harness()
        let a = h.path("ctx/a")
        let b = h.path("ctx/b")
        h.fake.respond { job in
            switch job.root {
            case a: return .volumeGone
            case b:
                while !job.cancel.isSet { usleep(1000) }
                return .rootUnreadable(EPERM)
            default: return FakeWalker.completed(100)
            }
        }
        let ob = try h.observe("ctx/b")
        #expect(await eventually { h.fake.jobs.count == 1 })
        let oa = try h.observe("ctx/a")
        await h.settle()
        #expect(ob.state == .unknown)
        oa.cancelNow()
        ob.cancelNow()
        h.fake.respond { _ in FakeWalker.completed(100) }
        let again = try h.observe("ctx/b")
        await h.settle()
        #expect(h.fake.roots == [b, a, b])
        #expect(again.state == SizeHarness.ready(100))
    }

    /// The eject approval tells the service first, then stops the walks on the volume: the walk
    /// it stopped is not started again on the volume being unmounted (WP5's verifier saw it
    /// restarted in 20 rounds out of 20 the other way round).
    @Test func ejectApprovalTellsTheServiceBeforeStoppingWalks() async throws {
        for _ in 0..<5 {
            let guardian = FakeEjectGuard()
            let h = try SizeHarness(uuid: nil, ejectGuard: guardian)
            h.fake.hold(true)
            let observation = try h.observe("v/a")
            #expect(await eventually { h.fake.jobs.count == 1 && h.fake.running == 1 })
            let volumeRoot = try identity(h, "v").volumeRootPath
            let volume = h.path("v")
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    // The scratch folder stands for the volume (the startup disk is never
                    // unmounted, so its walks are never stopped); the service hears of its root.
                    DiskArbitrationEjectGuard.approveUnmount(of: volume, registry: .shared) { _ in
                        guardian.fire(volumeRoot)
                    }
                    continuation.resume()
                }
            }
            try await Task.sleep(for: .milliseconds(300))
            await h.settle()
            #expect(h.fake.jobs.count == 1)
            #expect(h.fake.jobs.first?.cancel.isSet == true)
            #expect(observation.state == .unknown)
            observation.cancelNow()
        }
    }
}
