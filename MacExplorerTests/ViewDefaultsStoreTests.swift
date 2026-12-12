import AppKit
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// The defaults layers in the store: Finder's is read, never copied; the app's own (Use as
/// Defaults) is one record per layout, never copied into folders either. And the settings file
/// moves to schema version 4 without touching the folders' rows.
@Suite("View defaults and schema v4")
struct ViewDefaultsStoreTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func openStore(finder: ViewDefaults = ViewDefaults()) throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL, finderDefaults: finder)
    }

    private func finderLayer(importsSort: Bool = true) throws -> ViewDefaults {
        FinderViewDefaults.parse(try FinderFixture.standardViewSettings(), importsSort: importsSort)
    }

    // MARK: Raw SQLite, on a connection of its own

    private final class Connection {
        private var db: OpaquePointer?

        init(_ url: URL) throws {
            guard sqlite3_open(FolderIdentity.fileSystemPath(url), &db) == SQLITE_OK else {
                throw FolderSettingsStoreError.sqlite(code: 1, message: "cannot open")
            }
        }

        isolated deinit { sqlite3_close(db) }

        @discardableResult
        func execute(_ sql: String) -> Int32 { sqlite3_exec(db, sql, nil, nil, nil) }

        /// The first column of every row, as text.
        func strings(_ sql: String) -> [String] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            var rows: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                rows.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "NULL")
            }
            return rows
        }
    }

    private final class Counter {
        var value = 0
    }

    private func count(_ name: Notification.Name, from store: FolderSettingsStore, during body: () throws -> Void) rethrows -> Int {
        let counter = Counter()
        let token = NotificationCenter.default.addObserver(forName: name, object: store, queue: nil) { _ in
            MainActor.assumeIsolated { counter.value += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try body()
        return counter.value
    }

    // MARK: Finder's layer

    @Test func finderLayerIsReadNotCopied() throws {
        try scratch.makeFolder("A")
        do {
            let store = try openStore(finder: try finderLayer())
            let settings = store.settings(for: try scratch.identity("A"))
            #expect(settings.calculateAllSizes)
            #expect(settings.sortKey == .size && !settings.sortAscending)
            #expect(store.defaultSettings(for: .list) == settings)
            #expect(store.storedFolderCount == 0)
            #expect(store.appDefaults == ViewDefaults())
            store.close()
        }
        #expect(try Connection(scratch.databaseURL).strings("SELECT count(*) FROM view_defaults") == ["0"])
        // Without Finder's layer, nothing of it is left anywhere.
        #expect(try openStore().settings(for: try scratch.identity("A")) == .defaults)
    }

    @Test func readingFoldersStoresNothingWithAFinderLayer() throws {
        let store = try openStore(finder: try finderLayer())
        for index in 0..<20 {
            try scratch.makeFolder("F\(index)")
            _ = store.settings(for: try scratch.identity("F\(index)"))
            _ = store.overrides(for: try scratch.identity("F\(index)"))
        }
        _ = store.defaultSettings(for: .list)
        _ = store.defaultSettings(for: .thumbnails)
        #expect(store.storedFolderCount == 0)
    }

    // MARK: The app's defaults

    @Test func setAppDefaultsKeepsOnlyTheScopeAndNotifiesOnce() throws {
        let store = try openStore()
        var value = FolderViewOverrides()
        value.layout = .thumbnails
        value.windowWidth = 1000
        value.thumbnailSize = 300
        value.textSize = 15
        value.sortKey = .kind
        value.unknown = ["futureOption": .bool(true)]
        let posted = count(FolderSettingsStore.defaultsDidChangeNotification, from: store) {
            store.setAppDefaults(value, for: .list)
            store.setAppDefaults(value, for: .list)
        }
        #expect(posted == 1)
        var expected = FolderViewOverrides()
        expected.textSize = 15
        expected.sortKey = .kind
        #expect(store.appDefaults.list == expected)
        #expect(store.appDefaults.thumbnails == FolderViewOverrides())
        #expect(
            try Connection(scratch.databaseURL).strings("SELECT scope || ' ' || settings FROM view_defaults")
                == [#"list {"sortKey":"kind","textSize":15}"#])
    }

    @Test func sameAppDefaultsWritesNothing() throws {
        let store = try openStore()
        var value = FolderViewOverrides()
        value.thumbnailSize = 200
        store.setAppDefaults(value, for: .thumbnails)
        let connection = try Connection(scratch.databaseURL)
        let updated = connection.strings("SELECT updated FROM view_defaults")
        #expect(updated.count == 1)
        // The same value, with keys outside the scope that are dropped anyway.
        value.layout = .thumbnails
        value.textSize = 12
        let posted = count(FolderSettingsStore.defaultsDidChangeNotification, from: store) {
            store.setAppDefaults(value, for: .thumbnails)
        }
        #expect(posted == 0)
        #expect(connection.strings("SELECT updated FROM view_defaults") == updated)
    }

    @Test func appDefaultsPersistAcrossInstances() throws {
        try scratch.makeFolder("A")
        var list = FolderViewOverrides()
        list.textSize = 15
        list.setColumn(.dateCreated, visible: true)
        var thumbnails = FolderViewOverrides()
        thumbnails.sortKey = .dateCreated
        thumbnails.thumbnailSize = 256
        do {
            let store = try openStore()
            store.setAppDefaults(list, for: .list)
            store.setAppDefaults(thumbnails, for: .thumbnails)
            store.close()
        }
        do {
            let store = try openStore()
            #expect(store.appDefaults == ViewDefaults(list: list, thumbnails: thumbnails))
            let folder = try scratch.identity("A")
            #expect(store.settings(for: folder).textSize == 15)
            #expect(store.settings(for: folder).sortKey == .name)  // the list layout's default sort
            store.update(folder) { $0.layout = .thumbnails }
            #expect(store.settings(for: folder).sortKey == .dateCreated)
            #expect(store.settings(for: folder).thumbnailSize == 256)
            // An empty record removes the row: back to Finder's and the built-in values.
            store.setAppDefaults(FolderViewOverrides(), for: .list)
            store.close()
        }
        let store = try openStore()
        #expect(store.appDefaults == ViewDefaults(thumbnails: thumbnails))
        #expect(!store.defaultSettings(for: .list).differs(from: .defaults, in: .list))
    }

    @Test func useAsDefaultsNeverChangesTheLayout() throws {
        for name in ["A", "B"] { try scratch.makeFolder(name) }
        let store = try openStore()
        let source = try scratch.identity("A")
        store.update(source) {
            $0.layout = .thumbnails
            $0.sortKey = .dateCreated
            $0.thumbnailSize = 256
            $0.windowWidth = 900
            $0.windowHeight = 600
        }
        for scope in ViewOptionsScope.allCases {
            let record = store.settings(for: source).asDefaults(scope, over: store.appDefaults[scope])
            #expect(record.layout == nil && record.windowWidth == nil && record.windowHeight == nil)
            store.setAppDefaults(record, for: scope)
        }
        #expect(store.settings(for: try scratch.identity("B")).layout == .list)
        #expect(store.defaultSettings(for: .list).layout == .list)
        #expect(store.storedFolderCount == 1)
    }

    @Test func useAsDefaultsKeepsTheFoldersOwnChoices() throws {
        try scratch.makeFolder("A")
        let store = try openStore()
        let folder = try scratch.identity("A")
        store.update(folder) {
            $0.textSize = 15
            $0.setColumn(.dateCreated, visible: true)
        }
        let connection = try Connection(scratch.databaseURL)
        let before = connection.strings("SELECT settings || ' ' || updated FROM folder_views")
        let posted = count(FolderSettingsStore.didChangeNotification, from: store) {
            store.setAppDefaults(store.settings(for: folder).asDefaults(.list, over: store.appDefaults.list), for: .list)
        }
        #expect(posted == 0)
        #expect(connection.strings("SELECT settings || ' ' || updated FROM folder_views") == before)
        #expect(store.overrides(for: folder).textSize == 15)
        #expect(store.appDefaults.list.textSize == 15)
        #expect(store.appDefaults.list.columns["dateCreated"]?.visible == true)
    }

    @Test func thumbnailsUseAsDefaultsDoesNotResortListFolders() throws {
        for name in ["A", "B", "C", "D"] { try scratch.makeFolder(name) }
        let store = try openStore()
        store.update(try scratch.identity("A")) {
            $0.layout = .thumbnails
            $0.sortKey = .dateCreated
            $0.sortAscending = false
        }
        store.update(try scratch.identity("C")) { $0.layout = .thumbnails }
        store.update(try scratch.identity("D")) {
            $0.layout = .thumbnails
            $0.sortKey = .kind
            $0.sortAscending = true
        }
        let source = store.settings(for: try scratch.identity("A"))
        store.setAppDefaults(source.asDefaults(.thumbnails, over: store.appDefaults.thumbnails), for: .thumbnails)

        let b = store.settings(for: try scratch.identity("B"))
        #expect(b.layout == .list && b.sortKey == .name && b.sortAscending)
        let c = store.settings(for: try scratch.identity("C"))
        #expect(c.sortKey == .dateCreated && !c.sortAscending)
        let d = store.settings(for: try scratch.identity("D"))
        #expect(d.sortKey == .kind && d.sortAscending)
        #expect(store.appDefaults.list == FolderViewOverrides())
    }

    @Test func unknownKeysAndColumnIdsSurviveAChange() throws {
        try scratch.makeFolder("A")
        let folder = try scratch.identity("A")
        try openStore().close()
        // A row a newer version wrote.
        let connection = try Connection(scratch.databaseURL)
        let json = #"{"columns":{"tags":{"visible":true}},"futureOption":[1,2]}"#
        #expect(
            connection.execute(
                """
                INSERT INTO folder_views(volume, inode, path, settings, updated, name)
                VALUES ('\(folder.key.volume)', \(Int64(bitPattern: folder.inode)), '\(folder.key.path)', '\(json)', 1, 'A')
                """) == SQLITE_OK)
        let store = try openStore()
        store.update(folder) { $0.textSize = 14 }
        #expect(
            connection.strings("SELECT settings FROM folder_views")
                == [#"{"columns":{"tags":{"visible":true}},"futureOption":[1,2],"textSize":14}"#])
        #expect(store.settings(for: folder).textSize == 14)
    }

    // MARK: Schema version 4

    @Test func migrationFromV3KeepsRowsAndAddsDefaultsTable() throws {
        try scratch.makeFolder("A")
        let folder = try scratch.identity("A")
        let stepOne = #"{"layout":"thumbnails","sortAscending":false,"sortKey":"size","windowHeight":740,"windowWidth":1200}"#
        do {
            let connection = try Connection(scratch.databaseURL)
            let sql = """
                PRAGMA journal_mode=WAL;
                CREATE TABLE folder_views(id INTEGER PRIMARY KEY, volume TEXT NOT NULL, inode INTEGER, path TEXT NOT NULL,
                    settings TEXT NOT NULL, updated REAL NOT NULL, parent INTEGER, name TEXT);
                CREATE UNIQUE INDEX folder_views_folder ON folder_views(volume, inode) WHERE inode IS NOT NULL;
                CREATE UNIQUE INDEX folder_views_path_only ON folder_views(volume, path) WHERE inode IS NULL;
                CREATE INDEX folder_views_path ON folder_views(volume, path);
                CREATE INDEX folder_views_place ON folder_views(volume, parent, name);
                INSERT INTO folder_views(volume, inode, path, settings, updated, name) VALUES
                    ('\(folder.key.volume)', \(Int64(bitPattern: folder.inode)), '\(folder.key.path)', '\(stepOne)', 1, 'A');
                INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES
                    ('path:/Volumes/USB', NULL, 'DCIM', '{"thumbnailSize":256}', 2);
                PRAGMA user_version = 3;
                """
            #expect(connection.execute(sql) == SQLITE_OK)
        }

        let store = try openStore()
        let settings = store.settings(for: folder)
        #expect(settings.layout == .thumbnails)
        #expect(settings.sortKey == .size && !settings.sortAscending)
        #expect(store.storedFolderCount == 2)

        let connection = try Connection(scratch.databaseURL)
        #expect(connection.strings("PRAGMA user_version") == ["8"])
        #expect(connection.strings("SELECT name FROM sqlite_master WHERE name = 'view_defaults'") == ["view_defaults"])
        #expect(connection.strings("PRAGMA auto_vacuum") == ["2"])
        #expect(connection.strings("PRAGMA journal_mode") == ["wal"])
        let rows = connection.strings("SELECT settings FROM folder_views ORDER BY id")
        #expect(rows == [stepOne, #"{"thumbnailSize":256}"#])
        // Schema 5: the kept rows have the new column, and no mark.
        #expect(connection.strings("SELECT name FROM pragma_table_info('folder_views') WHERE name = 'made_for'") == ["made_for"])
        #expect(connection.strings("SELECT made_for FROM folder_views ORDER BY id") == ["NULL", "NULL"])
        // Step-1 records re-encode byte for byte.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for row in rows {
            let decoded = try JSONDecoder().decode(FolderViewOverrides.self, from: Data(row.utf8))
            #expect(String(decoding: try encoder.encode(decoded), as: UTF8.self) == row)
        }
        // A new choice adds its key and keeps the rest.
        store.update(folder) { $0.textSize = 12 }
        #expect(
            connection.strings("SELECT settings FROM folder_views ORDER BY id").first
                == #"{"layout":"thumbnails","sortAscending":false,"sortKey":"size","textSize":12,"windowHeight":740,"windowWidth":1200}"#
        )
    }

    @Test func currentDatabaseOpenedTwiceDoesNotMigrateAgain() throws {
        do {
            let store = try openStore()
            var value = FolderViewOverrides()
            value.textSize = 15
            store.setAppDefaults(value, for: .list)
            store.close()
        }
        // Another connection holds the write lock: migrating again would wait for it and fail.
        let other = try Connection(scratch.databaseURL)
        #expect(other.execute("BEGIN IMMEDIATE") == SQLITE_OK)
        defer { other.execute("ROLLBACK") }
        let start = ContinuousClock.now
        let store = try openStore()
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(store.appDefaults.list.textSize == 15)
        #expect(other.strings("PRAGMA user_version") == ["8"])
    }

    /// Two copies of the app open a version-4 file at the same moment (an installed copy and a
    /// Debug build, or two launches): the second reads version 4, waits for the first one's
    /// lock, and finds the file migrated when it gets it. Reading the version only before its
    /// transaction, it added `made_for` again, failed with "duplicate column name", and kept the
    /// session's choices in memory only [review F3, `ReviewCheckTests`].
    @Test func migrationRacedByAnotherConnectionStillOpensTheStore() throws {
        let path = FolderIdentity.fileSystemPath(scratch.databaseURL)
        do {
            let connection = try Connection(scratch.databaseURL)
            let sql = """
                PRAGMA journal_mode=WAL;
                CREATE TABLE folder_views(id INTEGER PRIMARY KEY, volume TEXT NOT NULL, inode INTEGER, path TEXT NOT NULL,
                    settings TEXT NOT NULL, updated REAL NOT NULL, parent INTEGER, name TEXT);
                CREATE UNIQUE INDEX folder_views_folder ON folder_views(volume, inode) WHERE inode IS NOT NULL;
                CREATE UNIQUE INDEX folder_views_path_only ON folder_views(volume, path) WHERE inode IS NULL;
                CREATE INDEX folder_views_path ON folder_views(volume, path);
                CREATE INDEX folder_views_place ON folder_views(volume, parent, name);
                CREATE TABLE view_defaults(scope TEXT PRIMARY KEY CHECK (scope IN ('list', 'thumbnails')),
                    settings TEXT NOT NULL, updated REAL NOT NULL) WITHOUT ROWID;
                INSERT INTO view_defaults VALUES ('list', '{"textSize":12}', 1);
                PRAGMA user_version = 4;
                """
            #expect(connection.execute(sql) == SQLITE_OK)
        }
        // The other copy: it holds the write lock, migrates, and lets go after 300 ms.
        let locked = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var db: OpaquePointer?
            sqlite3_open(path, &db)
            sqlite3_busy_timeout(db, 5000)
            sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
            locked.signal()
            usleep(300_000)
            sqlite3_exec(
                db, "ALTER TABLE folder_views ADD COLUMN made_for INTEGER; PRAGMA user_version = 5; COMMIT;", nil, nil, nil)
            sqlite3_close(db)
            finished.signal()
        }
        locked.wait()
        var failure: (any Error)?
        do {
            let store = try openStore()
            #expect(store.appDefaults.list.textSize == 12)
            store.close()
        } catch {
            failure = error
        }
        finished.wait()
        #expect(failure == nil, "the store did not open: \(String(describing: failure))")
        let connection = try Connection(scratch.databaseURL)
        #expect(connection.strings("PRAGMA user_version") == ["8"])
        #expect(connection.strings("SELECT count(*) FROM pragma_table_info('folder_views') WHERE name = 'made_for'") == ["1"])
    }

    @Test func vacuumSkipsWhenAnotherConnectionHoldsTheFile() throws {
        try scratch.makeFolder("A")
        let folder = try scratch.identity("A")
        // A current file that has not been vacuumed yet.
        do {
            let connection = try Connection(scratch.databaseURL)
            let sql = """
                PRAGMA journal_mode=WAL;
                CREATE TABLE folder_views(id INTEGER PRIMARY KEY, volume TEXT NOT NULL, inode INTEGER, path TEXT NOT NULL,
                    settings TEXT NOT NULL, updated REAL NOT NULL, parent INTEGER, name TEXT, made_for INTEGER,
                    made_for_birth REAL, made_for_offset INTEGER, made_for_gone REAL, made_for_gone_inode INTEGER);
                CREATE UNIQUE INDEX folder_views_folder ON folder_views(volume, inode) WHERE inode IS NOT NULL;
                CREATE UNIQUE INDEX folder_views_path_only ON folder_views(volume, path) WHERE inode IS NULL;
                CREATE INDEX folder_views_path ON folder_views(volume, path);
                CREATE INDEX folder_views_place ON folder_views(volume, parent, name);
                CREATE TABLE view_defaults(scope TEXT PRIMARY KEY CHECK (scope IN ('list', 'thumbnails')),
                    settings TEXT NOT NULL, updated REAL NOT NULL) WITHOUT ROWID;
                INSERT INTO folder_views(volume, inode, path, settings, updated, name) VALUES
                    ('\(folder.key.volume)', \(Int64(bitPattern: folder.inode)), '\(folder.key.path)', '{"layout":"thumbnails"}', 1, 'A');
                INSERT INTO view_defaults VALUES ('list', '{"textSize":12}', 1);
                PRAGMA user_version = 8;
                """
            #expect(connection.execute(sql) == SQLITE_OK)
            #expect(connection.strings("PRAGMA auto_vacuum") == ["0"])
        }

        do {
            let other = try Connection(scratch.databaseURL)
            #expect(other.execute("BEGIN EXCLUSIVE") == SQLITE_OK)
            let start = ContinuousClock.now
            let store = try openStore()
            #expect(ContinuousClock.now - start < .seconds(1))
            #expect(store.settings(for: folder).layout == .thumbnails)
            #expect(store.appDefaults.list.textSize == 12)
            #expect(other.strings("PRAGMA auto_vacuum") == ["0"])  // skipped, not waited for
            other.execute("ROLLBACK")
            store.close()
        }

        // Next launch, with the file free, it is done.
        let store = try openStore()
        #expect(store.settings(for: folder).layout == .thumbnails)
        #expect(try Connection(scratch.databaseURL).strings("PRAGMA auto_vacuum") == ["2"])
    }

    // MARK: Windows

    /// A window applies a change of defaults, and a change that names no folder (Apply to
    /// Subfolders), at once; a change for another folder leaves it alone. It never records.
    @Test func windowsFollowDefaultsAndKeylessChanges() throws {
        for name in ["A", "B"] { try scratch.makeFolder(name) }
        let store = try openStore()
        let other = try openStore()  // a writer this window does not listen to
        let folder = try scratch.identity("A")
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        defer { controller.close() }
        #expect(controller.navigate(to: folder.url))
        #expect(controller.fileArea.settings.textSize == 13)

        var defaults = FolderViewOverrides()
        defaults.textSize = 15
        store.setAppDefaults(defaults, for: .list)
        #expect(controller.fileArea.settings.textSize == 15)

        other.update(folder) { $0.layout = .thumbnails }
        store.discardCache()
        #expect(controller.fileArea.settings.layout == .list)
        NotificationCenter.default.post(
            name: FolderSettingsStore.didChangeNotification, object: store,
            userInfo: [FolderSettingsStore.keyUserInfoKey: try scratch.identity("B").key])
        #expect(controller.fileArea.settings.layout == .list)
        NotificationCenter.default.post(name: FolderSettingsStore.didChangeNotification, object: store)
        #expect(controller.fileArea.settings.layout == .thumbnails)
        #expect(store.storedFolderCount == 1)
        #expect(store.appDefaults.list == defaults)
    }
}
