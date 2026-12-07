import AppKit
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Step 2 review, simplifications: what the code shared after the review must keep doing.
/// The settings store now opens through `SQLiteConnection` (its file made if missing, its own
/// 2 s busy timeout), every transaction goes through `SQLiteConnection.transaction`, a view
/// options scope is its layout, the stored paths' helpers are `FolderPath`'s, the size engine's
/// "left out a place opened since" and "due now" rules are defined once, and the list has one
/// observer of its clip view's bounds.
@Suite("Simplifications: review", .serialized)
@MainActor struct SimplificationReviewTests {
    private struct Boom: Error {}

    private func count(_ connection: SQLiteConnection, _ table: String) throws -> Int64 {
        let statement = try connection.prepared("SELECT count(*) FROM \(table)")
        defer { sqlite3_reset(statement) }
        return try connection.stepRow(statement) ? sqlite3_column_int64(statement, 0) : -1
    }

    private func pragma(_ connection: SQLiteConnection, _ name: String) throws -> String {
        let statement = try connection.prepared("PRAGMA \(name)")
        defer { sqlite3_reset(statement) }
        return try connection.stepRow(statement) ? connection.text(statement, 0) : ""
    }

    private func isInTransaction(_ connection: SQLiteConnection) -> Bool {
        sqlite3_get_autocommit(connection.handle) == 0
    }

    // MARK: Opening

    /// A batch connection opens only a file that exists; the store's makes it. Both are in WAL
    /// mode with synchronous NORMAL and the busy timeout they were given.
    @Test func connectionMakesTheFileOnlyWhenAskedTo() throws {
        let scratch = try Scratch()
        let path = scratch.root.path + "/made.sqlite"
        #expect(throws: FolderSettingsStoreError.self) { try SQLiteConnection(path: path) }
        #expect(!FileManager.default.fileExists(atPath: path))

        let made = try SQLiteConnection(path: path, create: true, busyTimeoutMilliseconds: 1234)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(try pragma(made, "journal_mode") == "wal")
        #expect(try pragma(made, "synchronous") == "1")
        #expect(try pragma(made, "busy_timeout") == "1234")
        made.close()
        made.close()  // closing twice (the store's deinit, then the connection's) is harmless

        let opened = try SQLiteConnection(path: path)
        #expect(try pragma(opened, "busy_timeout") == "5000")
    }

    /// The store waits 2 s for another connection's lock (a batch's, another instance's), not
    /// the 5 s a batch connection waits: then the choice applies for this session only. Checked
    /// on a second launch: the first one's auto-vacuum sets the timeout again when it is done,
    /// later launches keep the one the file was opened with.
    @Test func storeWriteGivesUpAfterTwoSecondsWhenTheFileIsLocked() throws {
        let scratch = try Scratch()
        try scratch.makeFolder("A")
        let folder = try scratch.identity("A")
        try FolderSettingsStore(databaseURL: scratch.databaseURL).close()
        #expect(FileManager.default.fileExists(atPath: scratch.databaseURL.path))
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let other = try SQLiteConnection(path: FolderIdentity.fileSystemPath(scratch.databaseURL))
        try other.execute("BEGIN IMMEDIATE")
        let start = ContinuousClock.now
        store.update(folder) { $0.textSize = 15 }
        let waited = ContinuousClock.now - start
        #expect(waited >= .milliseconds(1500) && waited < .milliseconds(4000), "\(waited)")
        #expect(store.settings(for: folder).textSize == 15)
        try other.execute("ROLLBACK")
        #expect(try count(other, "folder_views") == 0)
        store.close()
    }

    // MARK: Transactions

    @Test func transactionCommitsAndReturnsWhatTheBodyReturns() throws {
        let connection = try SQLiteConnection(path: ":memory:", create: true)
        try connection.execute("CREATE TABLE t(x INTEGER)")
        let value = try connection.transaction {
            try connection.execute("INSERT INTO t VALUES (1)")
            return 42
        }
        #expect(value == 42)
        #expect(!isInTransaction(connection))
        #expect(try count(connection, "t") == 1)
    }

    /// `movePathKeyedRows` returns false from inside its transaction when nothing matched: that
    /// commits, so the next transaction can begin.
    @Test func earlyReturnCommits() throws {
        let connection = try SQLiteConnection(path: ":memory:", create: true)
        try connection.execute("CREATE TABLE t(x INTEGER)")
        let moved = try connection.transaction { () throws -> Bool in
            try connection.execute("INSERT INTO t VALUES (1)")
            if try count(connection, "t") == 1 { return false }
            try connection.execute("INSERT INTO t VALUES (2)")
            return true
        }
        #expect(!moved)
        #expect(!isInTransaction(connection))
        try connection.transaction { try connection.execute("INSERT INTO t VALUES (3)") }
        #expect(try count(connection, "t") == 2)
    }

