import Darwin
import Foundation
import os
import SQLite3

nonisolated enum FolderSettingsStoreError: LocalizedError {
    case sqlite(code: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .sqlite(let code, let message): "SQLite error \(code): \(message)"
        }
    }
}

/// Per-folder view settings.
///
/// The rule (the reason this app exists): a folder opens with the choices the user made in
/// that folder, in any window, every time. For an option the folder has no choice for, it
/// uses the default: the app's own (Use as Defaults) for the folder's layout, else Finder's,
/// else the built-in value. Defaults are resolved when read and never copied into folders.
/// Nothing is inherited from parents or from the window, and nothing is ever written to
/// `.DS_Store`.
///
/// Storage: one SQLite row per folder that has choices, holding only the options that were
/// chosen (sparse JSON). On volumes where an inode names one folder for its whole life (APFS,
/// HFS+), a row belongs to the folder with that inode, wherever it is now: renaming or moving
/// a folder, or any folder above it, changes nothing, and the stored path is only updated as a
/// hint. The path is used to find a row only for a folder that has none of its own, and only
/// when the folder that row was made for no longer exists (deleted, or in the Trash): a folder
/// deleted and made again under the same name keeps the setting, while a new folder made where
/// another one was renamed away from does not take it. Volumes without persistent inodes
/// (FAT, most network shares) key rows by path alone.
final class FolderSettingsStore {
    nonisolated static let didChangeNotification = Notification.Name("MXFolderSettingsDidChange")
    /// The `FolderKey` whose settings changed.
    nonisolated static let keyUserInfoKey = "key"
    /// Its inode, where inodes last (see `change(_:concerns:)`).
    nonisolated static let inodeUserInfoKey = "inode"
    /// The app's own defaults changed (Use as Defaults, Restore, or their undo).
    nonisolated static let defaultsDidChangeNotification = Notification.Name("MXFolderViewDefaultsDidChange")

    /// Finder's defaults, read at launch (empty in tests and verification runs). Never written.
    let finderDefaults: ViewDefaults
    /// The app's Use as Defaults records (the `view_defaults` rows), or empty.
    private(set) var appDefaults = ViewDefaults()

    /// The main actor's connection (a batch opens its own, see `runBatch`).
    private let sql: SQLiteConnection
    /// The settings file, or nil for a store kept in memory.
    private let databasePath: String?
    /// By folder (volume and inode) where inodes are persistent, else by path. Each entry
    /// remembers the path it was read for, so a rename seen through the cache still updates
    /// the stored path.
    private var cache: [CacheKey: (path: String, overrides: FolderViewOverrides)] = [:]
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()

    /// True while Apply to Subfolders (or its undo) writes on its own connection. Choices the
    /// user makes meanwhile apply at once (cache and windows), and each is made again after it,
    /// in order, on the folder's row as the batch left it: the options the user changed win over
    /// the batch, and the folder keeps the batch's other options. Bookkeeping writes wait for a
    /// later read (see `overrides`).
    private(set) var isWritingBatch = false
    private var queuedWrites: [QueuedWrite] = []
    /// Every batch of path-keyed moves told so far this session, in order (see
    /// `folder(_:followedSince:)`).
    private var pathKeyedMoves: [[(old: FolderIdentity, new: FolderIdentity)]] = []
    /// `pathKeyedMoveMark` when the batch writing now began: the moves told before it are in
    /// the file, and those told since wait for it to end (see `endBatch`).
    private var batchMoveMark = 0
    /// Batches waiting for the one running (an undo asked for while another window applies).
    private var batchWaiters: [CheckedContinuation<Void, Never>] = []
    /// Waiting for every batch to end and for the writes queued meanwhile to be written (the app
    /// quitting).
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
        /// Tests: hooks into the batch connection (a failing trigger, a pause before commit).
        var batchHooks: SettingsBatchWriter.Hooks?
    #endif

    private enum QueuedWrite {
        /// The user's change, not its result: the result was worked out on what the folder had
        /// before the batch (or on a vanished folder's row it would take, which the batch may
        /// settle), and writing it would undo what the batch gave the folder.
        case change((inout FolderViewOverrides) -> Void, FolderIdentity)
        case defaults(FolderViewOverrides, ViewOptionsScope)
        case moves([(old: FolderIdentity, new: FolderIdentity)])
    }

    /// Opens (or creates) the database. `nil` keeps everything in memory. `finderDefaults` is
    /// empty by default, so a store made without it shows the built-in values.
    init(databaseURL: URL?, finderDefaults: ViewDefaults = ViewDefaults()) throws {
        self.finderDefaults = finderDefaults
        let path: String
        if let databaseURL {
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            path = FolderIdentity.fileSystemPath(databaseURL)
            databasePath = path
        } else {
            path = ":memory:"
            databasePath = nil
        }
        sql = try SQLiteConnection(path: path, create: true, busyTimeoutMilliseconds: Self.busyTimeoutMilliseconds)
        try migrate()
        if databaseURL != nil { enableIncrementalVacuum() }
        readAppDefaults()
    }

    isolated deinit {
        close()
    }

    func close() {
        sql.close()
    }

    /// How long a write on the main thread waits for another connection's lock (a batch's, or
    /// another instance's) before it gives up; the choice still applies for the session.
    nonisolated static let busyTimeoutMilliseconds: Int32 = 2000

    // MARK: Reading

    /// The settings `folder` opens with: its own choices over the defaults, resolved in memory.
    func settings(for folder: FolderIdentity) -> FolderViewSettings {
        FolderViewSettings(own: overrides(for: folder), defaults: [appDefaults, finderDefaults])
    }

