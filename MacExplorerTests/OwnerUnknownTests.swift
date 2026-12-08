import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// The mark "owner unknown" (made_for -1, rule B15a of the addendum): given to the rows without a
/// mark at and below the key of a pair listed alike that a window saw broken. No folder has that
/// inode, so the row is treated as a row marked for another folder (B2) by every reader of the
/// mark: refused to every folder found on its volume, replaced by a choice made there, left by
/// Restore to Defaults, settled by a fresh Apply and skipped by a redo, put back by an undo as it
/// was. B9 never clears it. An identity built without looking is given it, as any row (B11).
///
/// Real scratch folders (the store looks at what stands at a path), known as a window on a FAT or
/// exFAT volume would know them: keyed by path, `keyedByListing` true. The scratch volume lists
/// every name once: no folder here is listed alike.
@Suite("A row whose owner is unknown")
@MainActor
struct OwnerUnknownTests {
    let scratch: Scratch
    let home: String
    /// The scratch folder's volume key and stored path.
    let volume: String
    let rootKey: String

    init() throws {
        scratch = try Scratch()
        home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
        let root = try #require(FolderIdentity.resolve(scratch.root))
        volume = root.key.volume
        rootKey = root.key.path
    }

    private let unknown: Int64 = -1
    private let text15 = #"{"textSize":15}"#
    private let thumbnails = #"{"layout":"thumbnails"}"#

    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    /// The stored path of `relative`.
    private func key(_ relative: String) -> String { rootKey + "/" + relative }

