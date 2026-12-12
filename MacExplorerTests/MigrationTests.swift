import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Schema 6 adds `made_for_birth` (the birth time of the folder a row's mark names), shaped like
/// version 5's migration: the version is read again under the write lock, and a file another
/// copy of the app migrated meanwhile is left as it is. A version-5 build opens a version-6 file
/// (its guard is "below 5") and ignores the column: each of its statements names its columns.
@Suite("Schema 6 to 8")
@MainActor
struct MigrationTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// Runs `sql` on a connection of its own; rows as text, "NULL" for a null.
    @discardableResult
    private func sql(_ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        var rows: [[String]] = []
        var rest: UnsafePointer<CChar>?
        try sql.withCString { start in
            var next: UnsafePointer<CChar>? = start
            while let current = next, current.pointee != 0 {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, current, -1, &statement, &rest) == SQLITE_OK else {
                    throw FolderSettingsStoreError.sqlite(
                        code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
                }
                next = rest
                guard let statement else { continue }
                defer { sqlite3_finalize(statement) }
                var code = sqlite3_step(statement)
                while code == SQLITE_ROW {
                    rows.append(
                        (0..<sqlite3_column_count(statement)).map { column in
                            sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
                        })
                    code = sqlite3_step(statement)
                }
                guard code == SQLITE_DONE else {
                    throw FolderSettingsStoreError.sqlite(code: code, message: String(cString: sqlite3_errmsg(db)))
                }
            }
        }
        return rows
    }

    /// A version-5 file, as the build before this change left it, with a row keyed by path
    /// marked for inode 7 and one keyed by inode.
    private func makeVersion5File() throws {
        try sql(
            """
            PRAGMA journal_mode=WAL;
            CREATE TABLE folder_views(id INTEGER PRIMARY KEY, volume TEXT NOT NULL, inode INTEGER, path TEXT NOT NULL,
                settings TEXT NOT NULL, updated REAL NOT NULL, parent INTEGER, name TEXT, made_for INTEGER);
            CREATE UNIQUE INDEX folder_views_folder ON folder_views(volume, inode) WHERE inode IS NOT NULL;
            CREATE UNIQUE INDEX folder_views_path_only ON folder_views(volume, path) WHERE inode IS NULL;
            CREATE INDEX folder_views_path ON folder_views(volume, path);
            CREATE INDEX folder_views_place ON folder_views(volume, parent, name);
            CREATE TABLE view_defaults(scope TEXT PRIMARY KEY CHECK (scope IN ('list', 'thumbnails')),
                settings TEXT NOT NULL, updated REAL NOT NULL) WITHOUT ROWID;
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for) VALUES
                ('FAT-UUID', NULL, 'DCIM/100CANON', '{"textSize":15}', 2, 7);
            INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name) VALUES
                ('APFS-UUID', 12, 'Users/x/A', '{"layout":"thumbnails"}', 3, 11, 'A');
            INSERT INTO view_defaults VALUES ('list', '{"textSize":12}', 1);
            PRAGMA user_version = 5;
            """)
    }

    private static let columns = "id, volume, inode, path, settings, updated, parent, name, made_for"

    @Test func migratesVersion5ToVersion6() throws {
        try makeVersion5File()
        let before = try sql("SELECT \(Self.columns) FROM folder_views ORDER BY id")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        #expect(try sql("PRAGMA user_version") == [["8"]])
        #expect(
            try sql("SELECT name, type, \"notnull\", dflt_value FROM pragma_table_info('folder_views') WHERE cid = 9")
                == [["made_for_birth", "REAL", "0", "NULL"]])
        #expect(try sql("SELECT \(Self.columns) FROM folder_views ORDER BY id") == before)
        #expect(try sql("SELECT made_for_birth, made_for_offset FROM folder_views") == [["NULL", "NULL"], ["NULL", "NULL"]])
        // No new table and no new index.
        #expect(
            try sql("SELECT name FROM sqlite_master WHERE type IN ('table', 'index') ORDER BY name")
                == [
                    ["folder_views"], ["folder_views_folder"], ["folder_views_path"], ["folder_views_path_only"],
                    ["folder_views_place"], ["view_defaults"],
                ])
        #expect(store.appDefaults.list.textSize == 12)
        store.close()
        // A new file, and a store kept in memory, get the column the same way.
        let elsewhere = try Scratch()
        try FolderSettingsStore(databaseURL: elsewhere.databaseURL).close()
        var db: OpaquePointer?
        try #require(sqlite3_open(FolderIdentity.fileSystemPath(elsewhere.databaseURL), &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "SELECT count(*) FROM pragma_table_info('folder_views') WHERE name = 'made_for_birth'", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        #expect(sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1)
        _ = try FolderSettingsStore(databaseURL: nil)
    }

    /// Version 7: the offset a birth was read in. The births a version-6 build kept are given the
    /// offset of now; rows without a birth get none.
    @Test func migratesVersion6ToVersion7() throws {
        try makeVersion5File()
        try sql(
            """
            ALTER TABLE folder_views ADD COLUMN made_for_birth REAL;
            UPDATE folder_views SET made_for_birth = 100.5 WHERE made_for = 7;
            PRAGMA user_version = 6;
            """)
        let before = try sql("SELECT \(Self.columns), made_for_birth FROM folder_views ORDER BY id")
        let opened = FolderIdentity.$utcOffsetForTesting.withValue(19_800) {
            try? FolderSettingsStore(databaseURL: scratch.databaseURL)
        }
        try #require(opened).close()
        #expect(try sql("PRAGMA user_version") == [["8"]])
        #expect(
            try sql("SELECT name, type, \"notnull\", dflt_value FROM pragma_table_info('folder_views') WHERE cid >= 10 ORDER BY cid")
                == [
                    ["made_for_offset", "INTEGER", "0", "NULL"], ["made_for_gone", "REAL", "0", "NULL"],
                    ["made_for_gone_inode", "INTEGER", "0", "NULL"],
                ])
        #expect(try sql("SELECT \(Self.columns), made_for_birth FROM folder_views ORDER BY id") == before)
        #expect(try sql("SELECT made_for_offset FROM folder_views ORDER BY id") == [["19800"], ["NULL"]])
    }

    /// Version 8: a gone folder's row keeps the inode it had (re-check 3, sticks G1). A gone row
    /// a version-7 build left keeps everything it had, and no inode: compared by its birth, as
    /// that build compared it.
    @Test func migratesVersion7ToVersion8() throws {
        try makeVersion5File()
        try sql(
            """
            ALTER TABLE folder_views ADD COLUMN made_for_birth REAL;
            ALTER TABLE folder_views ADD COLUMN made_for_offset INTEGER;
            ALTER TABLE folder_views ADD COLUMN made_for_gone REAL;
            UPDATE folder_views SET made_for = NULL, made_for_birth = 100.5, made_for_offset = 3600, made_for_gone = 90.25
                WHERE path = 'DCIM/100CANON';
            PRAGMA user_version = 7;
            """)
        let kept = "\(Self.columns), made_for_birth, made_for_offset, made_for_gone"
        let before = try sql("SELECT \(kept) FROM folder_views ORDER BY id")
        try FolderSettingsStore(databaseURL: scratch.databaseURL).close()
        #expect(try sql("PRAGMA user_version") == [["8"]])
        #expect(
            try sql("SELECT name, type, \"notnull\", dflt_value FROM pragma_table_info('folder_views') WHERE cid = 12")
                == [["made_for_gone_inode", "INTEGER", "0", "NULL"]])
        #expect(try sql("SELECT \(kept) FROM folder_views ORDER BY id") == before)
        #expect(try sql("SELECT made_for_gone_inode FROM folder_views ORDER BY id") == [["NULL"], ["NULL"]])
    }

    /// Two copies of the app open a version-5 file at once: the other holds the write lock and
    /// migrates; this one reads version 5, waits for the lock, reads 6, and opens the store.
    @Test func twoStoresMigratingAtOnceBothOpen() throws {
        try makeVersion5File()
        let path = FolderIdentity.fileSystemPath(scratch.databaseURL)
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
                db, "ALTER TABLE folder_views ADD COLUMN made_for_birth REAL; PRAGMA user_version = 6; COMMIT;", nil, nil, nil)
            sqlite3_close(db)
            finished.signal()
        }
        locked.wait()
        var failure: (any Error)?
        do {
            let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
            #expect(store.appDefaults.list.textSize == 12)
            store.close()
        } catch {
            failure = error
        }
        finished.wait()
        #expect(failure == nil, "the store did not open: \(String(describing: failure))")
        #expect(try sql("PRAGMA user_version") == [["8"]])
        #expect(try sql("SELECT count(*) FROM pragma_table_info('folder_views') WHERE name = 'made_for_birth'") == [["1"]])
    }

    /// The version-5 build's statements, as it runs them, on a file this build migrated: each
    /// names its columns, so each runs. Its upsert keeps the mark and the birth it finds (it
    /// never names them), its move drops the birth, and its mark of a row without one leaves a
    /// birth that matches no folder (the feed then leaves that row, see `FeedFollowingTests`).
    @Test func version5StatementsRunOnAVersion6File() throws {
        try makeVersion5File()
        try FolderSettingsStore(databaseURL: scratch.databaseURL).close()
        try sql("UPDATE folder_views SET made_for_birth = 100.0 WHERE path = 'DCIM/100CANON'")
        // `set` through a folder standing at its key, and through one away.
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
            VALUES ('FAT-UUID', NULL, 'DCIM/100CANON', '{"textSize":11}', 9, NULLIF(7, 0))
            ON CONFLICT(volume, path) WHERE inode IS NULL
            DO UPDATE SET settings = excluded.settings, updated = excluded.updated,
                made_for = CASE WHEN 7 IS NULL THEN folder_views.made_for ELSE NULLIF(7, 0) END
            """)
        #expect(try sql("SELECT made_for, made_for_birth FROM folder_views WHERE path = 'DCIM/100CANON'") == [["7", "100.0"]])
        // Its B4 mark, B9 and B15 statements.
        try sql("UPDATE folder_views SET made_for = 8 WHERE path = 'DCIM/100CANON' AND made_for IS NULL")
        try sql("UPDATE folder_views SET made_for = NULL WHERE volume = 'FAT-UUID' AND inode IS NULL AND path = 'X' AND made_for = 3")
        try sql("UPDATE folder_views SET made_for = -1 WHERE id = 99")
        // Its move: read, delete by id, insert at the new key with the mark.
        try sql("DELETE FROM folder_views WHERE path = 'DCIM/100CANON'")
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
            VALUES ('FAT-UUID', NULL, 'DCIM/101CANON', '{"textSize":11}', 9, 7)
            ON CONFLICT(volume, path) WHERE inode IS NULL
            DO UPDATE SET settings = excluded.settings, updated = excluded.updated, made_for = excluded.made_for
            """)
        #expect(try sql("SELECT made_for, made_for_birth FROM folder_views WHERE path = 'DCIM/101CANON'") == [["7", "NULL"]])
        // Apply's insert and update.
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name, made_for)
            VALUES ('FAT-UUID', NULL, 'DCIM/102CANON', '{}', 9, NULL, NULL, 5)
            """)
        try sql("UPDATE folder_views SET settings = '{}', updated = 9, made_for = COALESCE(made_for, 5) WHERE id = 1")
        #expect(try sql("PRAGMA user_version") == [["8"]])
        // This build opens the file again as it is.
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        store.close()
        #expect(try sql("PRAGMA user_version") == [["8"]])
    }

    /// Fail-safe: a version-5 build re-marks a row (B4 at a folder made since) and leaves the
    /// birth it does not know of. That pair names no folder: the feed leaves the row.
    @Test func rowReMarkedByAVersion5StatementIsNotMovedByTheFeed() async throws {
        try scratch.makeFolder("r/P")
        try scratch.makeFolder("r/X")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        let x = try rig.inode("r/X")
        // Version 5's mark, written over P's own: X's inode with P's birth.
        try rig.sql("UPDATE folder_views SET made_for = \(x) WHERE path = '\(try rig.key("r/P"))'")
        try rig.rename("r/X", "r/X2")
        try rig.rename("r/P", "r/P2")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/P"])
    }
}
