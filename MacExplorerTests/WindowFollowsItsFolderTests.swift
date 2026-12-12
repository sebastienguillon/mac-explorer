import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// A window follows its folder when renamed or moved on APFS/HFS+, shows a replacement when
/// swapped at the same path, and navigates to the nearest enclosing folder when deleted or trashed.
@Suite("Window follows its folder", .serialized)
@MainActor
struct WindowFollowsItsFolderTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
        try scratch.makeFolder("t/X/sub")
        for index in 1...5 { try scratch.makeFile("t/X/f\(index).txt", bytes: 1) }
    }

    private func window(at relative: String) async throws -> BrowserWindowController {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: try scratch.identity(relative).url))
        #expect(await eventually { !controller.isBusy && controller.fileArea.displayedNodes.count == 6 })
        return controller
    }

    private func path(_ relative: String) throws -> String { try scratch.identity(relative).path }

    private func shows(_ controller: BrowserWindowController, _ relative: String, count: Int = 6) async -> Bool {
        guard let expected = try? path(relative) else { return false }
        return await eventually {
            controller.folder?.path == expected && controller.isWatchingFolder && !controller.isBusy
                && controller.fileArea.displayedNodes.count == count
        }
    }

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

    @Test func folderMadeAgainAtItsPathIsFollowedLater() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        #expect(controller.navigate(to: try scratch.identity("t/X").url))
        #expect(await shows(controller, "t/X", count: 6))

        try FileManager.default.removeItem(at: scratch.url("t/X"))
        try scratch.makeFolder("t/X")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/X", count: 0))

        controller.userChanged { $0.textSize = 15 }
        try scratch.move("t/X", to: "t/W")
        controller.folderMayHaveChangedForTesting()
        #expect(await shows(controller, "t/W", count: 0))
        #expect(store.overrides(for: try scratch.identity("t/W")).textSize == 15)
        #expect(store.storedFolderCount == 1)
    }
}