    /// The folder at `relative` as found on a listed volume: a row's mark is compared with its
    /// inode, a real one (at most `UInt32.max`) as every folder's is on FAT and exFAT.
    private func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    /// The folder at `relative` as an identity built without looking knows it: given a row by
    /// path alone.
    private func unlisted(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false)
    }

    private func scan(_ source: FolderIdentity) throws -> SubfolderScan {
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        return try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
    }

    /// Raw SQLite on a connection of its own: every column of every row, as text.
    private func table(_ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw FolderSettingsStoreError.sqlite(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(
                (0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
                })
        }
        return rows
    }

    private struct Row: Hashable, CustomStringConvertible {
        /// Relative to the scratch folder.
        var path: String
        var settings: String
        var madeFor: Int64?

        var description: String { "\(path) \(settings) made_for=\(madeFor.map(String.init) ?? "-")" }
    }

    private func rows() throws -> [Row] {
        try table("SELECT path, settings, made_for FROM folder_views WHERE volume = '\(volume)' ORDER BY path").map {
            Row(path: String($0[0].dropFirst(rootKey.count + 1)), settings: $0[1], madeFor: Int64($0[2]))
        }
    }

    /// Everything the file holds, to tell that nothing at all was written.
    private func snapshot() throws -> [[String]] {
        try table("SELECT hex(path), * FROM folder_views ORDER BY id")
    }

    private func insert(_ relative: String, _ settings: String, madeFor: Int64?) throws {
        _ = try table(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
            VALUES ('\(volume)', NULL, '\(key(relative))', '\(settings)', 1, \(madeFor.map(String.init) ?? "NULL"))
            """)
    }

    // MARK: Reading

    /// A folder found on a listed volume is refused the row, which is left as it was.
    @Test func folderFoundIsRefusedTheRowAndItIsLeft() throws {
        try scratch.makeFolder("t/X")
        let x = try listed("t/X")
        let store = try openStore()
        try insert("t/X", text15, madeFor: unknown)
        let before = try snapshot()
        #expect(store.overrides(for: x).isEmpty)
        #expect(store.settings(for: x) == .defaults)
        store.discardCache()
        #expect(store.overrides(for: x).isEmpty)
        #expect(try snapshot() == before)
    }

    /// An identity built without looking is given it, and what it writes keeps the mark (B11).
    @Test func identityBuiltWithoutLookingIsGivenTheRowAndKeepsTheMark() throws {
        try scratch.makeFolder("t/X")
        let blind = try unlisted("t/X")
        let store = try openStore()
        try insert("t/X", text15, madeFor: unknown)
        #expect(store.overrides(for: blind).textSize == 15)
        store.update(blind) { $0.layout = .thumbnails }
        #expect(try rows() == [Row(path: "t/X", settings: #"{"layout":"thumbnails","textSize":15}"#, madeFor: unknown)])
    }

    /// What one identity was given is never served from the cache to the folder found there,
    /// nor the refusal to the identity that is given it.
    @Test func cacheServesTheRowToNoFolderFound() throws {
        try scratch.makeFolder("t/X")
        let store = try openStore()
        try insert("t/X", text15, madeFor: unknown)
        #expect(store.overrides(for: try unlisted("t/X")).textSize == 15)
        #expect(store.overrides(for: try listed("t/X")).isEmpty)
        #expect(store.overrides(for: try unlisted("t/X")).textSize == 15)
        #expect(store.overrides(for: try listed("t/X")).isEmpty)
    }

    /// A row from before the listed spelling, under the path `realpath` gives, is not given and
    /// not moved to the folder's key: it may be the other folder's of a pair.
    @Test func rowUnderAnotherSpellingIsNeitherGivenNorMoved() throws {
        try scratch.makeFolder("t/Photos")
        var photos = try listed("t/Photos")
        photos.foundPath = key("t/photos")
        let store = try openStore()
        try insert("t/photos", text15, madeFor: unknown)
        let before = try snapshot()
        #expect(store.overrides(for: photos).isEmpty)
        #expect(try snapshot() == before)
    }

    // MARK: Writing

    /// Restore to Defaults in the folder leaves the row; a choice made there replaces row and
    /// mark; a write for a folder that is away (in a Trash) leaves it too.
    @Test func choiceReplacesRowAndMarkAndRestoreLeavesIt() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/Y")
        try scratch.makeFolder("t/.Trash")
        let x = try listed("t/X")
        let y = try listed("t/Y")
        let store = try openStore()
        try insert("t/X", text15, madeFor: unknown)
        try insert("t/Y", text15, madeFor: unknown)
        let before = try snapshot()
        store.set(FolderViewOverrides(), for: x)
        #expect(try snapshot() == before)

        store.update(x) { $0.layout = .thumbnails }
        #expect(try rows().first == Row(path: "t/X", settings: thumbnails, madeFor: Int64(x.inode)))
        #expect(store.overrides(for: x).layout == .thumbnails)
        #expect(store.overrides(for: x).textSize == nil)

        try scratch.move("t/Y", to: "t/.Trash/Y")
        store.update(y) { $0.layout = .thumbnails }
        store.set(FolderViewOverrides(), for: y)
        #expect(try rows().last == Row(path: "t/Y", settings: text15, madeFor: unknown))
    }

    // MARK: Apply to Subfolders

    /// A fresh Apply settles the row at a subfolder's path: removed, kept for the undo, and the
    /// subfolder gets a row of its own. The undo puts it back as it was, mark included. A redo,
    /// which looks at no folder, leaves it and gives that subfolder nothing.
    @Test func applySettlesTheRowAndUndoPutsItBack() async throws {
        for name in ["a", "b"] { try scratch.makeFolder("Card/P/" + name) }
        let store = try openStore()
        let p = try listed("Card/P")
        let (a, b) = try (listed("Card/P/a"), listed("Card/P/b"))
        store.update(p) { $0.layout = .thumbnails }
        try insert("Card/P/a", text15, madeFor: unknown)
        let before = try rows()

        let record = try await store.applyViewOptions(store.overrides(for: p), to: try scan(p).targets, on: p)
        #expect(record.settled == 1)
        #expect(record.deleted.map(\.madeFor) == [UInt64(bitPattern: unknown)])
        #expect(
            try rows() == [
                Row(path: "Card/P", settings: thumbnails, madeFor: Int64(p.inode)),
                Row(path: "Card/P/a", settings: thumbnails, madeFor: Int64(a.inode)),
                Row(path: "Card/P/b", settings: thumbnails, madeFor: Int64(b.inode)),
            ])

        try await store.revert(record)
        #expect(try rows() == before)

        let redone = try await store.reapply(record)
        #expect(redone.settled == 0 && redone.deleted.isEmpty)
        #expect(
            try rows() == [
                Row(path: "Card/P", settings: thumbnails, madeFor: Int64(p.inode)),
                Row(path: "Card/P/a", settings: text15, madeFor: unknown),
                Row(path: "Card/P/b", settings: thumbnails, madeFor: Int64(b.inode)),
            ])
        #expect(store.overrides(for: a).isEmpty)
    }

    // MARK: Folders seen gone, and moved

    /// B9 clears no such mark: not at the gone folder's path (also told with an inode whose bits
    /// are those of -1, as an exFAT folder without a cluster has), not below it.
    @Test func folderSeenGoneClearsNoOwnerUnknownMark() throws {
        let store = try openStore()
        try insert("t/X", text15, madeFor: unknown)
        try insert("t/X/c", text15, madeFor: unknown)
        try insert("t/X/d", text15, madeFor: 12)
        try insert("t/W", text15, madeFor: unknown)
        store.foldersGone(on: volume, [(path: key("t/X"), inode: UInt64.max), (path: key("t/W"), inode: 33)])
        #expect(
            try rows().map(\.madeFor) == [unknown, unknown, unknown, nil])
        #expect(try rows().map(\.path) == ["t/W", "t/X", "t/X/c", "t/X/d"])
    }

    /// The statements that give the mark use the index of the rows keyed by path, or the row's
    /// id: never every row of every volume. Rule B15f reads the rows without a mark of one
    /// volume (names compared as FAT compares them are not an index's order) on an index of
    /// that volume's rows.
    @Test func ownerUnknownStatementsUseAnIndex() throws {
        let store = try openStore()
        defer { store.close() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        let statements = [
            (FolderSettingsStore.rowsWithoutAMarkQuery, "INDEX folder_views_place (volume=?)"),
            (FolderSettingsStore.ownerUnknownStatement, "INTEGER PRIMARY KEY (rowid=?)"),
        ]
        for (sql, lookup) in statements {
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &statement, nil) == SQLITE_OK, "\(sql)")
            var plan: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                plan.append(String(cString: sqlite3_column_text(statement, 3)))
            }
            sqlite3_finalize(statement)
            #expect(plan == ["SEARCH folder_views USING " + lookup], "\(sql): \(plan)")
        }
    }

    /// A plain move (no pair broken) takes the row along with its mark: still refused there.
    @Test func plainMoveCarriesTheMark() throws {
        try scratch.makeFolder("t/P/c")
        let p = try listed("t/P")
        let store = try openStore()
        try insert("t/P/c", text15, madeFor: unknown)
        try scratch.move("t/P", to: "t/Q")
        store.foldersMoved([(p, try listed("t/Q"))])
        #expect(try rows() == [Row(path: "t/Q/c", settings: text15, madeFor: unknown)])
        #expect(store.overrides(for: try listed("t/Q/c")).isEmpty)
    }
}
