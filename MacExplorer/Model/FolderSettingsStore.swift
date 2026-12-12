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

/// Per-folder view settings backed by a single local SQLite database (never writing `.DS_Store`).
///
/// - Volumes with persistent IDs (APFS, HFS+): keyed by `(volume, inode)` so settings follow
///   folders across renames and moves automatically.
/// - Volumes without persistent IDs (FAT, exFAT, network shares): keyed cleanly by `(volume, path)`.
/// - Sparse overrides resolve dynamically over app defaults (`Use as Defaults`) and Finder defaults.
final class FolderSettingsStore {
    nonisolated static let didChangeNotification = Notification.Name("MXFolderSettingsDidChange")
    nonisolated static let keyUserInfoKey = "key"
    nonisolated static let inodeUserInfoKey = "inode"
    nonisolated static let defaultsDidChangeNotification = Notification.Name("MXFolderViewDefaultsDidChange")

    nonisolated static let busyTimeoutMilliseconds: Int32 = 2000
    private static let cacheLimit = 4096

    let finderDefaults: ViewDefaults
    private(set) var appDefaults = ViewDefaults()

    private let sql: SQLiteConnection
    private let databasePath: String?
    private var cache: [CacheKey: (path: String, overrides: FolderViewOverrides)] = [:]
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()

    private(set) var isWritingBatch = false
    private var queuedWrites: [QueuedWrite] = []
    private var batchWaiters: [CheckedContinuation<Void, Never>] = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    #if DEBUG
        var batchHooks: SettingsBatchWriter.Hooks?

        var storedFolderCount: Int {
            guard let statement = try? sql.prepared("SELECT COUNT(*) FROM folder_views"),
                (try? sql.stepRow(statement)) == true
            else { return 0 }
            let count = Int(sqlite3_column_int64(statement, 0))
            sqlite3_reset(statement)
            return count
        }

        func discardCache() {
            cache.removeAll()
        }
    #endif

