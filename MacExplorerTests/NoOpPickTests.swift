import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// A pick that changes nothing saves nothing: choosing the value a folder already shows, in
/// any control, records nothing for the folder. Only a real change writes, and what a folder
/// already owns stays.
@Suite("A pick that changes nothing saves nothing")
@MainActor
struct NoOpPickTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func window(_ store: FolderSettingsStore, at relative: String) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: try scratch.identity(relative).url))
        let deadline = Date().addingTimeInterval(10)
        try await Task.sleep(for: .milliseconds(20))
        while controller.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return controller
    }

    private func panel(on controller: BrowserWindowController) -> ViewOptionsPanelController {
        let panel = ViewOptionsPanelController()
        panel.target = controller
        return panel
    }

    private func userAction(_ undoManager: UndoManager, _ body: () -> Void) {
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
        undoManager.groupsByEvent = true
    }

    // MARK: Fail today

    /// Text size 13 and small icons are the built-in values: picking them records nothing, and
    /// Restore to Defaults stays off.
    @Test(arguments: [("textsize", "13"), ("iconsize", "16")])
    func repickOfBuiltInValueWritesNothing(control: String, value: String) async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        let panel = panel(on: controller)
        #expect(panel.simulate(control, value))
        #expect(store.overrides(for: try scratch.identity("A")).isEmpty)
        #expect(store.storedFolderCount == 0)
        #expect(panel.scriptState().contains("restore=disabled"))
    }

    /// The shown size comes from Use as Defaults: a re-pick keeps the folder following the
    /// defaults, so a later Use as Defaults still reaches it.
    @Test func repickOfAppDefaultKeepsFollowingTheDefaults() async throws {
        try scratch.makeFolder("A")
        try scratch.makeFolder("B")
        let store = try FolderSettingsStore(databaseURL: nil)
        var defaults = FolderViewOverrides()
        defaults.textSize = 14
        defaults.iconSize = 32
        store.setAppDefaults(defaults, for: .list)
        let a = try await window(store, at: "A")
        defer { a.close() }
        let panel = panel(on: a)
        #expect(panel.scriptState().contains("textsize=14"))
        #expect(panel.simulate("textsize", "14"))
        #expect(panel.simulate("iconsize", "32"))
        #expect(store.overrides(for: try scratch.identity("A")).isEmpty)
        defaults.textSize = 11
        store.setAppDefaults(defaults, for: .list)
        #expect(store.settings(for: try scratch.identity("A")).textSize == 11)
    }

    /// Same with the value read from Finder's defaults.
    @Test func repickOfFinderDefaultWritesNothing() async throws {
        try scratch.makeFolder("A")
        var finderList = FolderViewOverrides()
        finderList.textSize = 12
        let store = try FolderSettingsStore(databaseURL: nil, finderDefaults: ViewDefaults(list: finderList))
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        #expect(panel(on: controller).simulate("textsize", "12"))
        #expect(store.overrides(for: try scratch.identity("A")).isEmpty)
    }

    /// The status bar's slider (and the panel's) let go where it started: nothing recorded.
    @Test func sliderReleasedAtItsStartValueWritesNothing() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        controller.userChoseLayout(.thumbnails)
        let folder = try scratch.identity("A")
        let before = store.overrides(for: folder)
        #expect(controller.fileArea.settings.thumbnailSize == 128)
        controller.fileArea.userSetThumbnailSize(200, final: false)  // dragged away...
        controller.fileArea.userSetThumbnailSize(128, final: true)  // ...and back
        #expect(store.overrides(for: folder) == before)
        #expect(panel(on: controller).simulate("thumbsize", "128"))
        #expect(store.overrides(for: folder) == before)
        #expect(store.overrides(for: folder).thumbnailSize == nil)
    }

    /// as List (menu, toolbar) in a folder shown as a list by default records no layout.
    @Test func layoutRepickWritesNothing() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        controller.showAsList(nil)
        #expect(store.overrides(for: try scratch.identity("A")).isEmpty)
        #expect(store.storedFolderCount == 0)
    }

    /// A divider released at the width shown records nothing; in a change of several widths
    /// (Auto Size All Columns), only the widths that changed are recorded.
    @Test func widthReleasedAtTheShownWidthWritesNothing() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        let area = controller.fileArea
        let size = try #require(area.settings.column(.size)?.width)
        let kind = try #require(area.settings.column(.kind)?.width)
        controller.fileArea(area, userResizedColumns: [.size: size])
        #expect(store.overrides(for: try scratch.identity("A")).isEmpty)
        controller.fileArea(area, userResizedColumns: [.size: size, .kind: kind + 20])
        var expected = FolderViewOverrides()
        expected.setColumn(.kind, width: kind + 20)
        #expect(store.overrides(for: try scratch.identity("A")) == expected)
    }

    /// Apply to Subfolders after a re-pick copies only real choices.
    @Test func applyToSubfoldersAfterANoOpPickCopiesOnlyRealChoices() async throws {
        try scratch.makeFolder("P/a")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "P")
        defer { controller.close() }
        let panel = panel(on: controller)
        #expect(panel.simulate("iconsize", "32"))
        #expect(panel.simulate("textsize", "13"))
        guard case .applied = await controller.applyViewOptionsToSubfolders(answer: true) else {
            Issue.record("Apply did not run")
            return
        }
        var expected = FolderViewOverrides()
        expected.iconSize = 32
        #expect(store.overrides(for: try scratch.identity("P/a")) == expected)
    }

    // MARK: Guards (pass today; must still pass after the change)

    /// A folder that owns the shown value keeps it after a re-pick: it does not start following
    /// the defaults.
    @Test func repickOfOwnValueKeepsIt() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        var defaults = FolderViewOverrides()
        defaults.textSize = 14
        store.setAppDefaults(defaults, for: .list)
        let folder = try scratch.identity("A")
        store.update(folder) { $0.textSize = 14 }
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        #expect(panel(on: controller).simulate("textsize", "14"))
        #expect(store.overrides(for: folder).textSize == 14)
        defaults.textSize = 11
        store.setAppDefaults(defaults, for: .list)
        #expect(store.settings(for: folder).textSize == 14)
    }

    /// A checkbox toggled twice, a column hidden then shown: two real changes, both recorded;
    /// the folder ends owning the value it shows.
    @Test func twoRealChangesBothRecord() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        let panel = panel(on: controller)
        #expect(panel.simulate("iconpreview", "off"))
        #expect(panel.simulate("iconpreview", "on"))
        #expect(panel.simulate("column", "kind off"))
        #expect(panel.simulate("column", "kind on"))
        let own = store.overrides(for: try scratch.identity("A"))
        #expect(own.showIconPreview == true)
        #expect(own.columns["kind"]?.visible == true)
    }

    /// Sort By on the current key already writes nothing.
    @Test func sortByRepickWritesNothing() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        #expect(panel(on: controller).simulate("sortby", "name"))
        #expect(store.storedFolderCount == 0)
    }

    /// A no-op pick leaves no undo step: Undo still undoes the action before it.
    @Test func undoAfterANoOpPickUndoesThePreviousAction() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        let undo = try #require(controller.window?.undoManager)
        controller.userChanged { $0.textSize = 15 }
        userAction(undo) { controller.userUsedAsDefaults() }
        let panel = panel(on: controller)
        // As AppKit does with groupsByEvent: a group opens only when an action is registered.
        #expect(panel.simulate("textsize", "15"))
        #expect(panel.simulate("textsize", "13"))  // a real change: registers no undo either today
        #expect(panel.simulate("textsize", "13"))
        #expect(undo.undoActionName == String(localized: "Use as Defaults"))
        undo.undo()
        #expect(store.appDefaults[.list].isEmpty)
    }

    // MARK: The rule itself

    /// Every option is compared: set to the value shown, it goes back to what the folder had;
    /// set to another value, it is kept.
    @Test func keepingOnlyRealChangesComparesEveryOption() throws {
        let shown = FolderViewSettings(own: FolderViewOverrides(), defaults: [])
        let other = ListColumn.allCases.first { $0 != .name && shown.column($0) != nil }!
        let otherShown = try #require(shown.column(other))
        var sameAsShown: [(String, (inout FolderViewOverrides) -> Void)] = [
            ("layout", { $0.layout = shown.layout }),
            ("sort", {
                $0.sortKey = shown.sortKey
                $0.sortAscending = shown.sortAscending
            }),
            ("thumbnailSize", { $0.thumbnailSize = shown.thumbnailSize }),
            ("textSize", { $0.textSize = shown.textSize }),
            ("iconSize", { $0.iconSize = shown.iconSize }),
            ("useRelativeDates", { $0.useRelativeDates = shown.useRelativeDates }),
            ("showIconPreview", { $0.showIconPreview = shown.showIconPreview }),
            ("calculateAllSizes", { $0.calculateAllSizes = shown.calculateAllSizes }),
            ("column visible", { $0.setColumn(other, visible: otherShown.isVisible) }),
            ("columnOrder", { $0.columnOrder = shown.columns.map(\.column.rawValue) }),
        ]
        if let width = otherShown.width { sameAsShown.append(("column width", { $0.setColumn(other, width: width) })) }
        for (name, change) in sameAsShown {
            var picked = FolderViewOverrides()
            change(&picked)
            #expect(!picked.isEmpty, "\(name) set nothing")
            #expect(picked.keepingOnlyRealChanges(from: FolderViewOverrides(), defaults: []).isEmpty, "\(name)")
        }
        let real: [(String, (inout FolderViewOverrides) -> Void)] = [
            ("layout", { $0.layout = shown.layout == .list ? .thumbnails : .list }),
            ("sort", {
                $0.sortKey = shown.sortKey
                $0.sortAscending = !shown.sortAscending
            }),
            ("thumbnailSize", { $0.thumbnailSize = shown.thumbnailSize + 32 }),
            ("textSize", { $0.textSize = shown.textSize + 1 }),
            ("iconSize", { $0.iconSize = shown.iconSize == 16 ? 32 : 16 }),
            ("useRelativeDates", { $0.useRelativeDates = !shown.useRelativeDates }),
            ("showIconPreview", { $0.showIconPreview = !shown.showIconPreview }),
            ("calculateAllSizes", { $0.calculateAllSizes = !shown.calculateAllSizes }),
            ("column visible", { $0.setColumn(other, visible: !otherShown.isVisible) }),
            ("column width", { $0.setColumn(other, width: (otherShown.width ?? 100) + 20) }),
            ("columnOrder", { $0.columnOrder = shown.columns.map(\.column.rawValue).reversed() }),
        ]
        for (name, change) in real {
            var picked = FolderViewOverrides()
            change(&picked)
            #expect(picked.keepingOnlyRealChanges(from: FolderViewOverrides(), defaults: []) == picked, "\(name)")
        }
        // The window size and unknown keys are no view options: left as the change has them.
        var sized = FolderViewOverrides()
        sized.windowWidth = 900
        sized.windowHeight = 600
        #expect(sized.keepingOnlyRealChanges(from: FolderViewOverrides(), defaults: []) == sized)
    }

    /// Every stored option of `FolderViewOverrides` is one the rule compares, or one it leaves
    /// alone on purpose. An option added later fails here until the rule compares it.
    @Test func everyViewOptionIsFiltered() {
        let compared: Set<String> = [
            "layout", "sortKey", "sortAscending", "thumbnailSize", "textSize", "iconSize", "useRelativeDates",
            "showIconPreview", "calculateAllSizes", "columns", "columnOrder",
        ]
        let leftAlone: Set<String> = ["windowWidth", "windowHeight", "unknown"]
        let stored = Set(Mirror(reflecting: FolderViewOverrides()).children.compactMap(\.label))
        #expect(stored == compared.union(leftAlone))
        #expect(Set(FolderViewOverrides.CodingKeys.allCases.map(\.rawValue)).isSubset(of: compared.union(leftAlone)))
    }

    /// A pick made while Apply to Subfolders writes is filtered again when it is made again on
    /// the row the batch left: P/a owned icons 32 and the user picked 16; Apply then removed
    /// P/a's icon size, so 16 is what P/a shows, and the pick pins nothing.
    @Test func pickDuringABatchIsFilteredWhenMadeAgain() async throws {
        try scratch.makeFolder("P/a")
        let store = try FolderSettingsStore(databaseURL: scratch.root.appendingPathComponent("settings.sqlite"))
        let p = try scratch.identity("P")
        let a = try scratch.identity("P/a")
        store.update(p) {
            $0.sortKey = .size
            $0.sortAscending = false
        }
        store.update(a) { $0.iconSize = 32 }
        let target = SubfolderTarget(path: a.key.path, inode: a.inode, parentInode: p.inode, name: "a")
        let apply = Task { try await store.applyViewOptions(store.overrides(for: p), to: [target], on: p) }
        while !store.isWritingBatch { await Task.yield() }
        store.userChose(a) { $0.iconSize = 16 }
        #expect(store.settings(for: a).iconSize == 16)
        _ = try await apply.value
        await store.waitUntilBatchesEnd()
        store.discardCache()
        let own = store.overrides(for: a)
        #expect(own.iconSize == nil)
        #expect(own.sortKey == .size)
    }

    /// Restore to Defaults is no pick: a value the folder owns that equals the default is
    /// removed all the same.
    @Test func restoreToDefaultsStillRemovesAnOwnedValueEqualToTheDefault() async throws {
        try scratch.makeFolder("A")
        let store = try FolderSettingsStore(databaseURL: nil)
        let folder = try scratch.identity("A")
        let builtIn = FolderViewSettings(own: FolderViewOverrides(), defaults: []).textSize
        store.update(folder) { $0.textSize = builtIn }
        #expect(store.overrides(for: folder).textSize == builtIn)
        let controller = try await window(store, at: "A")
        defer { controller.close() }
        controller.userRestoredDefaults()
        #expect(store.overrides(for: folder).textSize == nil)
        #expect(store.storedFolderCount == 0)
    }
}
