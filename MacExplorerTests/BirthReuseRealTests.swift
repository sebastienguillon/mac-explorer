import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Opt-in, as `RealVolumeTests`: the lead's rule (a) of the follow round on real FAT32 and FAT16
/// images, where FAT gives a deleted folder's inode to the next folder made. At each place that
/// keeps, gives or follows a row by its mark, the folder made with the freed inode is another
/// folder: its birth is a later one.
@Suite(
    "A FAT folder made with a freed inode, for real", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
@MainActor
struct BirthReuseRealTests {
    /// The row at `relative` on `volume`: its text size and its mark, read on a connection of
    /// its own (nil: no row).
    private func row(_ database: URL, _ relative: String) throws -> (textSize: Int?, mark: Int64?)? {
        var handle: OpaquePointer?
        try #require(sqlite3_open_v2(FolderIdentity.fileSystemPath(database), &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 2000)
        var statement: OpaquePointer?
        try #require(
            sqlite3_prepare_v2(
                handle, "SELECT json_extract(settings, '$.textSize'), made_for FROM folder_views WHERE inode IS NULL AND path = ?1",
                -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, relative, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return (
            sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 0)),
            sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 1)
        )
    }

    private func textSize(_ size: Int) -> FolderViewOverrides {
        var overrides = FolderViewOverrides()
        overrides.textSize = size
        return overrides
    }

    /// The folder at `relative` deleted and made again a FAT tick later: the identity a window
    /// still holds, and the new folder's. Required: FAT gave the new one the freed inode.
    private func remade(_ relative: String, on volume: RealVolume) async throws -> (old: FolderIdentity, new: FolderIdentity) {
        func born() throws -> Double {
            var info = stat()
            try #require(lstat(volume.url(relative).path, &info) == 0)
            return Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
        }
        let old = try volume.identity(relative)
        let oldBirth = try born()
        try await Task.sleep(for: .seconds(2.2))
        try volume.remove(relative)
        volume.makeFolders(relative)
        let new = try volume.identity(relative)
        try #require(new.inode == old.inode, "FAT gave the new folder another inode: \(old.inode), \(new.inode)")
        try #require(abs(try born() - oldBirth) >= 2, "the new folder has the old one's birth")
        return (old, new)
    }

    /// Reads (B2, B3, the cache), and what windows still holding the deleted folder write and
    /// tell: Restore to Defaults and its undo (sticks F1), a deletion (B9) and a move (W1) told
    /// late. None reaches the folder made with the freed inode.
    @Test(arguments: RealVolumeTests.fat)
    func windowPathsKeepAFolderMadeWithAFreedInodeApart(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/A")
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            store.update(try volume.identity("r/A")) { $0.textSize = 14 }
            #expect(store.overrides(for: try volume.identity("r/A")).textSize == 14)
            let (old, new) = try await remade("r/A", on: volume)
            // B2, B3: refused by a fresh store, and by the cache.
            #expect(try FolderSettingsStore(databaseURL: database).overrides(for: new).textSize == nil)
            #expect(store.overrides(for: new).textSize == nil)
            // Its own choice; then the old window's undo of a Restore, and a Restore.
            store.update(new) { $0.textSize = 16 }
            store.set(textSize(14), for: old)
            store.set(FolderViewOverrides(), for: old)
            store.discardCache()
            #expect(store.overrides(for: try volume.identity("r/A")).textSize == 16)
            // B9: the old folder's deletion, told late.
            store.foldersGone([
                FolderSettingsStore.Departure(
                    key: old.key, inode: old.inode, mount: old.volumeRootPath, seenThereAt: nil, deleted: true, birth: old.birth)
            ])
            #expect(try row(database, "r/A")?.mark == Int64(new.inode))
            // W1: a move of the old folder, told late.
            let away = FolderIdentity(
                key: FolderKey(volume: old.key.volume, path: "r/B"), url: volume.url("r/B"), inode: old.inode,
                volumeRootPath: old.volumeRootPath, supportsPersistentIDs: false, keyedByListing: true)
            store.foldersMoved(
                [(old, away)],
                seen: [FolderSettingsStore.Departure(key: old.key, inode: old.inode, mount: old.volumeRootPath, seenThereAt: nil, birth: old.birth)])
            #expect(try row(database, "r/A")?.textSize == 16)
            #expect(try row(database, "r/B") == nil)
            store.discardCache()
            #expect(store.overrides(for: try volume.identity("r/A")).textSize == 16)
        }
    }

    /// Apply to Subfolders, its Undo and its Redo, around a subfolder deleted and made again
    /// with its inode.
    @Test(arguments: RealVolumeTests.fat)
    func applyUndoAndRedoKeepAFolderMadeWithAFreedInodeApart(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/T")
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            let source = try volume.identity("r")
            store.update(source) { $0.textSize = 15 }
            store.update(try volume.identity("r/T")) { $0.textSize = 11 }
            try FileManager.default.createDirectory(at: volumes.file("home"), withIntermediateDirectories: true)
            let home = try #require(FolderIdentity.canonicalPath(of: volumes.file("home")))
            let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
            let scan = try #require(
                SubfolderScanner.scan(source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
            let record = try await store.applyViewOptions(store.overrides(for: source), to: scan.targets, on: source)
            #expect(try row(database, "r/T")?.textSize == 15)
            let (_, new) = try await remade("r/T", on: volume)
            #expect(store.overrides(for: new).textSize == nil)
            // The new folder chooses what Apply wrote; the undo leaves it.
            store.update(new) { $0.textSize = 15 }
            try await store.revert(record)
            store.discardCache()
            #expect(store.overrides(for: try volume.identity("r/T")).textSize == 15)
            // It chooses again; the redo leaves it too.
            store.update(try volume.identity("r/T")) { $0.textSize = 12 }
            _ = try await store.reapply(record)
            store.discardCache()
            #expect(store.overrides(for: try volume.identity("r/T")).textSize == 12)
        }
    }
}
