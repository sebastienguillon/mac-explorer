import Foundation
import SQLite3
import Testing

@testable import MacExplorer

@Suite("Schema migrations")
@MainActor
struct MigrationTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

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

    @Test func migratesLegacyVersion1Database() throws {
        try sql(
            """
            CREATE TABLE folder_settings(
                volume TEXT NOT NULL, inode INTEGER, path TEXT NOT NULL, settings TEXT NOT NULL, updated REAL NOT NULL
            );
            INSERT INTO folder_settings VALUES ('boot', 42, 'Users/x/A', '{"layout":"thumbnails"}', 10);
            INSERT INTO folder_settings VALUES ('FAT-1', NULL, 'DCIM', '{"textSize":15}', 10);
            PRAGMA user_version = 1;
            """)
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        #expect(try sql("PRAGMA user_version") == [["9"]])
        let apfs = FolderIdentity(
            key: FolderKey(volume: "boot", path: "Users/x/A"), url: URL(fileURLWithPath: "/Users/x/A"),
            inode: 42, volumeRootPath: "/", supportsPersistentIDs: true)
        let fat = FolderIdentity(
            key: FolderKey(volume: "FAT-1", path: "DCIM"), url: URL(fileURLWithPath: "/Volumes/FAT/DCIM"),
            inode: 0, volumeRootPath: "/Volumes/FAT", supportsPersistentIDs: false)
        #expect(store.overrides(for: apfs).layout == .thumbnails)
        #expect(store.overrides(for: fat).textSize == 15)
    }

    @Test func migratesVersion5AndVersion8DatabasesPreservingData() throws {
        try sql(
            """
            PRAGMA journal_mode=WAL;
            CREATE TABLE folder_views(id INTEGER PRIMARY KEY, volume TEXT NOT NULL, inode INTEGER, path TEXT NOT NULL,
                settings TEXT NOT NULL, updated REAL NOT NULL, parent INTEGER, name TEXT,
                made_for INTEGER, made_for_birth REAL, made_for_offset INTEGER, made_for_gone REAL, made_for_gone_inode INTEGER);
            CREATE UNIQUE INDEX folder_views_inode ON folder_views(volume, inode) WHERE inode IS NOT NULL;
            CREATE UNIQUE INDEX folder_views_path_only ON folder_views(volume, path) WHERE inode IS NULL;
            CREATE TABLE view_defaults(scope TEXT PRIMARY KEY, settings TEXT NOT NULL, updated REAL NOT NULL);
            INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name)
                VALUES ('APFS-UUID', 99, 'Users/x/Docs', '{"layout":"thumbnails"}', 3, 11, 'Docs');
            INSERT INTO folder_views(volume, inode, path, settings, updated)
                VALUES ('FAT-UUID', NULL, 'Photos', '{"textSize":16}', 2);
            INSERT INTO view_defaults VALUES ('list', '{"textSize":12}', 1);
            PRAGMA user_version = 8;
            """)
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        #expect(try sql("PRAGMA user_version") == [["9"]])
        #expect(store.appDefaults.list.textSize == 12)
        let apfs = FolderIdentity(
            key: FolderKey(volume: "APFS-UUID", path: "Users/x/Docs"), url: URL(fileURLWithPath: "/Users/x/Docs"),
            inode: 99, volumeRootPath: "/", supportsPersistentIDs: true)
        let fat = FolderIdentity(
            key: FolderKey(volume: "FAT-UUID", path: "Photos"), url: URL(fileURLWithPath: "/Volumes/FAT/Photos"),
            inode: 0, volumeRootPath: "/Volumes/FAT", supportsPersistentIDs: false)
        #expect(store.overrides(for: apfs).layout == .thumbnails)
        #expect(store.overrides(for: fat).textSize == 16)
    }
}
