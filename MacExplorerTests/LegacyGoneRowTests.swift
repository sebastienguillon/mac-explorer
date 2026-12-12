import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Follow re-check 3, code F6 (the re-checker's gap test, mutation P23): a gone folder's row (rule
/// B9: no mark, its birth) found at another spelling of a folder's key (`legacyRow`) is given to
/// that gone folder only, never to another folder standing at the key now.
@Suite("A gone folder's row at another spelling")
@MainActor
struct LegacyGoneRowTests {
    let scratch: Scratch
    let mount: String

    init() throws {
        scratch = try Scratch()
        mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
    }

    private func sql(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    @Test(arguments: [-100.0, 0.0])
    func aGoneFoldersRowAtAnotherSpellingIsGivenOnlyToThatFolder(shift: Double) throws {
        let decomposed = "Cafe\u{301}"
        try #require(mkdir(mount + "/t", 0o755) == 0)
        try #require(mkdir(mount + "/t/" + decomposed, 0o755) == 0)
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let folder = try #require(
            FolderIdentity.resolve(URL(fileURLWithPath: mount + "/t/" + decomposed, isDirectory: true), keyedByPath: true))
        try #require(folder.keyedByListing && folder.madeFor != nil)
        let birth = try #require(folder.birth)
        let other = folder.key.path.precomposedStringWithCanonicalMapping
        try #require(other.utf8.count != folder.key.path.utf8.count, "the key is not spelled decomposed")
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth, made_for_offset, made_for_gone)
            VALUES ('\(folder.key.volume)', NULL, '\(other)', '{"textSize":15}', 1, NULL, \(birth + shift),
                \(FolderIdentity.utcOffsetNow()), \(birth - 1000))
            """)
        store.discardCache()
        // Another folder (another birth): refused. The gone folder itself (its birth): given.
        #expect(store.overrides(for: folder).textSize == (shift == 0 ? 15 : nil))
    }
}
