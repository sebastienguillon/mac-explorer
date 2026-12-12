import Foundation
import Testing

@testable import MacExplorer

/// The per-folder rule: a folder opens with what the user chose in that folder; a folder
/// with no choice opens with the defaults (list view). No inheritance, nothing to turn on.
@Suite("Per-folder view settings")
struct FolderSettingsStoreTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    @Test func folderWithoutChoicesOpensWithTheDefaults() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let settings = store.settings(for: try scratch.identity("A"))
        #expect(settings == .defaults)
        #expect(settings.layout == .list)
    }

    @Test func readingFoldersStoresNothing() throws {
        let store = try openStore()
        for index in 0..<20 {
            try scratch.makeFolder("F\(index)")
            _ = store.settings(for: try scratch.identity("F\(index)"))
        }
        #expect(store.storedFolderCount == 0)
    }

    @Test func eachFolderKeepsItsOwnLayoutAcrossLaunches() throws {
        for name in ["A", "B", "C"] { try scratch.makeFolder(name) }
        do {
            let store = try openStore()
            store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
            store.update(try scratch.identity("C")) { $0.layout = .list }
            store.close()
        }
        let store = try openStore()
        #expect(store.settings(for: try scratch.identity("A")).layout == .thumbnails)
        #expect(store.settings(for: try scratch.identity("B")).layout == .list)
        #expect(store.settings(for: try scratch.identity("C")).layout == .list)
        #expect(store.storedFolderCount == 2)
    }

    @Test func switchingBackToListIsAChoiceToo() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let folder = try scratch.identity("A")
        store.update(folder) { $0.layout = .thumbnails }
        store.update(folder) { $0.layout = .list }
        #expect(store.overrides(for: folder).layout == .list)
        #expect(store.storedFolderCount == 1)
    }

    @Test func subfoldersDoNotInheritTheirParentsChoice() throws {
        try scratch.makeFolder("Parent/Child")
        let store = try openStore()
        store.update(try scratch.identity("Parent")) {
            $0.layout = .thumbnails
            $0.sortKey = .size
        }
        let child = store.settings(for: try scratch.identity("Parent/Child"))
        #expect(child == .defaults)
    }

    @Test func onlyTheOptionsTheUserChangedAreStored() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let folder = try scratch.identity("A")
        store.update(folder) { $0.layout = .thumbnails }
        let stored = store.overrides(for: folder)
        #expect(stored.layout == .thumbnails)
        #expect(stored.sortKey == nil)
        #expect(stored.thumbnailSize == nil)
        #expect(store.settings(for: folder).sortKey == FolderViewSettings.defaults.sortKey)
    }

    @Test func clearingEveryChoiceRemovesTheRow() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let folder = try scratch.identity("A")
        store.update(folder) { $0.layout = .thumbnails }
        store.set(FolderViewOverrides(), for: folder)
        #expect(store.storedFolderCount == 0)
        #expect(store.settings(for: folder) == .defaults)
    }

    @Test func aChangeNotifiesWithTheFolderKey() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let folder = try scratch.identity("A")
        var received: [FolderKey] = []
        let token = NotificationCenter.default.addObserver(
            forName: FolderSettingsStore.didChangeNotification, object: store, queue: nil
        ) { note in
            if let key = note.userInfo?[FolderSettingsStore.keyUserInfoKey] as? FolderKey {
                MainActor.assumeIsolated { received.append(key) }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        store.update(folder) { $0.layout = .thumbnails }
        store.update(folder) { $0.layout = .thumbnails }  // no change, no notification
        #expect(received == [folder.key])
    }

    @Test func sameFolderReachedByDifferentPathsSharesItsSettings() throws {
        try scratch.makeFolder("Real")
        try FileManager.default.createSymbolicLink(at: scratch.url("Link"), withDestinationURL: scratch.url("Real"))
        let store = try openStore()
        store.update(try scratch.identity("Real")) { $0.layout = .thumbnails }
        #expect(store.settings(for: try scratch.identity("Link")).layout == .thumbnails)
        // The volume is case-insensitive here, so "real" names the same folder.
        #expect(store.settings(for: try scratch.identity("real")).layout == .thumbnails)
    }

    @Test func renamedFolderKeepsItsSettingsAndItsSubfoldersSettings() throws {
        try scratch.makeFolder("Old/Sub")
        do {
            let store = try openStore()
            store.update(try scratch.identity("Old")) { $0.layout = .thumbnails }
            store.update(try scratch.identity("Old/Sub")) { $0.sortKey = .size }
            store.close()
        }
        try scratch.move("Old", to: "New")
        let store = try openStore()
        #expect(store.settings(for: try scratch.identity("New")).layout == .thumbnails)
        #expect(store.settings(for: try scratch.identity("New/Sub")).sortKey == .size)
        #expect(store.storedFolderCount == 2)
    }

    @Test func movedFolderKeepsItsSettings() throws {
        try scratch.makeFolder("A")
        try scratch.makeFolder("Elsewhere")
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        try scratch.move("A", to: "Elsewhere/A")
        #expect(store.settings(for: try scratch.identity("Elsewhere/A")).layout == .thumbnails)
    }

    @Test func folderMadeAgainAtTheSamePathDoesNotInheritDeletedSettings() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        try FileManager.default.removeItem(at: scratch.url("A"))
        try scratch.makeFolder("A")
        store.discardCache()
        #expect(store.settings(for: try scratch.identity("A")).layout == .list)
    }

    @Test func unreadableOptionsAreSkippedNotTheWholeFolder() throws {
        let json = #"{"layout":"columns","sortKey":"size","thumbnailSize":"big"}"#
        let overrides = try JSONDecoder().decode(FolderViewOverrides.self, from: Data(json.utf8))
        #expect(overrides.layout == nil)
        #expect(overrides.sortKey == .size)
        #expect(overrides.thumbnailSize == nil)
    }

    @Test func sortDirectionStartsLikeFinderForEachColumn() {
        var overrides = FolderViewOverrides()
        overrides.sortKey = .size
        #expect(FolderViewSettings(overrides).sortAscending == false)
        overrides.sortKey = .kind
        #expect(FolderViewSettings(overrides).sortAscending == true)
        overrides.sortAscending = false
        #expect(FolderViewSettings(overrides).sortAscending == false)
    }
}

