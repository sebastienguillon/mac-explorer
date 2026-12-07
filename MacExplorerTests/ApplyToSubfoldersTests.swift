import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Apply to Subfolders gives every subfolder exactly the source's own view options, as if the
/// user had chosen them there: defaults are never copied, window sizes stay, folders made later
/// use the defaults, and nothing a vanished folder left can come back over it.
@Suite("Apply to Subfolders")
@MainActor
struct ApplyToSubfoldersTests {
    let scratch: Scratch
    let home: String

    init() throws {
        scratch = try Scratch()
        home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
    }

    /// A settings file, so the batch runs on its own connection off the main thread.
    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    private func targets(of source: FolderIdentity, includeHidden: Bool = false) throws -> [SubfolderTarget] {
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        let scan = try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: includeHidden, policy: policy, cancel: CancelFlag(),
                found: ProgressCounter()))
        return scan.targets
    }

    /// Apply as the window does it: the source's own record, read now.
    @discardableResult
    private func apply(_ store: FolderSettingsStore, from relative: String) async throws -> ApplyRecord {
        let source = try scratch.identity(relative)
        return try await store.applyViewOptions(store.overrides(for: source), to: targets(of: source), on: source)
    }

    /// Every row, as stored: settings by path.
    private func rows() throws -> [String: String] {
        Dictionary(try rowList(), uniquingKeysWith: { first, _ in first })
    }

    /// Every row, as stored: (path, settings).
    private func rowList() throws -> [(String, String)] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT path, settings FROM folder_views", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        var result: [(String, String)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append(
                (String(cString: sqlite3_column_text(statement, 0)), String(cString: sqlite3_column_text(statement, 1))))
        }
        return result
    }

    private func thumbnailsSortedBySize() -> FolderViewOverrides {
        var source = FolderViewOverrides()
        source.layout = .thumbnails
        source.sortKey = .size
        source.sortAscending = false
        return source
    }

    // MARK: What Apply gives

    @Test func applyGivesSubfoldersTheSourcesOwnChoicesOnly() async throws {
        try scratch.makeFolder("A/x/y")
        try scratch.makeFolder("A/z")
        let store = try openStore()
        // Defaults that differ from the built-in values: never copied into any folder.
        var defaults = FolderViewOverrides()
        defaults.textSize = 15
        defaults.calculateAllSizes = true
        store.setAppDefaults(defaults, for: .list)
        var thumbnailDefaults = FolderViewOverrides()
        thumbnailDefaults.thumbnailSize = 300
        store.setAppDefaults(thumbnailDefaults, for: .thumbnails)

        let a = try scratch.identity("A")
        store.update(a) {
            $0.layout = .thumbnails
            $0.sortKey = .size
            $0.sortAscending = false
            $0.setColumn(.kind, visible: false)
        }
        // A subfolder's own choices of other options are replaced, not merged.
        store.update(try scratch.identity("A/x")) {
            $0.iconSize = 32
            $0.thumbnailSize = 64
        }

        let record = try await apply(store, from: "A")
        #expect(record.targets.count == 3)
        var expected = thumbnailsSortedBySize()
        expected.setColumn(.kind, visible: false)
        for relative in ["A/x", "A/x/y", "A/z"] {
            let folder = try scratch.identity(relative)
            #expect(store.overrides(for: folder) == expected, "\(relative)")
            #expect(store.settings(for: folder).textSize == 15)  // the defaults still show through
        }
        // A new store reads the same rows: nothing is held only in memory.
        store.close()
        let reopened = try openStore()
        for relative in ["A/x", "A/x/y", "A/z"] {
            #expect(reopened.overrides(for: try scratch.identity(relative)) == expected, "\(relative)")
        }
        #expect(reopened.storedFolderCount == 4)
    }

    @Test func applyKeepsEachSubfoldersWindowSize() async throws {
        try scratch.makeFolder("A/x/y")
        let store = try openStore()
        store.update(try scratch.identity("A")) {
            $0.layout = .thumbnails
            $0.windowWidth = 1000
            $0.windowHeight = 800
        }
        store.update(try scratch.identity("A/x")) {
            $0.textSize = 11
            $0.windowWidth = 700
            $0.windowHeight = 500
        }
        try await apply(store, from: "A")

        var x = FolderViewOverrides()
        x.layout = .thumbnails
        x.windowWidth = 700
        x.windowHeight = 500
        #expect(store.overrides(for: try scratch.identity("A/x")) == x)
        var y = FolderViewOverrides()
        y.layout = .thumbnails
        #expect(store.overrides(for: try scratch.identity("A/x/y")) == y)  // no window size of the source's
    }

    @Test func folderCreatedAfterApplyUsesTheDefaults() async throws {
        try scratch.makeFolder("A/x")
        let store = try openStore()
        var defaults = FolderViewOverrides()
        defaults.textSize = 12
        store.setAppDefaults(defaults, for: .list)
        store.update(try scratch.identity("A")) { $0.iconSize = 32 }
        try await apply(store, from: "A")

        try scratch.makeFolder("A/new")
        try scratch.makeFolder("A/x/new")
        for relative in ["A/new", "A/x/new"] {
            let folder = try scratch.identity(relative)
            #expect(store.overrides(for: folder).isEmpty)
            #expect(store.settings(for: folder) == store.defaultSettings(for: .list))
        }
        #expect(store.storedFolderCount == 2)
    }

    /// A source without choices of its own resets its subfolders: their rows go, and a
    /// subfolder made again where a deleted one had choices shows the defaults too.
    @Test func applyFromAFolderWithoutChoicesResetsSubfolders() async throws {
        try scratch.makeFolder("A/x/y")
        try scratch.makeFolder("A/z")
        do {
            let store = try openStore()
            store.update(try scratch.identity("A/x")) { $0.textSize = 11 }
            store.update(try scratch.identity("A/x/y")) { $0.layout = .thumbnails }
            store.update(try scratch.identity("A/z")) { $0.sortKey = .kind }
            store.close()
        }
        // z is deleted and made again, and not shown before Apply: its predecessor's row waits
        // to be adopted.
        try FileManager.default.removeItem(at: scratch.url("A/z"))
        try scratch.makeFolder("A/z")

        let store = try openStore()
        let record = try await apply(store, from: "A")
        #expect(record.deleted.count == 3)
        #expect(record.settled == 1)
        #expect(store.storedFolderCount == 0)
        for relative in ["A/x", "A/x/y", "A/z"] {
            #expect(store.settings(for: try scratch.identity(relative)) == .defaults, "\(relative)")
        }
        store.close()
        let reopened = try openStore()
        #expect(reopened.settings(for: try scratch.identity("A/z")) == .defaults)
        #expect(try rows().isEmpty)
    }

    // MARK: Pending adoptions (mirrors critique-rule-fidelity/orphan)

    /// N/w had its own layout; w was deleted and made again, and not shown since.
    private func makePendingAdoption() throws {
        try scratch.makeFolder("N/w")
        do {
            let store = try openStore()
            store.update(try scratch.identity("N/w")) { $0.layout = .thumbnails }
            store.close()
        }
        try FileManager.default.removeItem(at: scratch.url("N/w"))
        try scratch.makeFolder("N/w")
    }

    @Test func applyWinsOverAPendingAdoption() async throws {
        // (1) An empty source: the orphan goes, and w opens with the defaults, now and later.
        try makePendingAdoption()
        let store = try openStore()
        let record = try await apply(store, from: "N")
        #expect(record.settled == 1)
        #expect(store.storedFolderCount == 0)
        let w = try scratch.identity("N/w")
        #expect(store.settings(for: w) == .defaults)
        store.close()
        #expect(try openStore().settings(for: w) == .defaults)
    }

    @Test func applyWinsOverAPendingAdoptionWithASource() async throws {
        // (2) A source with a choice: one row for w's place, and once w is restored to the
        // defaults nothing left can come back after a relaunch.
        try makePendingAdoption()
        let store = try openStore()
        store.update(try scratch.identity("N")) { $0.sortKey = .kind }
        let record = try await apply(store, from: "N")
        #expect(record.settled == 1)
        let w = try scratch.identity("N/w")
        #expect(try rowList().filter { $0.0 == w.key.path }.count == 1)
        #expect(store.settings(for: w).sortKey == .kind)
        #expect(store.settings(for: w).layout == .list)
        store.update(w) { $0 = $0.restoring(.list) }
        store.close()
        let reopened = try openStore()
        #expect(reopened.settings(for: w).layout == .list)
        #expect(reopened.settings(for: w) == .defaults)
    }

    @Test func undoOfApplyBringsAPendingAdoptionBack() async throws {
        // (3) Undo of (1): the orphan is back, and w adopts it again, as before Apply.
        try makePendingAdoption()
        let store = try openStore()
        let record = try await apply(store, from: "N")
        try await store.revert(record)
        let w = try scratch.identity("N/w")
        #expect(store.settings(for: w).layout == .thumbnails)
        store.close()
        #expect(try openStore().settings(for: w).layout == .thumbnails)
    }

    // MARK: How Apply writes

    @Test func applyPostsOneKeylessNotification() async throws {
        try scratch.makeFolder("A/x/y")
        try scratch.makeFolder("A/z")
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        let counter = NotificationCounter(store)
        try await apply(store, from: "A")
        #expect(counter.keys.count == 1)
        #expect(counter.keys.first == .some(nil))
    }

    @Test func applyIsOneTransaction() async throws {
        for name in ["a", "b", "c", "d", "e"] { try scratch.makeFolder("A/\(name)") }
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        store.update(try scratch.identity("A/a")) { $0.textSize = 11 }
        let before = try rows()
        // The third new row fails: the two before it, and the update, must not stay.
        let limit = before.count + 2
        store.batchHooks = SettingsBatchWriter.Hooks(connectionOpened: { connection in
            try connection.execute(
                """
                CREATE TEMP TRIGGER fail_apply BEFORE INSERT ON main.folder_views
                WHEN (SELECT count(*) FROM main.folder_views) >= \(limit)
                BEGIN SELECT RAISE(ABORT, 'test'); END
                """)
        })
        await #expect(throws: (any Error).self) { try await apply(store, from: "A") }
        #expect(try rows() == before)
        #expect(store.overrides(for: try scratch.identity("A/a")).textSize == 11)
        #expect(store.overrides(for: try scratch.identity("A/b")).isEmpty)
        #expect(!store.isWritingBatch)
        // The next Apply, without the failure, writes everything.
        store.batchHooks = nil
        try await apply(store, from: "A")
        #expect(store.storedFolderCount == 6)
    }

    /// Pauses the store's next batches just before their commit: `paused` is set when one is
    /// there, and each `resume.signal()` lets one commit.
    private func pauseBeforeCommit(_ store: FolderSettingsStore) -> (paused: CancelFlag, resume: DispatchSemaphore) {
        let paused = CancelFlag()
        let resume = DispatchSemaphore(value: 0)
        store.batchHooks = SettingsBatchWriter.Hooks(beforeCommit: {
            paused.set()
            resume.wait()
        })
        return (paused, resume)
    }

    private func waitFor(_ flag: CancelFlag) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !flag.isSet, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(flag.isSet)
    }

    /// A choice made while Apply writes shows at once, and is made again once Apply commits, on
    /// what Apply wrote: it wins for the option the user changed, and the subfolder keeps
    /// Apply's other options.
    @Test func applyQueuesUserWritesUntilCommit() async throws {
        try scratch.makeFolder("A/x")
        try scratch.makeFolder("A/y")
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        let (paused, resume) = pauseBeforeCommit(store)
        let x = try scratch.identity("A/x")
        let source = store.overrides(for: try scratch.identity("A"))
        let found = try targets(of: try scratch.identity("A"))
        let task = Task { try await store.applyViewOptions(source, to: found, on: try scratch.identity("A")) }
        try await waitFor(paused)
        #expect(store.isWritingBatch)

        let counter = NotificationCounter(store)
        store.update(x) { $0.textSize = 9 }
        #expect(store.overrides(for: x).textSize == 9)  // shown at once
        #expect(counter.keys == [x.key])
        #expect(try rows()[x.key.path] == nil)  // not written yet
        resume.signal()
        _ = try await task.value

        var expected = FolderViewOverrides()
        expected.layout = .thumbnails
        expected.textSize = 9
        #expect(store.overrides(for: x) == expected)
        // The queued write is written (and told) first, then every window applies again.
        #expect(counter.keys == [x.key, x.key, nil])
        store.close()
        let reopened = try openStore()
        #expect(reopened.overrides(for: x) == expected)
        #expect(reopened.overrides(for: try scratch.identity("A/y")).layout == .thumbnails)
    }

    /// While Apply writes, a subfolder that would take a vanished folder's row shows that row's
    /// options. A choice made there then is made on what Apply gave the subfolder, never on the
    /// vanished folder's options, which Apply settled.
    @Test func choiceDuringApplyIsNotMadeOnAVanishedFoldersOptions() async throws {
        try makePendingAdoption()  // N/w's predecessor chose thumbnails
        let store = try openStore()
        let n = try scratch.identity("N")
        store.update(n) {
            $0.sortKey = .kind
            $0.sortAscending = true
        }
        let (paused, resume) = pauseBeforeCommit(store)
        let source = store.overrides(for: n)
        let found = try targets(of: n)
        let task = Task { try await store.applyViewOptions(source, to: found, on: n) }
        try await waitFor(paused)
        let w = try scratch.identity("N/w")
        store.update(w) { $0.textSize = 15 }
        resume.signal()
        #expect(try await task.value.settled == 1)

        var expected = FolderViewOverrides()
        expected.sortKey = .kind
        expected.sortAscending = true
        expected.textSize = 15
        #expect(store.overrides(for: w) == expected)
        store.close()
        #expect(try openStore().overrides(for: w) == expected)
    }

    /// The same during an undo of Apply: the choice is made on the subfolder as the undo left
    /// it, so Apply's options do not come back with it.
    @Test func choiceDuringUndoOfApplyKeepsOnlyTheUsersChange() async throws {
        try scratch.makeFolder("A/x")
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        let record = try await apply(store, from: "A")
        let (paused, resume) = pauseBeforeCommit(store)
        let task = Task { try await store.revert(record) }
        try await waitFor(paused)
        let x = try scratch.identity("A/x")
        store.update(x) { $0.textSize = 9 }
        resume.signal()
        try await task.value

        var expected = FolderViewOverrides()
        expected.textSize = 9
        #expect(store.overrides(for: x) == expected)
        store.close()
        #expect(try openStore().overrides(for: x) == expected)
    }

    // MARK: Undo finds Apply's rows by their folders

    /// SQLite gives the id of a removed highest row to the next new row. Undo must not take
    /// another folder's row for one Apply wrote because it has that id and the same options.
    @Test func undoOfApplyLeavesAFolderThatTookARowIDAgainAlone() async throws {
        try scratch.makeFolder("P/a")
        try scratch.makeFolder("W")
        let store = try openStore()
        let bySize: (inout FolderViewOverrides) -> Void = {
            $0.sortKey = .size
            $0.sortAscending = false
        }
        store.update(try scratch.identity("P"), bySize)
        let record = try await apply(store, from: "P")
        #expect(record.inserted.count == 1)
        // Restore to Defaults in P/a removes the highest row; W's first choice takes its id.
        store.update(try scratch.identity("P/a")) { $0 = $0.restoring(.list) }
        let w = try scratch.identity("W")
        store.update(w, bySize)
        try await store.revert(record)

        #expect(store.overrides(for: w).sortKey == .size)
        #expect(store.overrides(for: try scratch.identity("P/a")).isEmpty)
        store.close()
        #expect(try openStore().overrides(for: w).sortKey == .size)
    }

    /// The same with a row Apply replaced: undo never writes a subfolder's earlier options into
    /// another folder.
    @Test func undoOfApplyNeverWritesASubfoldersOptionsIntoAnotherFolder() async throws {
        try scratch.makeFolder("P/a")
        try scratch.makeFolder("W")
        let store = try openStore()
        let p = try scratch.identity("P")
        store.update(p) {
            $0.sortKey = .size
            $0.sortAscending = false
        }
        try await apply(store, from: "P")
        store.update(p) {
            $0.sortKey = .kind
            $0.sortAscending = true
        }
        let second = try await apply(store, from: "P")
        #expect(second.replaced.count == 1)
        store.update(try scratch.identity("P/a")) { $0 = $0.restoring(.list) }
        let w = try scratch.identity("W")
        store.update(w) {
            $0.sortKey = .kind
            $0.sortAscending = true
        }
        try await store.revert(second)

        var expected = FolderViewOverrides()
        expected.sortKey = .kind
        expected.sortAscending = true
        #expect(store.overrides(for: w) == expected)
        store.close()
        #expect(try openStore().overrides(for: w) == expected)
    }

    /// Undo of Restore to Defaults puts a subfolder's row back under a new id. The undo of
    /// Apply before it then still takes Apply's options back from that subfolder.
    @Test func undoOfRestoreThenOfApplyTakesApplysOptionsBack() async throws {
        try scratch.makeFolder("P/a")
        try scratch.makeFolder("W")
        let store = try openStore()
        store.update(try scratch.identity("P")) {
            $0.sortKey = .size
            $0.sortAscending = false
        }
        let record = try await apply(store, from: "P")
        let a = try scratch.identity("P/a")
        let applied = store.overrides(for: a)
        store.update(a) { $0 = $0.restoring(.list) }  // Restore to Defaults
        let w = try scratch.identity("W")
        store.update(w) { $0.textSize = 11 }
        store.update(a) { $0 = $0.replacingScope(.list, from: applied) }  // its undo
        try await store.revert(record)

        #expect(store.overrides(for: a).isEmpty)
        #expect(store.overrides(for: w).textSize == 11)
        #expect(store.storedFolderCount == 2)
    }

    /// A subfolder deleted and made again after Apply takes Apply's row over when it is shown
    /// (step 1). Undo still takes Apply's options back from it.
    @Test func undoOfApplyReachesASubfolderMadeAgainSince() async throws {
        try scratch.makeFolder("P/build")
        let store = try openStore()
        store.update(try scratch.identity("P")) { $0.layout = .thumbnails }
        let record = try await apply(store, from: "P")
        try FileManager.default.removeItem(at: scratch.url("P/build"))
        try scratch.makeFolder("P/build")
        let build = try scratch.identity("P/build")
        #expect(store.overrides(for: build).layout == .thumbnails)  // taken over
        try await store.revert(record)

        #expect(store.overrides(for: build).isEmpty)
        #expect(store.storedFolderCount == 1)
    }

    /// On volumes keyed by path, a folder's row is the one at its path.
    @Test func pathKeyedUndoOfApplyLeavesAFolderThatTookARowIDAgainAlone() async throws {
        try scratch.makeFolder("Card/P/a")
        try scratch.makeFolder("Card/W")
        let store = try openStore()
        let p = pathKeyed(try scratch.identity("Card/P"))
        store.update(p) { $0.layout = .thumbnails }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets(of: p), on: p)
        #expect(record.inserted.count == 1)
        store.update(pathKeyed(try scratch.identity("Card/P/a"))) { $0 = FolderViewOverrides() }
        let w = pathKeyed(try scratch.identity("Card/W"))
        store.update(w) { $0.layout = .thumbnails }
        try await store.revert(record)

        #expect(store.overrides(for: w).layout == .thumbnails)
    }

    // MARK: Volumes keyed by path: Apply's rows go with renamed subfolders

    private func bySize() -> FolderViewOverrides {
        var record = FolderViewOverrides()
        record.sortKey = .size
        record.sortAscending = false
        return record
    }

    /// A subfolder renamed as a window follows it (the window tells the store) takes its row to
    /// its new path. Undo of an earlier Apply finds that row there: it takes Apply's options
    /// back from the renamed subfolder, and never touches a folder made since at the old name,
    /// even one whose own choices read exactly as Apply's.
    @Test func pathKeyedUndoOfApplyFollowsSubfoldersRenamedSince() async throws {
        try scratch.makeFolder("Card/P/a")
        try scratch.makeFolder("Card/P/b")
        let store = try openStore()
        let p = pathKeyed(try scratch.identity("Card/P"))
        store.update(p) {
            $0.sortKey = .size
            $0.sortAscending = false
        }
        store.update(pathKeyed(try scratch.identity("Card/P/b"))) { $0.textSize = 11 }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets(of: p), on: p)
        #expect(record.inserted.count == 1 && record.replaced.count == 1)

        let a = pathKeyed(try scratch.identity("Card/P/a"))
        let b = pathKeyed(try scratch.identity("Card/P/b"))
        try scratch.move("Card/P/a", to: "Card/P/a2")
        let a2 = pathKeyed(try scratch.identity("Card/P/a2"))
        store.foldersMoved([(a, a2)])
        try scratch.move("Card/P/b", to: "Card/P/b2")
        let b2 = pathKeyed(try scratch.identity("Card/P/b2"))
        store.foldersMoved([(b, b2)])
        // New folders at the old names, each with its own choice: the same options Apply gave.
        for name in ["a", "b"] {
            try scratch.makeFolder("Card/P/" + name)
            store.update(pathKeyed(try scratch.identity("Card/P/" + name))) {
                $0.sortKey = .size
                $0.sortAscending = false
            }
        }
        try await store.revert(record)

        var earlier = FolderViewOverrides()
        earlier.textSize = 11
        func check(_ store: FolderSettingsStore) {
            #expect(store.overrides(for: a) == bySize())
            #expect(store.overrides(for: b) == bySize())
            #expect(store.overrides(for: a2).isEmpty)
            #expect(store.overrides(for: b2) == earlier)
            #expect(store.storedFolderCount == 4)  // P, the new a and b, b2
        }
        check(store)
        store.close()
        check(try openStore())  // the next launch
    }

    /// A row Apply removed comes back where its subfolder is now, not at the name it left.
    @Test func pathKeyedUndoOfApplyGivesARenamedSubfolderItsRowBack() async throws {
        try scratch.makeFolder("Card/P/c")
        let store = try openStore()
        let p = pathKeyed(try scratch.identity("Card/P"))
        store.update(p) { $0.windowWidth = 640 }  // no view options: Apply removes the subfolders' own
        let c = pathKeyed(try scratch.identity("Card/P/c"))
        store.update(c) { $0.textSize = 12 }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets(of: p), on: p)
        #expect(record.deleted.count == 1)

        try scratch.move("Card/P/c", to: "Card/P/c2")
        let c2 = pathKeyed(try scratch.identity("Card/P/c2"))
        store.foldersMoved([(c, c2)])
        try scratch.makeFolder("Card/P/c")  // a new folder, without choices
        try await store.revert(record)

        #expect(store.overrides(for: c2).textSize == 12)
        #expect(store.overrides(for: c).isEmpty)
        #expect(store.storedFolderCount == 2)
    }

    /// A rename told while Apply writes moves Apply's row once it is committed (the move waits
    /// for the batch); undo finds the row where that move took it.
    @Test func pathKeyedUndoOfApplyFollowsARenameToldWhileApplyWrote() async throws {
        try scratch.makeFolder("Card/P/a")
        let store = try openStore()
        let p = pathKeyed(try scratch.identity("Card/P"))
        store.update(p) { $0.layout = .thumbnails }
        let source = store.overrides(for: p)
        let found = try targets(of: p)
        let (paused, resume) = pauseBeforeCommit(store)
        let task = Task { try await store.applyViewOptions(source, to: found, on: p) }
        try await waitFor(paused)
        let a = pathKeyed(try scratch.identity("Card/P/a"))
        try scratch.move("Card/P/a", to: "Card/P/a2")
        let a2 = pathKeyed(try scratch.identity("Card/P/a2"))
        store.foldersMoved([(a, a2)])
        resume.signal()
        let record = try await task.value
        store.batchHooks = nil
        #expect(store.overrides(for: a2).layout == .thumbnails)
        try scratch.makeFolder("Card/P/a")
        store.update(a) { $0.layout = .thumbnails }  // a new folder's own choice
        try await store.revert(record)

        #expect(store.overrides(for: a2).isEmpty)
        #expect(store.overrides(for: a).layout == .thumbnails)
        #expect(store.storedFolderCount == 2)
    }

    /// Redo gives Apply's options again to the subfolders where they are now, and the undo of
    /// the redo finds them again after a further rename. A folder made at an old name gets
    /// nothing.
    @Test func pathKeyedRedoOfApplyFollowsSubfoldersRenamedSince() async throws {
        try scratch.makeFolder("Card/P/a")
        let store = try openStore()
        let p = pathKeyed(try scratch.identity("Card/P"))
        store.update(p) { $0.layout = .thumbnails }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets(of: p), on: p)
        try await store.revert(record)

        let a = pathKeyed(try scratch.identity("Card/P/a"))
        try scratch.move("Card/P/a", to: "Card/P/a2")
        let a2 = pathKeyed(try scratch.identity("Card/P/a2"))
        store.foldersMoved([(a, a2)])
        try scratch.makeFolder("Card/P/a")
        let redone = try await store.reapply(record)
        #expect(store.overrides(for: a2).layout == .thumbnails)
        #expect(store.overrides(for: a).isEmpty)
        #expect(store.storedFolderCount == 2)

        try scratch.move("Card/P/a2", to: "Card/P/a3")
        let a3 = pathKeyed(try scratch.identity("Card/P/a3"))
        store.foldersMoved([(a2, a3)])
        try await store.revert(redone)
        #expect(store.overrides(for: a3).isEmpty)
        #expect(store.storedFolderCount == 1)
    }

    /// A subfolder renamed inside a renamed parent, both seen at once (a window on each, the
    /// moves told together in either order): its row goes with the innermost folder that moved,
    /// to Q/a2, never to Q/a. Undo and redo of an earlier Apply find it there, and a folder made
    /// since at Q/a keeps its own choice, even one that reads exactly as Apply's.
    @Test(arguments: [false, true])
    func pathKeyedUndoOfApplyFollowsASubfolderRenamedInsideARenamedParent(innerFirst: Bool) async throws {
        try scratch.makeFolder("Card/P/a")
        try scratch.makeFolder("Card/P/b")
        let store = try openStore()
        let p = pathKeyed(try scratch.identity("Card/P"))
        store.update(p) { $0.layout = .thumbnails }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets(of: p), on: p)
        #expect(record.inserted.count == 2)

        let a = pathKeyed(try scratch.identity("Card/P/a"))
        try scratch.move("Card/P/a", to: "Card/P/a2")
        try scratch.move("Card/P", to: "Card/Q")
        let q = pathKeyed(try scratch.identity("Card/Q"))
        let a2 = pathKeyed(try scratch.identity("Card/Q/a2"))
        let b = pathKeyed(try scratch.identity("Card/Q/b"))
        store.foldersMoved(innerFirst ? [(a, a2), (p, q)] : [(p, q), (a, a2)])
        #expect(store.overrides(for: a2).layout == .thumbnails)
        #expect(store.overrides(for: b).layout == .thumbnails)
        try scratch.makeFolder("Card/Q/a")
        let newA = pathKeyed(try scratch.identity("Card/Q/a"))
        #expect(store.overrides(for: newA).isEmpty)
        store.update(newA) { $0.layout = .thumbnails }  // its own choice, the same as Apply's

        try await store.revert(record)
        #expect(store.overrides(for: a2).isEmpty)
        #expect(store.overrides(for: b).isEmpty)
        #expect(store.overrides(for: newA).layout == .thumbnails)
        #expect(store.overrides(for: q).layout == .thumbnails)

        let redone = try await store.reapply(record)
        #expect(store.overrides(for: a2).layout == .thumbnails)
        #expect(store.overrides(for: b).layout == .thumbnails)
        try await store.revert(redone)
        #expect(store.overrides(for: a2).isEmpty)
        #expect(store.overrides(for: newA).layout == .thumbnails)
        #expect(store.storedFolderCount == 2)  // Q and the new a
    }

    /// Undo looks rows up by folder, each on an index: a scan per row would make a large undo
    /// take minutes.
    @Test func undoLookupsUseTheirIndexes() throws {
        let store = try openStore()
        defer { store.close() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        for query in SettingsBatchWriter.revertQueries {
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + query, -1, &statement, nil) == SQLITE_OK, "\(query)")
            var plan: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { plan.append(String(cString: sqlite3_column_text(statement, 3))) }
            sqlite3_finalize(statement)
            #expect(!plan.isEmpty, "\(query)")
            #expect(plan.allSatisfy { $0.hasPrefix("SEARCH folder_views USING") && !$0.hasSuffix("(volume=?)") }, "\(plan)")
        }
    }

    /// Quitting waits for the batch, and for the choices made during it, which are kept in memory
    /// until it commits; a batch queued behind it is waited for too.
    @Test func waitingForBatchesCoversTheChoicesQueuedDuringThem() async throws {
        try scratch.makeFolder("A/x")
        try scratch.makeFolder("B")
        let store = try openStore()
        await store.waitUntilBatchesEnd()  // none running: returns at once
        let a = try scratch.identity("A")
        let b = try scratch.identity("B")
        store.update(a) { $0.layout = .thumbnails }
        let paused = ProgressCounter()  // batches paused before their commit so far
        let resume = DispatchSemaphore(value: 0)
        store.batchHooks = SettingsBatchWriter.Hooks(beforeCommit: {
            paused.add(1)
            resume.wait()
        })
        func waitForPause(_ count: Int) async throws {
            let deadline = Date().addingTimeInterval(10)
            while paused.value < count, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(paused.value == count)
        }
        let source = store.overrides(for: a)
        let found = try targets(of: a)
        let first = Task { try await store.applyViewOptions(source, to: found, on: a) }
        try await waitForPause(1)
        let second = Task { try await store.applyViewOptions(source, to: found, on: a) }  // waits its turn
        store.update(b) { $0.textSize = 15 }  // queued

        let done = CancelFlag()
        let quitting = Task {
            await store.waitUntilBatchesEnd()
            done.set()
            return try rows()
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!done.isSet)
        resume.signal()  // the first commits; the second starts and pauses
        try await waitForPause(2)
        #expect(!done.isSet)
        resume.signal()
        let stored = try await quitting.value
        _ = try await first.value
        _ = try await second.value
        #expect(stored[b.key.path] == #"{"textSize":15}"#)
        #expect(stored[try scratch.identity("A/x").key.path] == #"{"layout":"thumbnails"}"#)
        #expect(!store.isWritingBatch)
    }

    // MARK: Scale

    /// Both lookups of the rows at a folder's place (Apply's settlement, and a first read's
    /// adoption) use their indexes. With one `OR` across two indexes' columns SQLite searched
    /// only by volume, reading every row of it, so a large Apply took minutes.
    @Test func placeLookupsUseTheirIndexes() throws {
        let store = try openStore()
        defer { store.close() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        for query in [SettingsBatchWriter.placeCandidatesQuery, FolderSettingsStore.adoptionCandidatesQuery] {
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + query, -1, &statement, nil) == SQLITE_OK)
            var plan: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { plan.append(String(cString: sqlite3_column_text(statement, 3))) }
            sqlite3_finalize(statement)
            #expect(plan.contains { $0.contains("folder_views_path (volume=? AND path=?)") }, "\(plan)")
            #expect(plan.contains { $0.contains("folder_views_place (volume=? AND parent=? AND name=?)") }, "\(plan)")
            #expect(!plan.contains { $0.hasPrefix("SCAN folder_views") || $0.hasSuffix("(volume=?)") }, "\(plan)")
        }
    }

    /// A large Apply takes time in proportion to its size: 20,000 subfolders in a second or two
    /// (it took 53 s when every lookup read the whole volume's rows).
    @Test func largeApplyStaysFast() async throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let source = try scratch.identity("A")
        var options = FolderViewOverrides()
        options.layout = .thumbnails
        // Made-up subfolders: none has a row at its place, so the writer opens no folder.
        let count = 20_000
        let found = (0..<count).map { index in
            SubfolderTarget(
                path: "\(source.key.path)/d\(index / 1000)/f\(index % 1000)", inode: 4_000_000_000 + UInt64(index),
                parentInode: 3_000_000_000 + UInt64(index / 1000), name: "f\(index % 1000)")
        }
        let clock = ContinuousClock()
        let start = clock.now
        let record = try await store.applyViewOptions(options, to: found, on: source)
        let elapsed = clock.now - start
        #expect(record.inserted.count == count)
        #expect(elapsed < .seconds(10), "\(elapsed)")
        #expect(store.storedFolderCount == count)
    }

    /// Undoing a large Apply gives the file its space back at once, and leaves no WAL behind.
    @Test func undoOfALargeApplyGivesTheSpaceBack() async throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let source = try scratch.identity("A")
        var options = FolderViewOverrides()
        options.layout = .thumbnails
        let found = (0..<10_000).map { index in
            SubfolderTarget(
                path: "\(source.key.path)/f\(index)", inode: 4_000_000_000 + UInt64(index),
                parentInode: 3_000_000_000, name: "f\(index)")
        }
        func size(_ suffix: String = "") throws -> Int {
            let path = scratch.databaseURL.path + suffix
            return (try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
        }
        let record = try await store.applyViewOptions(options, to: found, on: source)
        let applied = try size()
        #expect(applied > 1_000_000, "\(applied)")
        try await store.revert(record)
        #expect(store.storedFolderCount == 0)
        let reverted = try size()
        #expect(reverted < applied / 10, "\(reverted) after \(applied)")
        #expect(try size("-wal") == 0)
    }

    /// Undo puts back only the rows that still hold what Apply wrote: a choice made since in a
    /// subfolder stays.
    @Test func revertRestoresOnlyRowsApplyStillOwns() async throws {
        for name in ["changed", "kept", "new", "newChanged", "emptied"] { try scratch.makeFolder("A/\(name)") }
        let store = try openStore()
        store.update(try scratch.identity("A")) { $0.layout = .thumbnails }
        store.update(try scratch.identity("A/changed")) { $0.textSize = 11 }
        store.update(try scratch.identity("A/kept")) { $0.textSize = 12 }
        let record = try await apply(store, from: "A")
        #expect(record.replaced.count == 2)
        #expect(record.inserted.count == 3)

        store.update(try scratch.identity("A/changed")) { $0.iconSize = 32 }
        store.update(try scratch.identity("A/newChanged")) { $0.sortKey = .kind }
        store.update(try scratch.identity("A/emptied")) { $0 = FolderViewOverrides() }  // the user reset it
        try await store.revert(record)

        var changed = FolderViewOverrides()
        changed.layout = .thumbnails
        changed.iconSize = 32
        #expect(store.overrides(for: try scratch.identity("A/changed")) == changed)
        var kept = FolderViewOverrides()
        kept.textSize = 12
        #expect(store.overrides(for: try scratch.identity("A/kept")) == kept)
        #expect(store.overrides(for: try scratch.identity("A/new")).isEmpty)
        var newChanged = FolderViewOverrides()
        newChanged.layout = .thumbnails
        newChanged.sortKey = .kind
        #expect(store.overrides(for: try scratch.identity("A/newChanged")) == newChanged)
        #expect(store.overrides(for: try scratch.identity("A/emptied")).isEmpty)
        #expect(store.overrides(for: try scratch.identity("A")).layout == .thumbnails)  // the source's own
    }

    /// FAT and exFAT volumes: rows keyed by path, without inodes.
    private func pathKeyed(_ identity: FolderIdentity) -> FolderIdentity {
        FolderIdentity(
            key: identity.key, url: identity.url, inode: identity.inode, volumeRootPath: identity.volumeRootPath,
            supportsPersistentIDs: false)
    }

    @Test func pathKeyedApply() async throws {
        try scratch.makeFolder("Card/DCIM/100CANON")
        let store = try openStore()
        let card = pathKeyed(try scratch.identity("Card"))
        store.update(card) { $0.layout = .thumbnails }
        store.update(pathKeyed(try scratch.identity("Card/DCIM"))) { $0.windowWidth = 640 }
        let found = try targets(of: card)
        #expect(found.allSatisfy { $0.inode == nil && $0.parentInode == nil })
        let record = try await store.applyViewOptions(store.overrides(for: card), to: found, on: card)
        #expect(record.inserted.count == 1)
        #expect(record.replaced.count == 1)

        var dcim = FolderViewOverrides()
        dcim.layout = .thumbnails
        dcim.windowWidth = 640
        #expect(store.overrides(for: pathKeyed(try scratch.identity("Card/DCIM"))) == dcim)
        #expect(store.overrides(for: pathKeyed(try scratch.identity("Card/DCIM/100CANON"))).layout == .thumbnails)
        try await store.revert(record)
        #expect(store.overrides(for: pathKeyed(try scratch.identity("Card/DCIM/100CANON"))).isEmpty)
        var size = FolderViewOverrides()
        size.windowWidth = 640
        #expect(store.overrides(for: pathKeyed(try scratch.identity("Card/DCIM"))) == size)
    }

    /// After an Apply, renaming an ancestor rewrites at most `followMoveLimit` paths at once;
    /// the folders beyond still find their settings, by inode.
    @Test func followMoveCapStillFindsSettings() async throws {
        var relatives: [String] = []
        for a in 0..<50 {
            for b in 0..<119 { relatives.append(String(format: "R/a%02d/b%03d", a, b)) }
        }
        for relative in relatives { try scratch.makeFolder(relative) }
        let store = try openStore()
        store.update(try scratch.identity("R")) { $0.layout = .thumbnails }
        let record = try await apply(store, from: "R")
        #expect(record.inserted.count == 6000)

        let old = try scratch.identity("R").key.path
        try scratch.move("R", to: "R2")
        let moved = try scratch.identity("R2")
        #expect(store.settings(for: moved).layout == .thumbnails)  // follows the move, capped
        let stored = try rows()
        #expect(stored.keys.filter { $0.hasPrefix(old + "/") }.count == 6000 - FolderSettingsStore.followMoveLimit)
        for relative in relatives {
            let folder = try scratch.identity("R2" + relative.dropFirst(1))
            #expect(store.settings(for: folder).layout == .thumbnails, "\(relative)")
        }
        // Every row names where its folder is now.
        #expect(try rows().keys.filter { $0.hasPrefix(old + "/") }.isEmpty)
    }
}

/// Counts a store's change notifications: each one's folder key, or nil for "any folder".
@MainActor
final class NotificationCounter {
    private(set) var keys: [FolderKey?] = []
    private var observer: (any NSObjectProtocol)?

    init(_ store: FolderSettingsStore) {
        observer = NotificationCenter.default.addObserver(
            forName: FolderSettingsStore.didChangeNotification, object: store, queue: nil
        ) { [weak self] notification in
            let key = notification.userInfo?[FolderSettingsStore.keyUserInfoKey] as? FolderKey
            MainActor.assumeIsolated { self?.keys.append(key) }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}
