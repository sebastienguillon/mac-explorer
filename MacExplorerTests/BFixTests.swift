import AppKit
import Foundation
import Testing

@testable import MacExplorer

/// Names and kinds as Finder shows them.
@Suite("File entries")
struct FileEntryTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    @Test func kindIsFindersKindForEachItem() async throws {
        let fileManager = FileManager.default
        try scratch.makeFolder("Folder")
        try scratch.makeFolder("Doc.rtfd")
        try Data("{\\rtf1 hi}".utf8).write(to: scratch.root.appendingPathComponent("Doc.rtfd/TXT.rtf"))
        for name in ["a.txt", "b.txt", "c.png", "d.zip", "noext", "e.sh", "f.sh", "g.unknownext"] {
            try scratch.makeFile(name, bytes: 4)
        }
        try fileManager.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: scratch.root.appendingPathComponent("f.sh").path)
        try fileManager.createSymbolicLink(
            at: scratch.root.appendingPathComponent("link"), withDestinationURL: scratch.root.appendingPathComponent("a.txt"))
        let bookmark = try scratch.root.appendingPathComponent("a.txt").bookmarkData(
            options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: scratch.root.appendingPathComponent("alias"))

        let entries = try await FolderLoader.load(scratch.root)
        #expect(entries.count == 12)
        for entry in entries {
            // Each file asked on its own gives the same kind as the listing, which asks once per type.
            let own = try entry.url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription
            #expect(entry.kind == own, "\(entry.name)")
            #expect(!entry.kind.isEmpty, "\(entry.name)")
        }
        let link = try #require(entries.first { $0.name == "link" })
        let alias = try #require(entries.first { $0.name == "alias" })
        #expect(link.kind == alias.kind)
    }

    @Test func colonOnDiskIsShownAsSlash() throws {
        try scratch.makeFile("2025:2026", bytes: 1)
        let url = scratch.root.appendingPathComponent("2025:2026")
        let entry = FileEntry(url: url, values: try url.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        #expect(entry.name == "2025:2026")
        #expect(entry.displayName == "2025/2026")
    }

    @Test func volumeRootShowsTheVolumeName() throws {
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let entry = FileEntry(url: root, values: try root.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let volumeName = try root.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName
        #expect(entry.displayName == volumeName)
        #expect(entry.displayName != "/")
    }

    @Test func dropBoxIsTranslated() {
        #expect(DisplayNames.name(forPath: NSHomeDirectory() + "/Public/Drop Box") == String(localized: "Drop Box"))
    }
}

@Suite("Thumbnails layout")
struct ThumbnailLayoutTests {
    @Test func typeSelectIgnoresCaseAndAccents() {
        #expect(ThumbnailViewController.name("README.md", startsWith: "rea"))
        #expect(ThumbnailViewController.name("Écran 1.png", startsWith: "ecr"))
        #expect(ThumbnailViewController.name("écran", startsWith: "ÉC"))
        #expect(!ThumbnailViewController.name("Bread", startsWith: "rea"))
        #expect(!ThumbnailViewController.name("Re", startsWith: "rea"))
    }

    @Test func typeSelectTakesPrintableKeysOnly() {
        let none: NSEvent.ModifierFlags = []
        #expect(FileCollectionView.isTypeSelect("a", modifiers: none, continuing: false))
        #expect(FileCollectionView.isTypeSelect("É", modifiers: .shift, continuing: false))
        #expect(!FileCollectionView.isTypeSelect("a", modifiers: .command, continuing: false))
        #expect(!FileCollectionView.isTypeSelect("a", modifiers: .control, continuing: false))
        #expect(!FileCollectionView.isTypeSelect("\u{F700}", modifiers: .function, continuing: true))
        #expect(!FileCollectionView.isTypeSelect("\r", modifiers: none, continuing: true))
        #expect(!FileCollectionView.isTypeSelect("\t", modifiers: none, continuing: true))
        #expect(!FileCollectionView.isTypeSelect("\u{1B}", modifiers: none, continuing: true))
        #expect(!FileCollectionView.isTypeSelect("\u{7F}", modifiers: none, continuing: true))
        #expect(!FileCollectionView.isTypeSelect(" ", modifiers: none, continuing: false))
        #expect(FileCollectionView.isTypeSelect(" ", modifiers: none, continuing: true))
    }

    @Test func typingSelectsTheFirstMatchingItem() throws {
        let folder = URL(fileURLWithPath: "/tmp/typeselect", isDirectory: true)
        let nodes = ["Alpha.txt", "Bread.txt", "readme.md", "Réalité.png", "Zulu"].map { name in
            FileNode(entry: FileEntry(url: folder.appendingPathComponent(name), values: nil), parent: nil)
        }
        let thumbnails = ThumbnailViewController()
        thumbnails.display(nodes, selecting: [], scrollToTop: true)
        var changes = 0
        thumbnails.onSelectionChange = { changes += 1 }

        func type(_ characters: String, at time: TimeInterval, modifiers: NSEvent.ModifierFlags = []) throws {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: time, windowNumber: 0,
                    context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
                    keyCode: 0))
            thumbnails.collectionView.keyDown(with: event)
        }

        try type("r", at: 100)
        #expect(thumbnails.selectedNodes.map(\.name) == ["readme.md"])
        try type("E", at: 100.3)
        try type("a", at: 100.6)
        try type("l", at: 100.9)
        #expect(thumbnails.selectedNodes.map(\.name) == ["Réalité.png"])
        #expect(changes == 4)

        // After a pause, typing starts a new search.
        try type("z", at: 103)
        #expect(thumbnails.selectedNodes.map(\.name) == ["Zulu"])
        // No match: the selection stays.
        try type("q", at: 106)
        #expect(thumbnails.selectedNodes.map(\.name) == ["Zulu"])

        // "bre" typed on a French keyboard as b, r, dead ^, ê: the dead key types nothing and
        // does not restart the search.
        try type("b", at: 110)
        try type("r", at: 110.2)
        try type("", at: 110.4)
        try type("ê", at: 110.6)
        #expect(thumbnails.selectedNodes.map(\.name) == ["Bread.txt"])
        // ⌥ characters type too ([ on a French keyboard is ⌥⇧().
        #expect(FileCollectionView.isTypeSelect("[", modifiers: [.option, .shift], continuing: false))
    }

    @Test func namesWrapOntoTwoLinesAtWordBreaks() throws {
        let font = NSFont.systemFont(ofSize: 12)
        #expect(ThumbnailItemView.nameLines("short.png", font: font, width: 140) == ("short.png", nil))

        let name = "Quarterly report final version 2026.pdf"
        let (first, second) = ThumbnailItemView.nameLines(name, font: font, width: 140)
        let rest = try #require(second)
        #expect(!first.isEmpty && !first.hasSuffix(" "))
        #expect(name.hasPrefix(first))
        #expect(name.hasSuffix(rest))
        #expect(first.count + rest.count >= name.count - 1)
        #expect(name.dropFirst(first.count).first == " ", "breaks between words")

        let word = String(repeating: "x", count: 80) + ".jpg"
        let (wordFirst, wordRest) = ThumbnailItemView.nameLines(word, font: font, width: 140)
        #expect(wordFirst + (wordRest ?? "") == word)
        #expect(wordRest != nil)
    }
}