@Suite("Folder identity")
struct FolderIdentityTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    @Test func missingFolderHasNoIdentity() {
        #expect(FolderIdentity.resolve(scratch.url("Missing")) == nil)
    }

    @Test func pathsAreCanonical() throws {
        try scratch.makeFolder("Mixed Case")
        let identity = try scratch.identity("mixed case")
        // The temporary directory is under /var, which is a symbolic link to /private/var.
        #expect(identity.path.hasPrefix("/private/var/"))
        #expect(identity.path.hasSuffix("/Mixed Case"))
        #expect(identity.key.volume == "boot")
        #expect(identity.key.path == String(identity.path.dropFirst()))
    }

    @Test func firmlinkedDataVolumePathFoldsOntoTheUsualPath() throws {
        let home = try #require(FolderIdentity.resolve(FileManager.default.homeDirectoryForCurrentUser))
        let viaData = try #require(FolderIdentity.resolve(URL(fileURLWithPath: "/System/Volumes/Data" + home.path)))
        #expect(viaData.key == home.key)
        #expect(viaData.path == home.path)
    }
}

@Suite("Folder listing and sorting")
struct FileSorterTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
        try scratch.makeFolder("Alpha")
        try scratch.makeFile("file10", bytes: 10)
        try scratch.makeFile("file2", bytes: 2_000)
        try scratch.makeFile("File1", bytes: 1)
        try scratch.makeFile(".hidden", bytes: 5)
    }

    private func entries() async throws -> [FileEntry] {
        try await FolderLoader.load(scratch.root).filter { $0.name != "settings.sqlite" }
    }

    @Test func namesSortLikeFinder() async throws {
        let sorted = FileSorter.sorted(try await entries(), by: .name, ascending: true).map(\.name)
        #expect(sorted == [".hidden", "Alpha", "File1", "file2", "file10"])
    }

    @Test func foldersHaveNoSizeAndComeLastWhenLargestFirst() async throws {
        let entries = try await entries()
        #expect(entries.first { $0.name == "Alpha" }?.size == nil)
        let sorted = FileSorter.sorted(entries, by: .size, ascending: false).map(\.name)
        #expect(sorted == ["file2", "file10", ".hidden", "File1", "Alpha"])
    }

    @Test func hiddenFilesAreMarked() async throws {
        let entries = try await entries()
        #expect(entries.first { $0.name == ".hidden" }?.isHidden == true)
        #expect(entries.first { $0.name == "file2" }?.isHidden == false)
    }
}