    /// What a folder without choices shows in that layout (Use as Defaults is enabled only
    /// when it would change this).
    func defaultSettings(for scope: ViewOptionsScope) -> FolderViewSettings {
        var own = FolderViewOverrides()
        // Only the layout, so that scope's fallbacks apply.
        own.layout = scope
        return FolderViewSettings(own: own, defaults: [appDefaults, finderDefaults])
    }

    /// Only what the user chose in `folder`; empty when nothing was chosen.
    func overrides(for folder: FolderIdentity) -> FolderViewOverrides {
        let cacheKey = CacheKey(folder)
        if let cached = cache[cacheKey] {
            if sameBytes(cached.path, folder.key.path) { return cached.overrides }
            // The stored path is brought up to date after the batch, on a later read.
            if isWritingBatch, !cached.overrides.isEmpty { return cached.overrides }
            if !cached.overrides.isEmpty {
                // Renamed or moved since it was read: keep the stored path current.
                followMoveIfPossible(of: folder, from: cached.path)
                cache[cacheKey] = (folder.key.path, cached.overrides)
                return cached.overrides
            }
            // Nothing chosen under its old name; under the new one it may take a vanished
            // folder's settings, so read again.
            cache[cacheKey] = nil
        }
        do {
            let result: FolderViewOverrides
            if folder.supportsPersistentIDs {
                result = try ownRow(of: folder) ?? adoptRowLeftAtPath(by: folder) ?? FolderViewOverrides()
            } else {
                result = try pathOnlyRow(folder.key) ?? FolderViewOverrides()
            }
            // During a batch the bookkeeping that goes with a read (a moved folder's path, an
            // adoption) is not written, so the read is not cached as done: the next read after
            // the batch does it.
            if !isWritingBatch { cache[cacheKey] = (folder.key.path, result) }
            return result
        } catch {
            // Not cached, so the next read tries again rather than taking "nothing chosen" as
            // the truth (a later choice would then overwrite what is stored).
            Log.settings.error("Reading settings failed: \(error.localizedDescription, privacy: .public)")
            return FolderViewOverrides()
        }
    }