    @Test func throwingBodyRollsBackAndRethrowsItsError() throws {
        let connection = try SQLiteConnection(path: ":memory:", create: true)
        try connection.execute("CREATE TABLE t(x INTEGER)")
        #expect(throws: Boom.self) {
            try connection.transaction {
                try connection.execute("INSERT INTO t VALUES (1)")
                throw Boom()
            }
        }
        #expect(!isInTransaction(connection))
        #expect(try count(connection, "t") == 0)
    }

    /// A COMMIT that fails (here a deferred foreign key) leaves SQLite's transaction open: it is
    /// rolled back, never left for the next BEGIN IMMEDIATE to trip over.
    @Test func failedCommitRollsBack() throws {
        let connection = try SQLiteConnection(path: ":memory:", create: true)
        try connection.execute(
            """
            PRAGMA foreign_keys = ON;
            CREATE TABLE p(id INTEGER PRIMARY KEY);
            CREATE TABLE c(id INTEGER PRIMARY KEY, p INTEGER REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED);
            """)
        #expect(throws: FolderSettingsStoreError.self) {
            try connection.transaction { try connection.execute("INSERT INTO c VALUES (1, 42)") }
        }
        #expect(!isInTransaction(connection))
        #expect(try count(connection, "c") == 0)
        try connection.transaction { try connection.execute("INSERT INTO p VALUES (42)") }
        #expect(try count(connection, "p") == 1)
    }

    // MARK: Scopes

    /// One options set per layout: a scope is its layout, under the raw values the
    /// `view_defaults.scope` column accepts.
    @Test func scopeIsItsLayout() throws {
        let scopes: [FolderLayout] = ViewOptionsScope.allCases
        #expect(scopes.map(\.rawValue) == ["list", "thumbnails"])
        let scratch = try Scratch()
        do {
            let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
            for scope in ViewOptionsScope.allCases { #expect(store.defaultSettings(for: scope).layout == scope) }
            var thumbnails = FolderViewOverrides()
            thumbnails.thumbnailSize = 200
            store.setAppDefaults(thumbnails, for: .thumbnails)
            store.close()
        }
        let reopened = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        #expect(reopened.appDefaults.thumbnails.thumbnailSize == 200)
        #expect(reopened.appDefaults.list.isEmpty)
        #expect(reopened.defaultSettings(for: .thumbnails).thumbnailSize == 200)
    }

    // MARK: Paths

    @Test func lastComponentIsByteForByte() {
        #expect(FolderPath.lastComponent(of: "") == "")
        #expect(FolderPath.lastComponent(of: "/") == "")
        #expect(FolderPath.lastComponent(of: "a") == "a")
        #expect(FolderPath.lastComponent(of: "a/b") == "b")
        #expect(FolderPath.lastComponent(of: "/a/b/c") == "c")
        let decomposed = "Cafe\u{301}"
        #expect(Array(FolderPath.lastComponent(of: "x/" + decomposed).utf8) == Array(decomposed.utf8))
    }

    /// The settings store's volume-relative paths go through the same test as absolute ones.
    @Test func storedRelativePathsAreAtOrInsideByWholeComponents() {
        #expect(FolderPath.isAtOrInside("a", "a"))
        #expect(FolderPath.isAtOrInside("a/b", "a"))
        #expect(FolderPath.isAtOrInside("a/b/c", "a/b"))
        #expect(!FolderPath.isAtOrInside("ab", "a"))
        #expect(!FolderPath.isAtOrInside("a", "a/b"))
        #expect(!FolderPath.isAtOrInside("", "a"))
        #expect(FolderPath.isAtOrInside("", ""))
        // Byte for byte: a name differing only in Unicode normalisation is another folder.
        #expect(!FolderPath.isAtOrInside("Cafe\u{301}/x", "Caf\u{e9}"))
    }

    // MARK: Privacy

    @Test func entersAnyFollowsTheDecisionForEachFolder() {
        let home = "/mx-no-such-folder/home"
        let locations = ProtectedLocations(home: home)
        let documents = home + "/Documents"
        let library = home + "/Library"
        let outside = PrivacyPolicy(locations: locations, context: "/mx-no-such-folder/work", grantedRoots: [])
        #expect(!outside.entersAny([]))
        #expect(!outside.entersAny([documents, library]))
        #expect(outside.entersAny([documents, "/mx-no-such-folder/work/a"]))
        let opened = PrivacyPolicy(locations: locations, context: "/mx-no-such-folder/work", grantedRoots: [library])
        #expect(opened.entersAny([documents, library]))
        let inside = PrivacyPolicy(locations: locations, context: documents + "/Project", grantedRoots: [])
        #expect(inside.entersAny([documents]))
        #expect(!inside.entersAny([library]))
    }

    // MARK: Due now

    private static func leavingOut(_ place: String) -> Exclusions {
        var exclusions = Exclusions()
        exclusions.addSkippedRoot(place)
        return exclusions
    }

    /// A shown total that left out a place is due the moment the user opens it (`grantsChanged`):
    /// walked again with no time passing, not after the 2 s quiet period.
    @Test func shownTotalIsDueTheMomentALeftOutPlaceIsOpened() async throws {
        let h = try SizeHarness()
        let library = h.home + "/Library"
        let skipped = Self.leavingOut(library)
        h.fake.respond { job in
            job.policy.decision(forFolder: library) == .enter
                ? FakeWalker.completed(200) : FakeWalker.completed(100, exclusions: skipped)
        }
        let home = try h.observe("home")
        await h.settle()
        await h.startStream()
        #expect(home.state.size?.logical == 100)
        #expect(!home.state.isStale)
        let walks = h.fake.jobs.count
        h.grants.recordListing(of: library, error: nil)
        #expect(home.state.isStale)
        await h.advance(0)
        #expect(h.fake.jobs.count == walks + 1)
        await h.settle()
        #expect(home.state.size?.logical == 200)
        #expect(!home.state.isStale)
    }

    /// The same for a cached total shown again after the place was opened (`evaluate`): stale at
    /// once, and walked as soon as its changes are known, before any quiet period.
    @Test func cachedTotalThatLeftOutAnOpenedPlaceIsDueAtOnce() async throws {
        let h = try SizeHarness { prepared in
            prepared.cache.save(
                volume: "boot",
                rows: [
                    CachedSize(
                        path: prepared.root + "/home", fileID: nil,
                        size: FolderSize(logical: 100, files: 1, exclusions: Self.leavingOut(prepared.root + "/home/Library")),
                        eventID: 200, walkMilliseconds: 5)
                ])
        }
        h.feed.currentEventID = 300
        h.fake.respond { _ in FakeWalker.completed(200) }
        h.grants.recordListing(of: h.home + "/Library", error: nil)
        let home = try h.observe("home")
        #expect(home.state.size?.logical == 100)
        #expect(home.state.isStale)
        #expect(h.fake.jobs.isEmpty)
        await h.startStream()  // one second: less than the quiet period
        await h.advance(0)
        #expect(h.fake.roots == [h.home])
        #expect(home.state.size?.logical == 200)
    }

    // MARK: Scrolling

    /// One observer of the clip view's bounds: a scroll by the user marks the list as being
    /// worked in and reports the rows it shows once it settles.
    @Test func scrollMarksInteractionAndReportsTheVisibleRows() async throws {
        let scratch = try Scratch()
        let folder = try scratch.makeFolder("Many")
        for index in 0..<80 { try scratch.makeFile(String(format: "Many/f%02d.txt", index), bytes: 1) }
        let entries = try await FolderLoader.load(folder)
        let nodes = FileSorter.sorted(entries, by: .name, ascending: true).map { FileNode(entry: $0, parent: nil) }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let list = ListViewController()
        list.pressedMouseButtons = { 0 }
        list.scrollQuietPeriod = .milliseconds(300)
        var reports: [Range<Int>] = []
        list.onVisibleRowsChange = { reports.append($0) }
        let view = list.view
        view.frame = window.contentView?.bounds ?? .zero
        view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(view)
        window.contentView?.layoutSubtreeIfNeeded()
        list.display(nodes, selecting: [], scrollToTop: true)
        window.contentView?.layoutSubtreeIfNeeded()
        _ = await eventually { !list.hasPendingVisibleRowsReport }
        try await Task.sleep(for: .milliseconds(400))
        #expect(!list.isInteracting)
        #expect(!list.visibleRowRange.contains(60))
        reports.removeAll()

        let outline = list.outlineView
        let clip = try #require(outline.enclosingScrollView?.contentView)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: outline.rect(ofRow: 60).minY))
        #expect(list.isInteracting)
        #expect(list.hasPendingVisibleRowsReport)
        #expect(await eventually { !list.hasPendingVisibleRowsReport })
        #expect(reports.count == 1)
        #expect(reports.last?.contains(60) == true)
        #expect(await eventually { !list.isInteracting })
    }
}