    private enum QueuedWrite {
        case change((inout FolderViewOverrides) -> Void, FolderIdentity)
        case defaults(FolderViewOverrides, ViewOptionsScope)
    }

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
        try readAppDefaults()
    }

    isolated deinit {
        close()
    }

    func close() {
        sql.close()
    }

    // MARK: Reading

    func settings(for folder: FolderIdentity) -> FolderViewSettings {
        FolderViewSettings(own: overrides(for: folder), defaults: [appDefaults, finderDefaults])
    }

    func defaultSettings(for scope: ViewOptionsScope) -> FolderViewSettings {
        var own = FolderViewOverrides()
        own.layout = scope
        return FolderViewSettings(own: own, defaults: [appDefaults, finderDefaults])
    }

    func overrides(for folder: FolderIdentity) -> FolderViewOverrides {
        let cacheKey = CacheKey(folder)
        if let cached = cache[cacheKey] {
            if sameBytes(cached.path, folder.key.path) { return cached.overrides }
            if !isWritingBatch, !cached.overrides.isEmpty, folder.supportsPersistentIDs {
                updateStoredPath(of: folder)
                storeInCache(cacheKey, path: folder.key.path, overrides: cached.overrides)
                return cached.overrides
            }
            if isWritingBatch, !cached.overrides.isEmpty { return cached.overrides }
            cache[cacheKey] = nil
        }
        do {
            let result: FolderViewOverrides
            if folder.supportsPersistentIDs {
                result = try ownRow(of: folder) ?? FolderViewOverrides()
            } else {
                result = try pathRow(of: folder) ?? FolderViewOverrides()
            }
            if !isWritingBatch {
                storeInCache(cacheKey, path: folder.key.path, overrides: result)
            }
            return result
        } catch {
            Log.settings.error("Reading settings failed: \(error.localizedDescription, privacy: .public)")
            return FolderViewOverrides()
        }
    }

    static func change(_ notification: Notification, concerns folder: FolderIdentity?) -> Bool {
        guard let folder else { return false }
        // Broadcast notification (e.g. Apply to Subfolders or revert) concerns every folder.
        guard let key = notification.userInfo?[Self.keyUserInfoKey] as? FolderKey else { return true }
        guard key.volume == folder.key.volume else { return false }
        if folder.supportsPersistentIDs,
            let inode = notification.userInfo?[Self.inodeUserInfoKey] as? UInt64
        {
            return inode == folder.inode
        }
        return key.path.utf8.elementsEqual(folder.key.path.utf8)
    }

    // MARK: Writing

    /// Updates a folder's overrides. Returns `false` if persistence failed (leaving cache untouched
    /// so a subsequent retry actually persists).
    @discardableResult
    func update(_ folder: FolderIdentity, _ change: @escaping (inout FolderViewOverrides) -> Void) -> Bool {
        var value = overrides(for: folder)
        let old = value
        change(&value)
        guard value != old else { return true }
        guard !isWritingBatch else {
            queue(change, showing: value, for: folder)
            return true
        }
        return set(value, for: folder)
    }

    /// Records a user pick, keeping only options whose shown value actually changed.
    @discardableResult
    func userChose(_ folder: FolderIdentity, _ change: @escaping (inout FolderViewOverrides) -> Void) -> Bool {
        let defaultsSnapshot = [appDefaults, finderDefaults]
        return update(folder) { value in
            let old = value
            change(&value)
            value = value.keepingOnlyRealChanges(from: old, defaults: defaultsSnapshot)
        }
    }

    /// Persists `value` for `folder`. Never mutates the in-memory cache or notifies observers if
    /// SQLite fails, preventing stale optimistic cache entries from blocking retries.
    @discardableResult
    func set(_ value: FolderViewOverrides, for folder: FolderIdentity) -> Bool {
        guard !isWritingBatch else {
            queue({ $0 = value }, showing: value, for: folder)
            return true
        }
        guard let folder = value.isEmpty || !folder.supportsPersistentIDs ? folder : folder.locatedNow() else {
            return false
        }
        do {
            if value.isEmpty {
                let statement: OpaquePointer
                if folder.supportsPersistentIDs {
                    statement = try sql.prepared("DELETE FROM folder_views WHERE volume = ?1 AND inode = ?2")
                    sql.bind(statement, 2, folder.inode)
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
                    sql.bind(statement, 2, folder.inode)
                    let place = Place(of: folder)
                    sql.bind(statement, 6, place.parent)
                    sql.bind(statement, 7, place.name)
                } else {
                    statement = try sql.prepared(
                        """
                        INSERT INTO folder_views(volume, inode, path, settings, updated)
                        VALUES (?1, NULL, ?3, ?4, ?5)
                        ON CONFLICT(volume, path) WHERE inode IS NULL
                        DO UPDATE SET settings = excluded.settings, updated = excluded.updated
                        """)
                }
                sql.bind(statement, 1, folder.key.volume)
                sql.bind(statement, 3, folder.key.path)
                sql.bind(statement, 4, json)
                sql.bind(statement, 5, Date().timeIntervalSince1970)
                try sql.stepDone(statement)
            }
        } catch {
            Log.settings.error("Saving settings failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        storeInCache(CacheKey(folder), path: folder.key.path, overrides: value)
        postChange(of: folder)
        return true
    }

    @discardableResult
    func setAppDefaults(_ value: FolderViewOverrides, for scope: ViewOptionsScope) -> Bool {
        let kept = value.keeping(scope)
        guard kept != appDefaults[scope] else { return true }
        guard !isWritingBatch else {
            appDefaults[scope] = kept
            queuedWrites.append(.defaults(kept, scope))
            NotificationCenter.default.post(name: Self.defaultsDidChangeNotification, object: self)
            return true
        }
        return writeAppDefaults(kept, for: scope)
    }

    @discardableResult
    private func writeAppDefaults(_ value: FolderViewOverrides, for scope: ViewOptionsScope) -> Bool {
        do {
            if value.isEmpty {
                let statement = try sql.prepared("DELETE FROM view_defaults WHERE scope = ?1")
                sql.bind(statement, 1, scope.rawValue)
                try sql.stepDone(statement)
            } else {
                let json = String(decoding: try encoder.encode(value), as: UTF8.self)
                let statement = try sql.prepared(
                    """
                    INSERT INTO view_defaults(scope, settings, updated)
                    VALUES (?1, ?2, ?3)
                    ON CONFLICT(scope) DO UPDATE SET settings = excluded.settings, updated = excluded.updated
                    """)
                sql.bind(statement, 1, scope.rawValue)
                sql.bind(statement, 2, json)
                sql.bind(statement, 3, Date().timeIntervalSince1970)
                try sql.stepDone(statement)
            }
        } catch {
            Log.settings.error("Saving default view options failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        appDefaults[scope] = value
        NotificationCenter.default.post(name: Self.defaultsDidChangeNotification, object: self)
        return true
    }

    // MARK: Apply to Subfolders (Batch Operations)

    func applyViewOptions(_ source: FolderViewOverrides, to targets: [SubfolderTarget], on folder: FolderIdentity)
        async throws -> ApplyRecord
    {
        try await runBatch { connection, hooks in
            try SettingsBatchWriter.apply(source, to: targets, on: folder, connection: connection, hooks: hooks)
        }
    }

    func revert(_ record: ApplyRecord) async throws {
        try await runBatch { connection, hooks in
            try SettingsBatchWriter.undo(record, connection: connection, hooks: hooks)
        }
    }

    func reapply(_ record: ApplyRecord) async throws -> ApplyRecord {
        try await runBatch { connection, hooks in
            try SettingsBatchWriter.apply(record.source, to: record.targets, on: record.folder, connection: connection, hooks: hooks)
        }
    }

    func waitUntilBatchesEnd() async {
        guard isWritingBatch else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func runBatch<T: Sendable>(
        _ work: @escaping @Sendable (SQLiteConnection, SettingsBatchWriter.Hooks?) throws -> T
    ) async throws -> T {
        while isWritingBatch {
            await withCheckedContinuation { batchWaiters.append($0) }
        }
        isWritingBatch = true
        defer { endBatch() }
        #if DEBUG
            let hooks = batchHooks
        #else
            let hooks: SettingsBatchWriter.Hooks? = nil
        #endif
        if let path = databasePath {
            return try await Task.detached(priority: .userInitiated) {
                let connection = try SQLiteConnection(path: path, create: false, busyTimeoutMilliseconds: Self.busyTimeoutMilliseconds)
                defer { connection.close() }
                return try work(connection, hooks)
            }.value
        } else {
            let borrowed = SQLiteConnection(borrowing: sql.handle)
            defer { borrowed.close() }
            return try work(borrowed, hooks)
        }
    }

    private func endBatch() {
        isWritingBatch = false
        cache.removeAll()
        let pending = queuedWrites
        queuedWrites.removeAll()
        for write in pending {
            switch write {
            case .change(let change, let folder):
                _ = update(folder, change)
            case .defaults(let value, let scope):
                _ = writeAppDefaults(value, for: scope)
            }
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        if !batchWaiters.isEmpty {
            batchWaiters.removeFirst().resume()
        } else {
            let waiters = idleWaiters
            idleWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    private func queue(
        _ change: @escaping (inout FolderViewOverrides) -> Void, showing value: FolderViewOverrides,
        for folder: FolderIdentity
    ) {
        queuedWrites.append(.change(change, folder))
        storeInCache(CacheKey(folder), path: folder.key.path, overrides: value)
        postChange(of: folder)
    }

    // MARK: Queries

    private func ownRow(of folder: FolderIdentity) throws -> FolderViewOverrides? {
        let statement = try sql.prepared("SELECT path, settings FROM folder_views WHERE volume = ?1 AND inode = ?2")
        sql.bind(statement, 1, folder.key.volume)
        sql.bind(statement, 2, folder.inode)
        guard try sql.stepRow(statement) else { return nil }
        let storedPath = sql.text(statement, 0)
        let json = sql.text(statement, 1)
        sqlite3_reset(statement)
        if !isWritingBatch, !sameBytes(storedPath, folder.key.path) {
            updateStoredPath(of: folder)
        }
        return decodeOverrides(json)
    }

    private func pathRow(of folder: FolderIdentity) throws -> FolderViewOverrides? {
        let statement = try sql.prepared(
            "SELECT settings FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL")
        sql.bind(statement, 1, folder.key.volume)
        sql.bind(statement, 2, folder.key.path)
        guard try sql.stepRow(statement) else { return nil }
        let json = sql.text(statement, 0)
        sqlite3_reset(statement)
        return decodeOverrides(json)
    }

    private func updateStoredPath(of folder: FolderIdentity) {
        do {
            let statement = try sql.prepared(
                "UPDATE folder_views SET path = ?3, parent = ?4, name = ?5 WHERE volume = ?1 AND inode = ?2")
            sql.bind(statement, 1, folder.key.volume)
            sql.bind(statement, 2, folder.inode)
            sql.bind(statement, 3, folder.key.path)
            let place = Place(of: folder)
            sql.bind(statement, 4, place.parent)
            sql.bind(statement, 5, place.name)
            try sql.stepDone(statement)
        } catch {
            Log.settings.error("Updating moved folder path failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func readAppDefaults() throws {
        var loaded = ViewDefaults()
        let statement = try sql.prepared("SELECT scope, settings FROM view_defaults")
        while try sql.stepRow(statement) {
            guard let scope = ViewOptionsScope(rawValue: sql.text(statement, 0)) else { continue }
            loaded[scope] = decodeOverrides(sql.text(statement, 1)).keeping(scope)
        }
        appDefaults = loaded
    }

    // MARK: Schema

    private static let currentSchemaVersion: Int32 = 9

    private func migrate() throws {
        let initialVersion = try schemaVersion()
        guard initialVersion < Self.currentSchemaVersion else { return }
        if initialVersion == 0 {
            try sql.execute("PRAGMA auto_vacuum = INCREMENTAL")
        }
        try sql.transaction {
            let version = try schemaVersion()
            guard version < Self.currentSchemaVersion else { return }
            if version < 2 {
                try createViewsTable(migratingFromV1: version == 1)
            }
            if version < 4 {
                try sql.execute(
                    """
                    CREATE TABLE IF NOT EXISTS view_defaults (
                        scope    TEXT PRIMARY KEY,
                        settings TEXT NOT NULL,
                        updated  REAL NOT NULL
                    );
                    """)
                try addColumnIfMissing("parent", definition: "INTEGER")
                try addColumnIfMissing("name", definition: "TEXT")
            }
            try sql.execute("PRAGMA user_version = \(Self.currentSchemaVersion)")
        }
    }

    private func schemaVersion() throws -> Int32 {
        let statement = try sql.prepared("PRAGMA user_version")
        guard try sql.stepRow(statement) else { return 0 }
        let version = sqlite3_column_int(statement, 0)
        sqlite3_reset(statement)
        return version
    }

    private func addColumnIfMissing(_ name: String, definition: String) throws {
        let info = try sql.prepared("PRAGMA table_info(folder_views)")
        var columns: Set<String> = []
        while try sql.stepRow(info) {
            columns.insert(sql.text(info, 1))
        }
        if !columns.contains(name) {
            try sql.execute("ALTER TABLE folder_views ADD COLUMN \(name) \(definition)")
        }
    }

    private func createViewsTable(migratingFromV1: Bool) throws {
        try sql.execute(
            """
            CREATE TABLE IF NOT EXISTS folder_views (
                id       INTEGER PRIMARY KEY,
                volume   TEXT NOT NULL,
                inode    INTEGER,
                path     TEXT NOT NULL,
                settings TEXT NOT NULL,
                updated  REAL NOT NULL,
                parent   INTEGER,
                name     TEXT
            );
            CREATE UNIQUE INDEX IF NOT EXISTS folder_views_inode
                ON folder_views(volume, inode) WHERE inode IS NOT NULL;
            CREATE UNIQUE INDEX IF NOT EXISTS folder_views_path_only
                ON folder_views(volume, path) WHERE inode IS NULL;
            CREATE INDEX IF NOT EXISTS folder_views_path
                ON folder_views(volume, path);
            """)
        if migratingFromV1 {
            try sql.execute(
                """
                INSERT OR IGNORE INTO folder_views(volume, inode, path, settings, updated)
                SELECT volume, inode, path, settings, updated FROM folder_settings ORDER BY updated DESC;
                INSERT OR IGNORE INTO folder_views(volume, inode, path, settings, updated)
                SELECT volume, NULL, path, settings, updated FROM folder_settings f
                WHERE NOT EXISTS (SELECT 1 FROM folder_views v WHERE v.volume = f.volume AND v.path = f.path);
                DROP TABLE folder_settings;
                """)
        }
    }

    // MARK: Helpers

    private func storeInCache(_ key: CacheKey, path: String, overrides: FolderViewOverrides) {
        if cache.count >= Self.cacheLimit, cache[key] == nil {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = (path, overrides)
    }

    private func postChange(of folder: FolderIdentity) {
        var info: [AnyHashable: Any] = [Self.keyUserInfoKey: folder.key]
        if folder.supportsPersistentIDs { info[Self.inodeUserInfoKey] = folder.inode }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: info)
    }

    private func decodeOverrides(_ json: String) -> FolderViewOverrides {
        do {
            return try decoder.decode(FolderViewOverrides.self, from: Data(json.utf8))
        } catch {
            Log.settings.error("Unreadable folder settings ignored: \(error.localizedDescription, privacy: .public)")
            return FolderViewOverrides()
        }
    }

    private func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
}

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