    /// The row made for this very folder, wherever it was when its settings were chosen.
    private func ownRow(of folder: FolderIdentity) throws -> FolderViewOverrides? {
        let statement = try sql.prepared("SELECT path, settings FROM folder_views WHERE volume = ?1 AND inode = ?2")
        defer { sqlite3_reset(statement) }
        sql.bind(statement, 1, folder.key.volume)
        sqlite3_bind_int64(statement, 2, Int64(bitPattern: folder.inode))
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            let storedPath = sql.text(statement, 0)
            let overrides = decodeOverrides(sql.text(statement, 1))
            sqlite3_reset(statement)
            if !sameBytes(storedPath, folder.key.path) { followMoveIfPossible(of: folder, from: storedPath) }
            return overrides
        case SQLITE_DONE:
            return nil
        case let code:
            throw sql.failure(code)
        }
    }

    /// A folder with no row of its own takes the row of a folder that no longer exists
    /// (deleted, or in the Trash) and stood at the same place: to the user it is the same
    /// folder made again. The same place means the same name in the same parent folder, or,
    /// when that parent is gone too (a whole tree made again), the same path. A row whose
    /// folder still exists elsewhere, or whose parent moved away with it, is left alone.
    private func adoptRowLeftAtPath(by folder: FolderIdentity) throws -> FolderViewOverrides? {
        let place = Place(of: folder)
        let statement = try sql.prepared(Self.adoptionCandidatesQuery)
        sql.bind(statement, 1, folder.key.volume)
        sql.bind(statement, 2, folder.key.path)
        sqlite3_bind_int64(statement, 3, Int64(bitPattern: folder.inode))
        sql.bind(statement, 4, place.parent)
        sql.bind(statement, 5, place.name)
        var candidates: [(id: Int64, inode: UInt64?, settings: String, parent: UInt64?, samePath: Bool)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            candidates.append((
                sqlite3_column_int64(statement, 0), sql.optionalInode(statement, 1), sql.text(statement, 2),
                sql.optionalInode(statement, 3), sqlite3_column_int(statement, 4) != 0
            ))
        }
        sqlite3_reset(statement)

        var livingElsewhere: [(id: Int64, path: String)] = []
        let orphans = candidates.filter { candidate in
            guard let inode = candidate.inode else { return candidate.samePath }
            switch folder.locationOfFolder(withInode: inode) {
            case .gone, .inTrash:
                break
            case .at(let path):
                livingElsewhere.append((candidate.id, path))
                return false
            case .unknown:
                return false
            }
            if let parent = candidate.parent, parent == place.parent { return true }
            // Same path, other parent: only if that parent did not move away with the folder.
            guard candidate.samePath else { return false }
            return candidate.parent.map { folder.locationOfFolder(withInode: $0).isGone } ?? true
        }
        guard !isWritingBatch else { return orphans.first.map { decodeOverrides($0.settings) } }
        for row in livingElsewhere { rehome(row: row.id, at: row.path, on: folder) }
        guard let adopted = orphans.first else { return nil }
        do {
            let adopt = try sql.prepared(
                "UPDATE folder_views SET inode = ?2, path = ?3, parent = ?4, name = ?5, updated = ?6 WHERE id = ?1")
            sqlite3_bind_int64(adopt, 1, adopted.id)
            sqlite3_bind_int64(adopt, 2, Int64(bitPattern: folder.inode))
            sql.bind(adopt, 3, folder.key.path)
            sql.bind(adopt, 4, place.parent)
            sql.bind(adopt, 5, place.name)
            sqlite3_bind_double(adopt, 6, Date().timeIntervalSince1970)
            try sql.stepDone(adopt)
            // Older rows of other vanished folders at this place can no longer be reached.
            for orphan in orphans.dropFirst() { try delete(id: orphan.id) }
        } catch {
            Log.settings.error("Recording adopted settings failed: \(error.localizedDescription, privacy: .public)")
        }
        return decodeOverrides(adopted.settings)
    }

    /// The rows at a folder's place (?2 its path, or ?4 its parent's inode and ?5 its name) made
    /// for other folders than ?3, the latest first. Two indexed lookups joined: one `OR` across
    /// the columns of two indexes made SQLite read every row of the volume, 57 ms on the main
    /// thread per first read of a folder without a row once an Apply to Subfolders has stored
    /// 200,000, against 0.04 ms now [measured: `wp3-fix-spike/adopt_cost.py`]. The tests check
    /// the plan.
    static let adoptionCandidatesQuery = """
        SELECT id, inode, settings, parent, path = ?2, updated FROM folder_views
        WHERE volume = ?1 AND (inode IS NULL OR inode != ?3) AND path = ?2
        UNION
        SELECT id, inode, settings, parent, path = ?2, updated FROM folder_views
        WHERE volume = ?1 AND (inode IS NULL OR inode != ?3) AND parent = ?4 AND name = ?5
        ORDER BY updated DESC
        """

    /// A row whose folder was renamed or moved while nobody looked still names the place it
    /// left. Once that folder is found elsewhere, the row names where it is: otherwise, when
    /// that folder is later deleted, the folder now standing at the old place would take its
    /// settings, at once after a relaunch but not while this one was cached. Nothing at the
    /// new place is touched (it may be in a folder the app has no permission for), so its
    /// parent is left unknown until the folder is shown. Bookkeeping only.
    private func rehome(row id: Int64, at absolutePath: String, on folder: FolderIdentity) {
        guard let path = folder.relativePath(ofAbsolute: absolutePath) else { return }
        do {
            let statement = try sql.prepared("UPDATE folder_views SET path = ?2, parent = NULL, name = ?3 WHERE id = ?1")
            sqlite3_bind_int64(statement, 1, id)
            sql.bind(statement, 2, path)
            sql.bind(statement, 3, FolderPath.lastComponent(of: path))
            try sql.stepDone(statement)
        } catch {
            Log.settings.error("Updating a moved folder's path failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Path-only rows, for volumes without persistent inodes. A row written with an inode
    /// for such a volume (by version 1) is turned into a path-only row when first read.
    private func pathOnlyRow(_ key: FolderKey) throws -> FolderViewOverrides? {
        let statement = try sql.prepared(
            """
            SELECT id, settings, inode IS NULL FROM folder_views WHERE volume = ?1 AND path = ?2
            ORDER BY inode IS NULL DESC, updated DESC LIMIT 1
            """)
        sql.bind(statement, 1, key.volume)
        sql.bind(statement, 2, key.path)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            let id = sqlite3_column_int64(statement, 0)
            let settings = sql.text(statement, 1)
            let isPathOnly = sqlite3_column_int(statement, 2) != 0
            sqlite3_reset(statement)
            if !isPathOnly, !isWritingBatch {
                let normalise = try sql.prepared("UPDATE folder_views SET inode = NULL, parent = NULL WHERE id = ?1")
                sqlite3_bind_int64(normalise, 1, id)
                try? sql.stepDone(normalise)
            }
            return decodeOverrides(settings)
        case SQLITE_DONE:
            sqlite3_reset(statement)
            return nil
        case let code:
            sqlite3_reset(statement)
            throw sql.failure(code)
        }
    }

    // MARK: Writing

    /// Records a choice the user made in `folder`. Every window showing the folder follows it.
    /// During a batch the change is shown at once and made again after it (see `isWritingBatch`).
    func update(_ folder: FolderIdentity, _ change: @escaping (inout FolderViewOverrides) -> Void) {
        var value = overrides(for: folder)
        let old = value
        change(&value)
        guard value != old else { return }
        guard !isWritingBatch else {
            queue(change, showing: value, for: folder)
            return
        }
        set(value, for: folder)
    }

    /// Replaces everything stored for `folder`. Empty overrides remove its row, so the folder
    /// goes back to the defaults.
    func set(_ value: FolderViewOverrides, for folder: FolderIdentity) {
        guard !isWritingBatch else {
            queue({ $0 = value }, showing: value, for: folder)
            return
        }
        // A row names where its folder is now (by inode; one `stat` when it is in place): a
        // window yet to follow its folder names the place it left, where a folder made later
        // would take the row. A folder gone gets none.
        guard let folder = value.isEmpty || !folder.supportsPersistentIDs ? folder : folder.locatedNow() else { return }
        do {
            if value.isEmpty {
                let statement: OpaquePointer
                if folder.supportsPersistentIDs {
                    statement = try sql.prepared("DELETE FROM folder_views WHERE volume = ?1 AND inode = ?2")
                    sqlite3_bind_int64(statement, 2, Int64(bitPattern: folder.inode))
                } else {
                    statement = try sql.prepared("DELETE FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL")
                    sql.bind(statement, 2, folder.key.path)
                }
                sql.bind(statement, 1, folder.key.volume)
                try sql.stepDone(statement)
            } else {
                let json = String(decoding: try encoder.encode(value), as: UTF8.self)
                let statement: OpaquePointer
                if folder.supportsPersistentIDs {
                    statement = try sql.prepared(
                        """
                        INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name)
                        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                        ON CONFLICT(volume, inode) WHERE inode IS NOT NULL
                        DO UPDATE SET path = excluded.path, settings = excluded.settings, updated = excluded.updated,
                            parent = excluded.parent, name = excluded.name
                        """)
                    sqlite3_bind_int64(statement, 2, Int64(bitPattern: folder.inode))
                    let place = Place(of: folder)
                    sql.bind(statement, 6, place.parent)
                    sql.bind(statement, 7, place.name)
                } else {
                    statement = try sql.prepared(
                        """
                        INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES (?1, NULL, ?3, ?4, ?5)
                        ON CONFLICT(volume, path) WHERE inode IS NULL
                        DO UPDATE SET settings = excluded.settings, updated = excluded.updated
                        """)
                }
                sql.bind(statement, 1, folder.key.volume)
                sql.bind(statement, 3, folder.key.path)
                sql.bind(statement, 4, json)
                sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
                try sql.stepDone(statement)
            }
        } catch {
            // The choice still applies for this session.
            Log.settings.error("Saving settings failed: \(error.localizedDescription, privacy: .public)")
        }
        cache[CacheKey(folder)] = (folder.key.path, value)
        postChange(of: folder)
    }

    /// During a batch: `value` is shown at once (cache and windows), and `change` is made again
    /// once the batch has ended, on the folder's row as it left it.
    private func queue(
        _ change: @escaping (inout FolderViewOverrides) -> Void, showing value: FolderViewOverrides,
        for folder: FolderIdentity
    ) {
        queuedWrites.append(.change(change, folder))
        cache[CacheKey(folder)] = (folder.key.path, value)
        postChange(of: folder)
    }

    private func postChange(of folder: FolderIdentity) {
        var info: [String: Any] = [Self.keyUserInfoKey: folder.key]
        if folder.supportsPersistentIDs { info[Self.inodeUserInfoKey] = folder.inode }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: info)
    }

    /// Whether a `didChangeNotification` concerns `folder`. One naming no folder concerns every
    /// folder. Where inodes last a folder is told by its inode, as its row is: a change made
    /// under the path it had before a rename still reaches the windows showing it.
    nonisolated static func change(_ notification: Notification, concerns folder: FolderIdentity?) -> Bool {
        guard let key = notification.userInfo?[keyUserInfoKey] as? FolderKey else { return true }
        guard let folder, key.volume == folder.key.volume else { return false }
        if folder.supportsPersistentIDs, let inode = notification.userInfo?[inodeUserInfoKey] as? UInt64 {
            return inode == folder.inode
        }
        return key == folder.key
    }

    // MARK: The app's defaults

    /// Records the app's defaults for one layout's options (Use as Defaults, Restore, undo).
    /// Only `scope`'s keys are kept; an empty value removes the record, so Finder's defaults and
    /// the built-in values apply again. Folders' own choices are never touched. The same value
    /// writes and posts nothing; a value that cannot be written still applies for this session.
    func setAppDefaults(_ value: FolderViewOverrides, for scope: ViewOptionsScope) {
        let value = value.keeping(scope)
        guard value != appDefaults[scope] else { return }
        guard !isWritingBatch else {
            queuedWrites.append(.defaults(value, scope))
            appDefaults[scope] = value
            NotificationCenter.default.post(name: Self.defaultsDidChangeNotification, object: self)
            return
        }
        writeAppDefaults(value, for: scope)
    }

    private func writeAppDefaults(_ value: FolderViewOverrides, for scope: ViewOptionsScope) {
        do {
            if value.isEmpty {
                let statement = try sql.prepared("DELETE FROM view_defaults WHERE scope = ?1")
                sql.bind(statement, 1, scope.rawValue)
                try sql.stepDone(statement)
            } else {
                let statement = try sql.prepared(
                    """
                    INSERT INTO view_defaults(scope, settings, updated) VALUES (?1, ?2, ?3)
                    ON CONFLICT(scope) DO UPDATE SET settings = excluded.settings, updated = excluded.updated
                    """)
                sql.bind(statement, 1, scope.rawValue)
                sql.bind(statement, 2, String(decoding: try encoder.encode(value), as: UTF8.self))
                sqlite3_bind_double(statement, 3, Date().timeIntervalSince1970)
                try sql.stepDone(statement)
            }
        } catch {
            Log.settings.error("Saving default view options failed: \(error.localizedDescription, privacy: .public)")
        }
        appDefaults[scope] = value
        NotificationCenter.default.post(name: Self.defaultsDidChangeNotification, object: self)
    }

    private func readAppDefaults() {
        do {
            let statement = try sql.prepared("SELECT scope, settings FROM view_defaults")
            defer { sqlite3_reset(statement) }
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                // Read leniently, like a folder's record; only the scope's own keys count.
                if let scope = ViewOptionsScope(rawValue: sql.text(statement, 0)) {
                    appDefaults[scope] = decodeOverrides(sql.text(statement, 1)).keeping(scope)
                }
                code = sqlite3_step(statement)
            }
            if code != SQLITE_DONE { throw sql.failure(code) }
        } catch {
            Log.settings.error("Reading default view options failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Apply to Subfolders

    /// Gives every target exactly `source` (a folder's own view options; window sizes are not
    /// view options and stay as they are), in one transaction. Rows vanished folders left at the
    /// targets' places are settled, so they can never later replace what Apply gave.
    ///
    /// With a settings file the write runs off the main thread on its own connection, so the
    /// app stays usable; choices made meanwhile are shown at once and written after it. Every
    /// window then applies its folder's settings again (one notification naming no folder).
    func applyViewOptions(_ source: FolderViewOverrides, to targets: [SubfolderTarget], on folder: FolderIdentity)
        async throws -> ApplyRecord
    {
        try await runBatch(vacuum: false) { mark in
            { connection, hooks in
                try SettingsBatchWriter.apply(
                    source, to: targets, on: folder, moveMark: mark, connection: connection, hooks: hooks)
            }
        }
    }

    /// Undoes an Apply: rows that still hold what it wrote go back to what they were, rows it
    /// removed come back. A folder changed since keeps its later choice. On a volume keyed by
    /// path, the rows are looked for where the folders renamed or moved since took them, never
    /// at the places they left, where another folder may stand now with choices of its own.
    /// Elsewhere a row put back names its folder's place now (`SettingsBatchWriter.located`).
    func revert(_ record: ApplyRecord) async throws {
        try await runBatch(vacuum: true) { mark in
            let moves = pathKeyedMoves(on: record.volume, from: record.moveMark, to: mark)
            return { connection, hooks in
                try SettingsBatchWriter.revert(record.following(moves), connection: connection, hooks: hooks)
            }
        }
    }

    /// Redoes an Apply: its source's options again, to the same subfolders, wherever they were
    /// renamed or moved since (by path, or by inode), and not to those deleted since. Its own
    /// record, for its undo.
    func reapply(_ record: ApplyRecord) async throws -> ApplyRecord {
        try await runBatch(vacuum: false) { mark in
            let moves = pathKeyedMoves(on: record.volume, from: record.moveMark, to: mark)
            return { connection, hooks in
                try SettingsBatchWriter.apply(
                    record.source, to: SettingsBatchWriter.located(record.following(moves).targets, on: record.folder),
                    on: record.folder, moveMark: mark, connection: connection, hooks: hooks)
            }
        }
    }

    /// `prepare` runs once the batch has its turn, with `batchMoveMark`, and gives the work done
    /// on the batch's connection.
    private func runBatch<Result: Sendable>(
        vacuum: Bool,
        _ prepare: (_ moveMark: Int) -> @Sendable (SQLiteConnection, SettingsBatchWriter.Hooks?) throws -> Result
    ) async throws -> Result {
        await beginBatch()
        let work = prepare(batchMoveMark)
        var hooks: SettingsBatchWriter.Hooks?
        #if DEBUG
            hooks = batchHooks
        #endif
        let outcome: Swift.Result<Result, any Error>
        if let databasePath {
            outcome = await Task.detached(priority: .userInitiated) { [hooks] in
                Swift.Result {
                    let connection = try SQLiteConnection(path: databasePath)
                    defer { connection.close() }
                    let result = try work(connection, hooks)
                    SettingsBatchWriter.compact(connection, vacuum: vacuum)
                    return result
                }
            }.value
        } else {
            // In memory there is no file another connection could open: the batch runs here.
            outcome = Swift.Result { try work(SQLiteConnection(borrowing: sql.handle), hooks) }
        }
        if case .failure(let error) = outcome {
            Log.settings.error("Apply to Subfolders failed: \(error.localizedDescription, privacy: .public)")
        }
        // Everything cached may be stale. Then the choices made meanwhile, in order (each
        // notifies its folder's windows), then every window applies its folder again.
        cache.removeAll()
        endBatch()
        if case .success = outcome { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
        return try outcome.get()
    }

    /// One batch at a time: a second waits for the first (and for the writes queued during it),
    /// which hands over to it in `endBatch`.
    private func beginBatch() async {
        if isWritingBatch {
            await withCheckedContinuation { batchWaiters.append($0) }
        } else {
            startBatch()
        }
    }

    private func startBatch() {
        isWritingBatch = true
        batchMoveMark = pathKeyedMoves.count
    }

    private func endBatch() {
        isWritingBatch = false
        let writes = queuedWrites
        queuedWrites = []
        for write in writes {
            switch write {
            // Read afresh: the cache was emptied when the batch ended.
            case .change(let change, let folder): update(folder, change)
            case .defaults(let value, let scope): writeAppDefaults(value, for: scope)
            case .moves(let moves): applyPathKeyedMoves(moves)
            }
        }
        if !batchWaiters.isEmpty {
            // The next batch starts with the flag already set: nothing can slip in between.
            startBatch()
            batchWaiters.removeFirst().resume()
        } else {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    /// Returns once no batch is writing and the choices queued during them are in the file.
    /// Quitting in the middle would roll the batch back and lose those choices, which the
    /// windows already show as made: the app waits for this before it quits.
    func waitUntilBatchesEnd() async {
        while isWritingBatch { await withCheckedContinuation { idleWaiters.append($0) } }
    }

    /// How many rows below a moved folder have their stored path rewritten at once.
    static let followMoveLimit = 5000

    // MARK: Following moved folders

    /// `folder` was at `old` when its row was last written. Rows are found by inode, so this
    /// only keeps the stored paths current: the folder's own, and those of rows under it whose
    /// folders moved with it (checked one by one, since a new folder may now stand at `old`).
    /// Bookkeeping only: if it cannot be written now (database busy or read-only), the
    /// settings that were read still apply, and the paths are brought up to date next time.
    /// Only for a folder at its identity's path: read under a path it has left (by a window yet
    /// to follow it), it would write that path back, where a folder made later would take its row.
    private func followMoveIfPossible(of folder: FolderIdentity, from old: String) {
        guard !isWritingBatch, folder.isInPlace else { return }
        do {
            try followMove(of: folder, from: old)
        } catch {
            Log.settings.error("Updating a moved folder's path failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func followMove(of folder: FolderIdentity, from old: String) throws {
        let new = folder.key.path
        let place = Place(of: folder)
        try sql.transaction {
            let own = try sql.prepared(
                """
                UPDATE folder_views SET path = ?3, updated = ?4, parent = ?5, name = ?6
                WHERE volume = ?1 AND inode = ?2
                """)
            sql.bind(own, 1, folder.key.volume)
            sqlite3_bind_int64(own, 2, Int64(bitPattern: folder.inode))
            sql.bind(own, 3, new)
            sqlite3_bind_double(own, 4, Date().timeIntervalSince1970)
            sql.bind(own, 5, place.parent)
            sql.bind(own, 6, place.name)
            try sql.stepDone(own)

            if !old.isEmpty {
                // Capped: after an Apply to Subfolders a renamed ancestor can hold hundreds of
                // thousands of rows (about 1 s per 200,000 on the main thread). Rows follow their
                // folders by inode anyway, and a row's path is corrected when its folder is shown
                // (`ownRow`) and checked before any adoption, so the rest stay correct.
                let below = try sql.prepared(
                    """
                    SELECT id, path, inode FROM folder_views
                    WHERE volume = ?1 AND inode IS NOT NULL AND path >= ?2 || '/' AND path < ?2 || '0'
                    ORDER BY length(path) LIMIT \(Self.followMoveLimit)
                    """)
                sql.bind(below, 1, folder.key.volume)
                sql.bind(below, 2, old)
                var rows: [(id: Int64, path: String, inode: UInt64)] = []
                while sqlite3_step(below) == SQLITE_ROW {
                    rows.append((
                        sqlite3_column_int64(below, 0), sql.text(below, 1),
                        UInt64(bitPattern: sqlite3_column_int64(below, 2))
                    ))
                }
                sqlite3_reset(below)

                let rename = try sql.prepared("UPDATE folder_views SET path = ?2 WHERE id = ?1")
                for row in rows {
                    let suffix = String(decoding: row.path.utf8.dropFirst(old.utf8.count), as: UTF8.self)
                    let moved = new.isEmpty ? String(suffix.dropFirst()) : new + suffix
                    var info = stat()
                    guard stat(folder.absolutePath(forRelative: moved), &info) == 0, UInt64(info.st_ino) == row.inode
                    else { continue }
                    sqlite3_reset(rename)
                    sqlite3_clear_bindings(rename)
                    sqlite3_bind_int64(rename, 1, row.id)
                    sql.bind(rename, 2, moved)
                    try sql.stepDone(rename)
                }
            }
        }
        Log.settings.info("Folder settings followed a moved folder")
    }

    /// Windows saw folders renamed or moved: each pair is where a folder was shown and where it
    /// is now. On volumes with persistent inodes rows follow by themselves; on the others (FAT,
    /// exFAT, some network shares) rows are keyed by path, so each folder's row and the rows of
    /// the folders inside it move to the new path here.
    ///
    /// All the moves seen at one time are applied together, every moved row being read before
    /// any is written, so two folders that swapped names keep their own settings. A move told
    /// again changes nothing (its rows are no longer at the old path), and only rows at the
    /// exact places the moved rows go to are replaced, so a folder and its subfolder followed
    /// by two windows, in either order, keep theirs. A folder told at its own place stays, with
    /// what it holds, when a folder above it moves away around it.
    func foldersMoved(_ moves: [(old: FolderIdentity, new: FolderIdentity)]) {
        let moves = moves.filter { move in
            !move.old.supportsPersistentIDs && !move.new.supportsPersistentIDs
                && move.old.key.volume == move.new.key.volume && !move.old.key.path.isEmpty
                && !move.new.key.path.isEmpty
        }
        guard moves.contains(where: { !sameBytes($0.old.key.path, $0.new.key.path) }) else { return }
        // Told at once, even during a batch: an undo made meanwhile must find its folder there.
        pathKeyedMoves.append(moves)
        guard !isWritingBatch else {
            queuedWrites.append(.moves(moves))
            return
        }
        applyPathKeyedMoves(moves)
    }

    /// How many batches of path-keyed moves were told so far: taken with a folder kept for later
    /// (an undo), so `folder(_:followedSince:)` finds it where it is then.
    var pathKeyedMoveMark: Int { pathKeyedMoves.count }

    /// Where `folder`, kept for later (the undo of Restore to Defaults, a window size recorded
    /// once it settles), is now: written as it was kept, its choices would land at the place it
    /// was renamed away from, where a folder made later would find them. On volumes keyed by
    /// path, given the path-keyed moves told since `mark`, each batch applied as one, as
    /// `foldersMoved` does (two folders that swapped names each go to the other's place).
    /// Elsewhere by its inode (`locatedNow`): nil when it is gone.
    func folder(_ folder: FolderIdentity, followedSince mark: Int) -> FolderIdentity? {
        guard !folder.supportsPersistentIDs else { return folder.locatedNow() }
        let moves = pathKeyedMoves(on: folder.key.volume, from: mark, to: pathKeyedMoves.count)
        let path = FolderPath.following(folder.key.path, through: moves)
        guard !sameBytes(path, folder.key.path) else { return folder }
        return FolderIdentity(
            key: FolderKey(volume: folder.key.volume, path: path),
            url: URL(fileURLWithPath: folder.absolutePath(forRelative: path), isDirectory: true),
            inode: folder.inode, volumeRootPath: folder.volumeRootPath, supportsPersistentIDs: false)
    }

    /// The moves told on `volume` from `mark` up to `end` (a later mark), batch by batch, as
    /// volume-relative paths.
    private func pathKeyedMoves(on volume: String, from mark: Int, to end: Int) -> [[(old: String, new: String)]] {
        guard mark >= 0, mark < end, end <= pathKeyedMoves.count else { return [] }
        return pathKeyedMoves[mark..<end].compactMap { batch in
            let moves = batch.filter { $0.old.key.volume == volume }.map { (old: $0.old.key.path, new: $0.new.key.path) }
            return moves.isEmpty ? nil : moves
        }
    }

    private func applyPathKeyedMoves(_ moves: [(old: FolderIdentity, new: FolderIdentity)]) {
        var movedKeys: [FolderKey] = []
        for (volume, moves) in Dictionary(grouping: moves, by: { $0.old.key.volume }) {
            do {
                if try movePathKeyedRows(on: volume, moves.map { ($0.old.key.path, $0.new.key.path) }) {
                    movedKeys += moves.filter { !sameBytes($0.old.key.path, $0.new.key.path) }.map(\.new.key)
                }
            } catch {
                Log.settings.error("Moving a folder's settings failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard !movedKeys.isEmpty else { return }
        cache.removeAll()
        for key in movedKeys {
            NotificationCenter.default.post(
                name: Self.didChangeNotification, object: self, userInfo: [Self.keyUserInfoKey: key])
        }
    }

    /// One folder seen moved; see `foldersMoved(_:)`.
    func folder(_ old: FolderIdentity, movedTo new: FolderIdentity) {
        foldersMoved([(old, new)])
    }

    /// False when no row was at any of the old paths.
    private func movePathKeyedRows(on volume: String, _ moves: [(old: String, new: String)]) throws -> Bool {
        // Nothing found returns false from the transaction, which commits (it only read).
        return try sql.transaction {
            let select = try sql.prepared(
                """
                SELECT id, path, settings, updated FROM folder_views WHERE volume = ?1 AND inode IS NULL
                  AND (path = ?2 OR (path >= ?2 || '/' AND path < ?2 || '0'))
                """)
            var rows: [Int64: (path: String, settings: String, updated: Double)] = [:]
            for move in moves where !sameBytes(move.old, move.new) {
                sqlite3_reset(select)
                sqlite3_clear_bindings(select)
                sql.bind(select, 1, volume)
                sql.bind(select, 2, move.old)
                while sqlite3_step(select) == SQLITE_ROW {
                    rows[sqlite3_column_int64(select, 0)] =
                        (sql.text(select, 1), sql.text(select, 2), sqlite3_column_double(select, 3))
                }
                sqlite3_reset(select)
            }
            guard !rows.isEmpty else { return false }
            for id in rows.keys { try delete(id: id) }
            // A row goes with the innermost moved folder that holds it. What was stored at its
            // new place belonged to a folder that is no longer there.
            let place = try sql.prepared(
                """
                INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES (?1, NULL, ?2, ?3, ?4)
                ON CONFLICT(volume, path) WHERE inode IS NULL
                DO UPDATE SET settings = excluded.settings, updated = excluded.updated
                """)
            for row in rows.values {
                guard let path = FolderPath.moved(row.path, by: moves) else { continue }
                sql.bind(place, 1, volume)
                sql.bind(place, 2, path)
                sql.bind(place, 3, row.settings)
                sqlite3_bind_double(place, 4, row.updated)
                try sql.stepDone(place)
            }
            return true
        }
    }

    private func delete(id: Int64) throws {
        let statement = try sql.prepared("DELETE FROM folder_views WHERE id = ?1")
        sqlite3_bind_int64(statement, 1, id)
        try sql.stepDone(statement)
    }

    // MARK: Diagnostics (tests and scripts)

    var storedFolderCount: Int {
        (try? sql.prepared("SELECT count(*) FROM folder_views")).map { statement in
            defer { sqlite3_reset(statement) }
            return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
        } ?? 0
    }

    /// Forgets cached rows so the next read comes from the database.
    func discardCache() { cache.removeAll() }

    // MARK: Schema and upkeep

    /// Brings the database to version 4 in one transaction. Version 4 adds the app's defaults
    /// table; the folders' new options live in their JSON, so `folder_views` is unchanged and a
    /// version-3 build can still read it.
    private func migrate() throws {
        let statement = try sql.prepared("PRAGMA user_version")
        let version = sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : 0
        sqlite3_reset(statement)
        guard version < 4 else { return }
        try sql.transaction {
            if version < 3 { try migrateToVersion3(from: version) }
            try sql.execute(
                """
                CREATE TABLE IF NOT EXISTS view_defaults(
                    scope TEXT PRIMARY KEY CHECK (scope IN ('list', 'thumbnails')),
                    settings TEXT NOT NULL,
                    updated REAL NOT NULL
                ) WITHOUT ROWID;
                """)
            try sql.execute("PRAGMA user_version = 4")
        }
    }

    /// The version 0, 1 and 2 steps, inside `migrate`'s transaction.
    private func migrateToVersion3(from version: Int32) throws {
        if version == 2 {
            try sql.execute(
                """
                ALTER TABLE folder_views ADD COLUMN parent INTEGER;
                ALTER TABLE folder_views ADD COLUMN name TEXT;
                """)
        } else {
            try sql.execute(
                """
                CREATE TABLE IF NOT EXISTS folder_views(
                    id INTEGER PRIMARY KEY,
                    volume TEXT NOT NULL,
                    inode INTEGER,
                    path TEXT NOT NULL,
                    settings TEXT NOT NULL,
                    updated REAL NOT NULL,
                    parent INTEGER,
                    name TEXT
                );
                """)
        }
        try sql.execute(
            """
            CREATE UNIQUE INDEX IF NOT EXISTS folder_views_folder ON folder_views(volume, inode) WHERE inode IS NOT NULL;
            CREATE UNIQUE INDEX IF NOT EXISTS folder_views_path_only ON folder_views(volume, path) WHERE inode IS NULL;
            CREATE INDEX IF NOT EXISTS folder_views_path ON folder_views(volume, path);
            CREATE INDEX IF NOT EXISTS folder_views_place ON folder_views(volume, parent, name);
            """)
        if version == 1 {
            // Version 1 keyed rows by path. The most recent row per folder keeps its inode;
            // rows that lost to it (inodes repeat on FAT volumes) are kept by path.
            try sql.execute(
                """
                INSERT OR IGNORE INTO folder_views(volume, inode, path, settings, updated)
                SELECT volume, inode, path, settings, updated FROM folder_settings ORDER BY updated DESC;
                INSERT INTO folder_views(volume, inode, path, settings, updated)
                SELECT volume, NULL, path, settings, updated FROM folder_settings f
                WHERE NOT EXISTS (SELECT 1 FROM folder_views v WHERE v.volume = f.volume AND v.path = f.path);
                DROP TABLE folder_settings;
                """)
        }
    }

    /// Incremental auto-vacuum lets the file give space back after large removals (an undone
    /// Apply to Subfolders). Turning it on takes a VACUUM, tried once per launch until it
    /// succeeds. It never waits: when another instance holds the file (an installed copy next
    /// to a Debug build), it is skipped for this launch. A failure never stops the store.
    private func enableIncrementalVacuum() {
        guard let statement = try? sql.prepared("PRAGMA auto_vacuum") else { return }
        let mode = sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : -1
        sqlite3_reset(statement)
        guard mode != 2 else { return }
        sqlite3_busy_timeout(sql.handle, 0)
        defer { sqlite3_busy_timeout(sql.handle, Self.busyTimeoutMilliseconds) }
        do {
            try sql.execute("PRAGMA auto_vacuum = INCREMENTAL")
            try sql.execute("VACUUM")
        } catch FolderSettingsStoreError.sqlite(let code, let message)
            where code & 0xff == SQLITE_BUSY || code & 0xff == SQLITE_LOCKED
        {
            Log.settings.info("Settings file in use elsewhere, auto-vacuum left for later: \(message, privacy: .public)")
        } catch {
            Log.settings.error("Turning on auto-vacuum failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func decodeOverrides(_ json: String) -> FolderViewOverrides {
        do {
            return try decoder.decode(FolderViewOverrides.self, from: Data(json.utf8))
        } catch {
            Log.settings.error("Unreadable folder settings ignored: \(error.localizedDescription, privacy: .public)")
            return FolderViewOverrides()
        }
    }

    /// Paths compare byte for byte: a rename that only changes case or Unicode normalisation
    /// is still a rename, although Swift's `==` calls the two names equal.
    private func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
}

/// Where a folder stands: the inode of the folder holding it, and its name there.
private nonisolated struct Place {
    var parent: UInt64?
    var name: String

    init(of folder: FolderIdentity) {
        let path = folder.key.path
        name = FolderPath.lastComponent(of: path)
        var info = stat()
        let parentPath = (folder.path as NSString).deletingLastPathComponent
        parent = !path.isEmpty && stat(parentPath, &info) == 0 ? UInt64(info.st_ino) : nil
    }
}

private nonisolated struct CacheKey: Hashable {
    var volume: String
    var inode: UInt64?
    /// Bytes, as rows compare: two names that differ only in Unicode normalisation are two
    /// folders where a volume keeps both (a share served from Linux), and Strings call them equal.
    var path: [UInt8]?

    init(_ folder: FolderIdentity) {
        volume = folder.key.volume
        if folder.supportsPersistentIDs {
            inode = folder.inode
        } else {
            path = Array(folder.key.path.utf8)
        }
    }
}

nonisolated enum FolderLocation: Equatable {
    case at(String)
    /// Deleted.
    case gone
    /// In a Trash: gone for a folder made at its place, which takes its row
    /// (`adoptRowLeftAtPath`, `isGone`), but alive, so a choice kept for it (an undo, a redo)
    /// is still written, where Put Back finds it.
    case inTrash
    /// Could not be told (for instance no permission): treated as still existing.
    case unknown

    /// Deleted or in a Trash: its place is free for a folder made there.
    var isGone: Bool { self == .gone || self == .inTrash }
}

extension FolderIdentity {
    /// Where the folder with `inode` on this folder's volume is now, by asking the file system
    /// for the path of that object. Only meaningful where `supportsPersistentIDs` is true. The
    /// volume is the one at this folder's path or, when nothing is there any more (a folder kept
    /// for later, moved since), at the nearest folder above it, never above the volume's root
    /// nor at "/" (the startup disk's System volume; its folders are on its Data volume).
    nonisolated func locationOfFolder(withInode inode: UInt64) -> FolderLocation {
        var volume = statfs()
        var place = path
        while statfs(place, &volume) != 0 {
            guard place != volumeRootPath, let parent = FolderPath.parent(of: place), parent != "/" else { return .unknown }
            place = parent
        }
        var fsid = volume.f_fsid
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fsgetpath(&buffer, buffer.count, &fsid, inode) >= 0 else {
            return errno == ENOENT ? .gone : .unknown
        }
        let found = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let components = found.split(separator: "/")
        if components.contains(".Trash") || components.contains(".Trashes") { return .inTrash }
        return .at(found)
    }

    /// Whether the folder at this folder's path is this one.
    nonisolated var isInPlace: Bool {
        var info = stat()
        return stat(path, &info) == 0 && UInt64(info.st_ino) == inode
    }

    /// This folder where it is now, found by its inode (where inodes last), so a choice written
    /// for it later names its place now, never one it left. Itself when it is in place (one
    /// `stat`; also in a Trash, shown there), moved to a Trash since (written where it was, for
    /// Put Back to find: an undo there wrote nothing [fatfix round 3 check, `trashundo.sh apfs`]),
    /// or its place cannot be told; nil when it is deleted or another folder answers where it is.
    nonisolated func locatedNow() -> FolderIdentity? {
        guard !isInPlace else { return self }
        switch locationOfFolder(withInode: inode) {
        case .gone: return nil
        case .inTrash, .unknown: return self
        case .at(let path):
            guard let found = FolderIdentity.resolve(URL(fileURLWithPath: path, isDirectory: true)),
                found.key.volume == key.volume, found.inode == inode
            else { return nil }
            return found
        }
    }
}