@Suite("Thumbnail requests")
struct ThumbnailRequestTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    @Test func cancelledRequestMakesAndCachesNothing() async throws {
        let url = scratch.root.appendingPathComponent("picture.png")
        let image = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try png.write(to: url)
        let entry = FileEntry(url: url, values: try url.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let cache = ThumbnailCache()

        let task = Task { await cache.thumbnail(for: entry, pointSize: 64, scale: 2) }
        task.cancel()
        #expect(await task.value == nil)

        #expect(await cache.thumbnail(for: entry, pointSize: 64, scale: 2) != nil)
        #expect(cache.cachedThumbnail(for: entry, pointSize: 64, scale: 2) != nil)
        #expect(cache.requestsInFlight == 0)
    }

    /// What a reload does: every item cancels its request and asks again at once. The request
    /// in progress goes on, so a folder that keeps changing still gets its thumbnails.
    @Test func cancelledAndAskedAgainAtOnceKeepsTheRequest() async throws {
        let url = scratch.root.appendingPathComponent("photo.png")
        let image = NSImage(size: NSSize(width: 600, height: 400), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])).write(to: url)
        let entry = FileEntry(url: url, values: try url.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let cache = ThumbnailCache()

        var waiter = Task { await cache.thumbnail(for: entry, pointSize: 256, scale: 2) }
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(10))
            waiter.cancel()
            waiter = Task { await cache.thumbnail(for: entry, pointSize: 256, scale: 2) }
            #expect(cache.requestsInFlight <= 1)
        }
        #expect(await waiter.value != nil)
        #expect(cache.requestsInFlight == 0)
    }

    @Test func requestNobodyWaitsForIsDropped() async throws {
        let url = scratch.root.appendingPathComponent("doc.png")
        let image = NSImage(size: NSSize(width: 900, height: 900), flipped: false) { rect in
            NSColor.systemGreen.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])).write(to: url)
        let entry = FileEntry(url: url, values: try url.resourceValues(forKeys: Set(FileEntry.resourceKeys)))
        let cache = ThumbnailCache()
        let task = Task { await cache.thumbnail(for: entry, pointSize: 1024, scale: 2) }
        try await Task.sleep(for: .milliseconds(2))
        task.cancel()
        #expect(await task.value == nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(cache.requestsInFlight == 0)
    }
}

