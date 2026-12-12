import Darwin
import SQLite3
import Foundation
import Testing

@testable import MacExplorer

/// Final re-check, RC4-4: a gone folder's row (rule B9: no mark, its birth) was given to a folder
/// whose inode identifies nothing (an exFAT folder without a cluster, `madeFor` 0): the bound and
/// the feed's check need a real inode, and were skipped. Such a folder is never the gone one (B9
/// keeps rows with a mark only, so the gone folder had a real inode, and a folder in a Trash
/// keeps its cluster), and never one made there again (this Mac's exFAT gives a folder it makes a
/// cluster at once). It is refused that row; a row without a birth it is still given (B16).
@Suite("A gone folder's row and a folder whose inode identifies nothing")
@MainActor
struct GoneRowNoClusterTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// `relative` as a window finds it, with `inode` (made up) in place of its own.
    private func madeUp(_ relative: String, inode: UInt64, birth: Double) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        return FolderIdentity(
            key: found.key, url: found.url, inode: inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true, foundBirth: .init(birth))
    }

    /// a deleted, which a window sees; n moved onto its name, read with a made-up inode and a
    /// birth after the bound (as a folder made there again would have): refused.
    @Test func aFolderWithoutAClusterIsRefusedAGoneFoldersRow() throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/Q/n")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let lite = try FeedRigLite(scratch)
        let a = try lite.found("r/P/a")
        store.update(a) { $0.textSize = 11 }
        let now = Date().timeIntervalSince1970
        try FileManager.default.removeItem(at: scratch.url("r/P/a"))
        try scratch.move("r/Q/n", to: "r/P/a")
        store.foldersGone([
            FolderSettingsStore.Departure(
                key: a.key, inode: a.inode, mount: a.volumeRootPath, seenThereAt: now - 10, toldAt: now, deleted: true,
                birth: a.birth)
        ])
        let n = try madeUp("r/P/a", inode: UInt64.max - 6, birth: now + 0.5)
        try #require(n.madeFor == 0)
        #expect(store.overrides(for: n).textSize == nil)
        // The row is left as the gone folder's.
        let gone = try sql("SELECT made_for IS NULL, made_for_birth IS NOT NULL FROM folder_views WHERE inode IS NULL")
        #expect(gone == [["1", "1"]])
    }

    /// A guard (B16): a row without a mark and without a birth is still given to such a folder.
    @Test func aFolderWithoutAClusterIsStillGivenARowWithoutAMark() throws {
        try scratch.makeFolder("r/P/e")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let e = try madeUp("r/P/e", inode: UInt64.max - 7, birth: Date().timeIntervalSince1970)
        // Written as such a folder's window writes it (B16a writes nothing where `lstat` finds a
        // real inode, as it does here).
        _ = try sql(
            "INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES ('\(e.key.volume)', NULL, '\(e.key.path)', '{\"textSize\":13}', 1)",
            writing: true)
        store.discardCache()
        #expect(store.overrides(for: e).textSize == 13)
    }

    private func sql(_ query: String, writing: Bool = false) throws -> [[String]] {
        var connection: OpaquePointer?
        let flags = writing ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        try #require(sqlite3_open_v2(scratch.databaseURL.path, &connection, flags, nil) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            try #require(code == SQLITE_ROW)
            rows.append((0..<sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "NULL"
            })
        }
        return rows
    }
}
