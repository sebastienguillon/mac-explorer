import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Schema 6: a row's mark comes with the birth time of the folder it names (`made_for_birth`).
/// FAT gives a deleted folder's inode to the next folder made, and the birth time tells the two
/// apart: the feed moves a row only to where `lstat` finds both (rule B18). So every statement
/// that sets a real mark sets the birth, read from the same look; one that clears the mark
/// (NULL, or -1 "owner unknown") clears it; one that keeps the mark keeps it; a copy copies both.
/// A writer that forgot the birth would make the feed skip its rows: a silent loss.
@Suite("Every writer records or clears the birth")
@MainActor
struct BirthTests {
    let scratch: Scratch
    let home: String

    init() throws {
        scratch = try Scratch()
        home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
    }

    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    private func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    private func unlisted(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false)
    }

    /// The stored path of `relative`.
    private func key(_ relative: String) throws -> String {
        try scratch.identity("").key.path + "/" + relative
    }

    /// `lstat`'s birth time of the folder at `relative`, in seconds.
    private func birth(_ relative: String) throws -> Double {
        var info = stat()
        try #require(lstat(scratch.url(relative).path, &info) == 0)
        return Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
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

    /// The mark and birth stored at `relative` (path-keyed), or nil when there is no row.
    private func stamp(at relative: String) throws -> (mark: Int64?, birth: Double?)? {
        let rows = try sql("SELECT made_for, made_for_birth FROM folder_views WHERE path = '\(try key(relative))' AND inode IS NULL")
        guard let row = rows.first else { return nil }
        return (row[0] == "NULL" ? nil : Int64(row[0]), row[1] == "NULL" ? nil : Double(row[1]))
    }

    private func expectStamp(
        _ relative: String, mark: UInt64?, birth: Double?, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let stored = try #require(try stamp(at: relative), "no row at \(relative)", sourceLocation: sourceLocation)
        #expect(stored.mark == mark.map { Int64(bitPattern: $0) }, "mark at \(relative)", sourceLocation: sourceLocation)
        if let birth {
            #expect(stored.birth.map { abs($0 - birth) < 0.001 } == true, "birth at \(relative): \(String(describing: stored.birth))", sourceLocation: sourceLocation)
        } else {
            #expect(stored.birth == nil, "birth at \(relative)", sourceLocation: sourceLocation)
        }
    }

    // MARK: Writers

    @Test func setRecordsTheBirth() throws {
        try scratch.makeFolder("t/A")
        let store = try openStore()
        let a = try listed("t/A")
        store.update(a) { $0.textSize = 15 }
        try expectStamp("t/A", mark: a.inode, birth: try birth("t/A"))
        // A choice made again keeps the stamp of the folder standing there.
        store.update(a) { $0.textSize = 11 }
        try expectStamp("t/A", mark: a.inode, birth: try birth("t/A"))
    }

    @Test func setWhenNothingStandsKeepsMarkAndBirth() throws {
        try scratch.makeFolder("t/A")
        let store = try openStore()
        let a = try listed("t/A")
        store.update(a) { $0.textSize = 15 }
        let born = try birth("t/A")
        try scratch.move("t/A", to: "t/B")
        store.set(
            {
                var value = FolderViewOverrides()
                value.textSize = 11
                return value
            }(), for: a)
        try expectStamp("t/A", mark: a.inode, birth: born)
        #expect(try sql("SELECT settings FROM folder_views WHERE path = '\(try key("t/A"))'") == [[#"{"textSize":11}"#]])
        // A new row written while nothing stands has none.
        store.set(
            {
                var value = FolderViewOverrides()
                value.textSize = 12
                return value
            }(), for: try listed("t/B").withKey(try key("t/Gone"), at: scratch.url("t/Gone")))
        try expectStamp("t/Gone", mark: nil, birth: nil)
    }

    /// A row without a mark given to the folder standing at its key gets its mark and birth (B4).
    @Test func b4MarkRecordsTheBirth() throws {
        try scratch.makeFolder("t/A")
        let store = try openStore()
        store.update(try unlisted("t/A")) { $0.textSize = 15 }
        try expectStamp("t/A", mark: nil, birth: nil)
        store.discardCache()
        let a = try listed("t/A")
        #expect(store.overrides(for: a).textSize == 15)
        try expectStamp("t/A", mark: a.inode, birth: try birth("t/A"))
    }

    @Test func versionOneRowNormalisedRecordsTheBirth() throws {
        try scratch.makeFolder("t/A")
        let store = try openStore()
        let a = try listed("t/A")
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES
                ('\(a.key.volume)', 77, '\(a.key.path)', '{"textSize":15}', 1)
            """)
        #expect(store.overrides(for: a).textSize == 15)
        try expectStamp("t/A", mark: a.inode, birth: try birth("t/A"))
    }

    @Test func legacyRowRecordsTheBirth() throws {
        try scratch.makeFolder("t/Photos")
        let store = try openStore()
        var photos = try listed("t/Photos")
        photos.foundPath = try key("t/photos")
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES
                ('\(photos.key.volume)', NULL, '\(try key("t/photos"))', '{"textSize":15}', 1)
            """)
        #expect(store.overrides(for: photos).textSize == 15)
        try expectStamp("t/Photos", mark: photos.inode, birth: try birth("t/Photos"))
    }

    private func scan(_ source: FolderIdentity) throws -> [SubfolderTarget] {
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        return try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter())
        ).targets
    }

    @Test func applyRecordsTheBirthFromTheScan() async throws {
        for folder in ["t/P/a", "t/P/b"] { try scratch.makeFolder(folder) }
        let store = try openStore()
        let p = try listed("t/P")
        store.update(p) { $0.textSize = 15 }
        // b has a row without a mark: a fresh Apply makes it b's own.
        store.update(try unlisted("t/P/b")) { $0.iconSize = 32 }
        let targets = try scan(p)
        #expect(targets.count == 2)
        #expect(targets.allSatisfy { $0.birth != nil })
        _ = try await store.applyViewOptions(store.overrides(for: p), to: targets, on: p)
        try expectStamp("t/P/a", mark: try listed("t/P/a").inode, birth: try birth("t/P/a"))
        try expectStamp("t/P/b", mark: try listed("t/P/b").inode, birth: try birth("t/P/b"))
    }

    /// Rows Apply removed (one emptied, one marked for another folder) come back with their
    /// stamps; one without a mark settled comes back "owner unknown", without a birth.
    @Test func applyUndoPutsTheBirthBack() async throws {
        for folder in ["t/P/a", "t/P/b", "t/P/c"] { try scratch.makeFolder(folder) }
        let store = try openStore()
        let p = try listed("t/P")
        let a = try listed("t/P/a")
        store.update(a) { $0.textSize = 11 }
        let aStamp = try #require(try stamp(at: "t/P/a"))
        // b's row is marked for another folder, with that folder's birth.
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth) VALUES
                ('\(p.key.volume)', NULL, '\(try key("t/P/b"))', '{"textSize":14}', 1, 4242, 1234.5)
            """)
        var targets = try scan(p)
        // c is listed alike: its row without a mark is settled, kept "owner unknown".
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES
                ('\(p.key.volume)', NULL, '\(try key("t/P/c"))', '{"textSize":13}', 1)
            """)
        targets = targets.map { target in
            guard target.name == "c" else { return target }
            var alike = target
            alike.listedAlike = true
            return alike
        }
        let record = try await store.applyViewOptions(FolderViewOverrides(), to: targets, on: p)
        #expect(try stamp(at: "t/P/a") == nil)
        #expect(try stamp(at: "t/P/b") == nil)
        try await store.revert(record)
        try expectStamp("t/P/a", mark: a.inode, birth: aStamp.birth)
        let b = try #require(try stamp(at: "t/P/b"))
        #expect(b.mark == 4242 && b.birth == 1234.5)
        let c = try #require(try stamp(at: "t/P/c"))
        #expect(c.mark == -1 && c.birth == nil)
    }

    @Test func windowMoveCarriesTheBirth() throws {
        try scratch.makeFolder("t/P/a")
        let store = try openStore()
        let p = try listed("t/P")
        let a = try listed("t/P/a")
        store.update(p) { $0.textSize = 15 }
        store.update(a) { $0.textSize = 11 }
        let born = (p: try birth("t/P"), a: try birth("t/P/a"))
        try scratch.move("t/P", to: "t/Q")
        store.foldersMoved([(p, try listed("t/Q"))])
        try expectStamp("t/Q", mark: p.inode, birth: born.p)
        try expectStamp("t/Q/a", mark: a.inode, birth: born.a)
    }

    /// B9 clears the mark and keeps the birth: the row of a gone folder, given to it and to one
    /// made there again, not to one moved there (follow re-check R2, `GoneRowTests`).
    @Test func forgetKeepsTheBirthWithoutAMark() throws {
        try scratch.makeFolder("t/P/a")
        let store = try openStore()
        let p = try listed("t/P")
        let a = try listed("t/P/a")
        store.update(p) { $0.textSize = 15 }
        store.update(a) { $0.textSize = 11 }
        store.foldersGone(on: p.key.volume, [(p.key.path, p.inode)])
        try expectStamp("t/P", mark: nil, birth: try birth("t/P"))
        try expectStamp("t/P/a", mark: nil, birth: try birth("t/P/a"))
    }

    /// The statements that mark rows "owner unknown" (B15a, B15f, B15i) clear the birth.
    @Test func ownerUnknownClearsTheBirth() throws {
        try scratch.makeFolder("t/A")
        let store = try openStore()
        let a = try listed("t/A")
        store.update(a) { $0.textSize = 15 }
        let id = try #require(try sql("SELECT id FROM folder_views").first?.first)
        try sql(FolderSettingsStore.ownerUnknownStatement.replacingOccurrences(of: "?1", with: id))
        try expectStamp("t/A", mark: UInt64.max, birth: nil)
    }
}

extension FolderIdentity {
    /// The same folder known at another key (a write kept for a place nothing stands at).
    fileprivate func withKey(_ path: String, at url: URL) -> FolderIdentity {
        FolderIdentity(
            key: FolderKey(volume: key.volume, path: path), url: url, inode: inode, volumeRootPath: volumeRootPath,
            supportsPersistentIDs: supportsPersistentIDs, keyedByListing: keyedByListing)
    }
}