/// Showing folders: what is displayed belongs to the folder shown, with the selection asked for.
@Suite("File area", .serialized)
struct FileAreaTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func makeFolder(_ name: String, files: Int) throws -> FolderIdentity {
        let folder = try scratch.makeFolder(name)
        for index in 0..<files {
            FileManager.default.createFile(atPath: folder.path + "/\(name)-\(index).txt", contents: Data(count: index % 97))
        }
        return try #require(FolderIdentity.resolve(folder))
    }

    private func waitUntilIdle(_ area: FileAreaViewController) async throws {
        let deadline = Date().addingTimeInterval(20)
        try await Task.sleep(for: .milliseconds(20))
        while area.isBusy, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!area.isBusy)
    }

    @Test func newWindowKeepsItsSelectionWhenHiddenFilesAreOff() async throws {
        let folder = try makeFolder("A", files: 200)
        let area = FileAreaViewController()
        // What building a window does with Finder's default (hidden files not shown).
        area.showHiddenFiles = false
        area.show(folder: folder, settings: .defaults, selecting: ["A-42.txt"])
        try await waitUntilIdle(area)
        #expect(area.displayedNodes.count == 200)
        #expect(area.selectedNodes.map(\.name) == ["A-42.txt"])
    }

    @Test func sortOfThePreviousFolderIsNotShown() async throws {
        let first = try makeFolder("A", files: 20_000)
        let second = try makeFolder("B", files: 8_000)
        let area = FileAreaViewController()
        area.show(folder: first, settings: .defaults, selecting: [])
        try await waitUntilIdle(area)
        #expect(area.displayedNodes.count == 20_000)

        var bySize = FolderViewSettings.defaults
        bySize.sortKey = .size
        area.apply(settings: bySize)
        await Task.yield()  // The sort of A starts.
        area.show(folder: second, settings: .defaults, selecting: ["B-7.txt"])
        try await waitUntilIdle(area)
        #expect(area.displayedNodes.count == 8_000)
        #expect(area.displayedNodes.allSatisfy { $0.name.hasPrefix("B-") })
        #expect(area.selectedNodes.map(\.name) == ["B-7.txt"])
    }

    @Test func changesDuringAReadDoNotRestartIt() async throws {
        let folder = try makeFolder("A", files: 20_000)
        let area = FileAreaViewController()
        area.show(folder: folder, settings: .defaults, selecting: [])
        // Changes reported faster than the folder can be read.
        var shownDuringChanges = false
        let end = Date().addingTimeInterval(6)
        while Date() < end {
            area.reload()
            try await Task.sleep(for: .milliseconds(25))
            if area.displayedNodes.count == 20_000 {
                shownDuringChanges = true
                break
            }
        }
        #expect(shownDuringChanges)
        try await waitUntilIdle(area)
        #expect(area.displayedNodes.count == 20_000)
    }
}

@Suite("Folder watcher", .serialized)
struct FolderWatcherTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func waitForChange(_ counter: Counter, after count: Int, seconds: Double = 3) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if counter.value > count { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return counter.value > count
    }

    final class Counter {
        var value = 0
    }

    @Test func subfolderDateChangesReloadButDeeperChangesDoNot() async throws {
        let folder = try scratch.makeFolder("W")
        let subfolder = try scratch.makeFolder("W/Sub")
        let deeper = try scratch.makeFolder("W/Sub/Deeper")
        try await Task.sleep(for: .milliseconds(300))
        let counter = Counter()
        let watcher = FolderWatcher(folder: try #require(FolderIdentity.resolve(folder)).url) { counter.value += 1 }
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // An item added in a subfolder changes the subfolder's date, which the list shows.
        FileManager.default.createFile(atPath: subfolder.path + "/new.txt", contents: Data())
        #expect(try await waitForChange(counter, after: 0))

        // Deeper changes do not touch anything listed here.
        let before = counter.value
        FileManager.default.createFile(atPath: deeper.path + "/deep.txt", contents: Data())
        #expect(!(try await waitForChange(counter, after: before, seconds: 1.5)))

        // Another item in the subfolder: a new date again.
        try await Task.sleep(for: .milliseconds(20))
        FileManager.default.createFile(atPath: subfolder.path + "/other.txt", contents: Data())
        #expect(try await waitForChange(counter, after: before))
    }
}
