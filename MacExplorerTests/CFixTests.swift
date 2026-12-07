import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// Places named from outside the file view (typed paths, items opened from the Dock or
/// Finder), history, and window placement.
@Suite("Window and app")
struct CFixTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func canonical(_ url: URL) -> String? {
        FolderIdentity.canonicalPath(of: url)
    }

    /// The folder a destination browses, or nil for an item to reveal.
    private func folderPath(_ destination: BrowserWindowController.Destination?) -> String? {
        guard case .folder(let url) = destination else { return nil }
        return canonical(url)
    }

    /// The folder and name of an item to reveal, or nil for a folder to browse.
    private func revealed(_ destination: BrowserWindowController.Destination?) -> (folder: String?, name: String)? {
        guard case .item(let folder, let name) = destination else { return nil }
        return (canonical(folder), name)
    }

    // MARK: Links and aliases

    @Test func symbolicLinkToAFolderOpensTheFolder() throws {
        let folder = try scratch.makeFolder("Real")
        let link = scratch.url("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let destination = BrowserWindowController.destination(of: link)
        #expect(folderPath(destination) == canonical(folder))
    }

    @Test func finderAliasToAFolderOpensTheFolder() throws {
        let folder = try scratch.makeFolder("Real")
        let alias = scratch.root.appendingPathComponent("Alias")
        let data = try folder.bookmarkData(options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(data, to: alias)
        let destination = BrowserWindowController.destination(of: alias)
        #expect(folderPath(destination) == canonical(folder))
    }

    @Test func symbolicLinkToAFileIsRevealedItself() throws {
        try scratch.makeFile("Report.pdf", bytes: 1)
        let link = scratch.root.appendingPathComponent("Shortcut")
        let file = scratch.root.appendingPathComponent("Report.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let item = try #require(revealed(BrowserWindowController.destination(of: link)))
        #expect(item.folder == canonical(scratch.root))
        #expect(item.name == "Shortcut")
    }

    @Test func linkToNothingIsRevealed() throws {
        let link = scratch.root.appendingPathComponent("Dangling")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        let item = try #require(revealed(BrowserWindowController.destination(of: link)))
        #expect(item.name == "Dangling")
    }

    @Test func packageIsRevealedNotBrowsed() throws {
        try scratch.makeFolder("Tool.app/Contents")
        let item = try #require(revealed(BrowserWindowController.destination(of: scratch.url("Tool.app"))))
        #expect(item.name == "Tool.app")
    }

    @Test func nothingThereHasNoDestination() {
        #expect(BrowserWindowController.destination(of: scratch.url("Missing")) == nil)
    }

    // MARK: Typed paths

    @Test func fileTypedInAnotherCaseIsSelectedUnderItsOwnName() throws {
        try scratch.makeFile("Report.pdf", bytes: 1)
        let typed = scratch.root.path + "/REPORT.pdf"
        let item = try #require(revealed(BrowserWindowController.destination(ofTypedPath: typed, relativeTo: nil)))
        #expect(item.name == "Report.pdf")
    }

    @Test func spacesThatArePartOfANameAreKept() throws {
        try scratch.makeFolder("Notes ")
        try scratch.makeFolder("Notes")
        let root = scratch.root.path
        let withSpace = BrowserWindowController.destination(ofTypedPath: root + "/Notes \n", relativeTo: nil)
        #expect(folderPath(withSpace) == canonical(scratch.url("Notes ")))
        let plain = BrowserWindowController.destination(ofTypedPath: "  " + root + "/Notes", relativeTo: nil)
        #expect(folderPath(plain) == canonical(scratch.url("Notes")))
    }

    @Test func strayEndSpacesAreIgnoredWhenNothingHasThem() throws {
        try scratch.makeFolder("Plain")
        let destination = BrowserWindowController.destination(ofTypedPath: " Plain  ", relativeTo: scratch.root)
        #expect(folderPath(destination) == canonical(scratch.url("Plain")))
    }

    @Test func blankTextGoesNowhere() {
        #expect(BrowserWindowController.destination(ofTypedPath: " \n ", relativeTo: scratch.root) == nil)
    }

    // MARK: Items opened from outside

    @Test func itemsOfOneFolderOpenOneWindowWithAllSelected() throws {
        try scratch.makeFolder("Notes")
        for name in ["a.txt", "b.txt", "c.txt"] { try scratch.makeFile("Notes/\(name)", bytes: 1) }
        try scratch.makeFolder("Other")
        let notes = scratch.root.appendingPathComponent("Notes")
        let windows = AppDelegate.windowsToOpen(for: [
            notes.appendingPathComponent("a.txt"), scratch.url("Other"), notes.appendingPathComponent("c.txt"),
            // The same folder through /var's link to /private/var.
            URL(fileURLWithPath: canonical(notes)! + "/b.txt"),
        ])
        #expect(windows.count == 2)
        #expect(canonical(windows[0].folder) == canonical(notes))
        #expect(windows[0].selection == ["a.txt", "b.txt", "c.txt"])
        #expect(canonical(windows[1].folder) == canonical(scratch.url("Other")))
        #expect(windows[1].selection.isEmpty)
    }

    // MARK: History

    @Test func droppingAMissingFolderKeepsTheRestOfHistory() {
        let a = NavigationHistory.Entry(url: URL(fileURLWithPath: "/a"), selection: [])
        let b = NavigationHistory.Entry(url: URL(fileURLWithPath: "/b"), selection: [])
        let c = NavigationHistory.Entry(url: URL(fileURLWithPath: "/c"), selection: [])
        var history = NavigationHistory()
        history.visit(leaving: a)
        history.visit(leaving: b)
        // Showing c; b is gone.
        history.dropBack()
        #expect(history.back.map(\.url.path) == ["/a"])
        #expect(!history.canGoForward)
        _ = history.goBack(from: c)
        #expect(history.forward.map(\.url.path) == ["/c"])
        history.dropForward()
        #expect(!history.canGoForward)
        #expect(!history.canGoBack)
    }

    // MARK: Trash and windows

    @Test func trashesAreRecognisedByPathComponent() {
        #expect(BrowserWindowController.isInTrash("/Users/me/.Trash/Photos"))
        #expect(BrowserWindowController.isInTrash("/Volumes/USB/.Trashes/501/Photos"))
        #expect(!BrowserWindowController.isInTrash("/Users/me/.Trashed photos"))
        #expect(!BrowserWindowController.isInTrash("/Volumes/USB/Photos"))
    }

    @Test func cascadedWindowStaysOnScreen() {
        let visible = NSRect(x: 0, y: 80, width: 1440, height: 820)
        let fits = NSRect(x: 100, y: 200, width: 800, height: 500)
        #expect(BrowserWindowController.frame(fits, keptInside: visible) == fits)
        // Off the bottom and right: back to the top left corner.
        let off = NSRect(x: 700, y: 40, width: 800, height: 500)
        let kept = BrowserWindowController.frame(off, keptInside: visible)
        #expect(kept == NSRect(x: 0, y: 400, width: 800, height: 500))
        #expect(visible.contains(kept))
    }
}
