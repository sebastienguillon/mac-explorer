import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Follow re-check 3, code F5 (the re-checker's test, read in code in SettingsBatchWriter.swift):
/// an Apply record followed through a move rebuilds the rows Apply removed without their
/// `made_for_offset`; Undo then puts such a row back with a birth and no offset, so its birth is
/// compared exactly from then on (a change of summer time moves a FAT birth by an hour: the folder
/// is refused its own row).
@Suite("Undo of Apply after a move keeps a removed row's offset")
@MainActor
struct ApplyUndoOffsetTests {
    let scratch: Scratch
    let home: String

    init() throws {
        scratch = try Scratch()
        home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
    }

    private func birth(_ relative: String) throws -> Double {
        var info = stat()
        try #require(lstat(scratch.url(relative).path, &info) == 0)
        return Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
    }

    private func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode))
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true, foundBirth: .init(try birth(relative)))
    }

    private func key(_ relative: String) throws -> String { try scratch.identity("").key.path + "/" + relative }

    private func scan(_ source: FolderIdentity) throws -> SubfolderScan {
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        return try #require(
            SubfolderScanner.scan(source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
    }

    private func sql(_ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_type(statement, column) == SQLITE_NULL ? "NULL" : String(cString: sqlite3_column_text(statement, column))
            })
        }
        return rows
    }

    @Test func undoOfApplyAfterAMoveKeepsTheOffsetOfARowItRemoved() async throws {
        try scratch.makeFolder("r/T")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let source = try listed("r")
        let t = try listed("r/T")
        store.update(t) { $0.textSize = 11 }
        let before = try sql("SELECT made_for_birth, made_for_offset FROM folder_views WHERE path = '\(try key("r/T"))'")
        try #require(before.count == 1 && before[0][1] != "NULL")
        // r has no choices of its own: Apply removes T's row.
        let record = try await store.applyViewOptions(store.overrides(for: source), to: try scan(source).targets, on: source)
        try #require(try sql("SELECT 1 FROM folder_views WHERE path = '\(try key("r/T"))'").isEmpty, "Apply did not remove T's row")
        // A window sees T renamed T2.
        try scratch.move("r/T", to: "r/T2")
        store.foldersMoved([(t, try listed("r/T2"))])
        try await store.revert(record)
        let after = try sql("SELECT json_extract(settings, '$.textSize'), made_for_birth, made_for_offset FROM folder_views WHERE path = '\(try key("r/T2"))'")
        #expect(after.first?[0] == "11")
        #expect(after.first?[1] == before[0][0])
        #expect(after.first?[2] == before[0][1], "the row came back without the offset its birth was read in")
    }
}
