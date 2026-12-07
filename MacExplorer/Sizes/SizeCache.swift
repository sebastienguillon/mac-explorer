import Foundation
import SQLite3
import os

/// One cached folder size: a row the list showed (role 0) or a big subtree found on the way
/// (a checkpoint, role 1) that later walks compose from instead of entering it again.
nonisolated struct CachedSize: Sendable, Equatable {
    enum Role: Int, Sendable {
        case shown = 0
        case checkpoint = 1
    }

    /// Absolute, normalised (`FolderPath.normalised`): FSEvents speaks absolute paths.
    var path: String
    /// Checks the row still belongs to the folder at `path` (nil where the volume has no IDs).
    var fileID: UInt64?
    var size: FolderSize
    /// `FSEventsGetCurrentEventId()` when the walk started: later events make it dirty (§4.6).
    var eventID: UInt64
    /// Events up to this ID are known to be reflected in `dirty` (history replay).
    var checkedID: UInt64
    /// Wall-clock seconds since 2001 (`Date.timeIntervalSinceReferenceDate`).
    var computed: Double
    /// Until when (wall clock, seconds since 2001) a stream watched the row's folders and the
    /// path above them: no folder on that path was moved unseen before then (§4.6, rows that
    /// come back into view). `computed` until it is watched again.
    var checkedAt: Double
    var walkMilliseconds: Int
    var lastUsed: Double
    var role: Role
    var dirty = false

    init(
        path: String, fileID: UInt64?, size: FolderSize, eventID: UInt64, checkedID: UInt64? = nil,
        computed: Double = Date().timeIntervalSinceReferenceDate, checkedAt: Double? = nil, walkMilliseconds: Int = 0,
        lastUsed: Double? = nil, role: Role = .shown, dirty: Bool = false
    ) {
        self.path = path
        self.fileID = fileID
        self.size = size
        self.eventID = eventID
        self.checkedID = checkedID ?? eventID
        self.computed = computed
        self.checkedAt = checkedAt ?? computed
        self.walkMilliseconds = walkMilliseconds
        self.lastUsed = lastUsed ?? computed
        self.role = role
        self.dirty = dirty
    }
}

/// Where folder sizes are kept between walks. Two of them: a file that outlives the app
/// (`SQLiteSizeCache`) and a session's memory (`MemorySizeCache`) for what must not or need
/// not be written down (§4.5).
@MainActor protocol SizeCacheStore: AnyObject {
    func row(volume: String, path: String) -> CachedSize?
    /// Clean rows and checkpoints strictly below `root`, with their file IDs and checked IDs:
    /// a Sendable snapshot a walk composes from.
    func composable(volume: String, under root: String) -> [String: Checkpoint]
    /// Inserts or updates, in one transaction. A checkpoint saved over a row that was shown
    /// keeps that row's role, walk time and last use (it is still a row the list showed).
    func save(volume: String, rows: [CachedSize])
    func delete(volume: String, paths: [String])
    func markDirty(volume: String, paths: [String])
    /// `root` and its subtree: events up to `eventID` are reflected (it was watched until then,
    /// and the path above it until `time`) in every row checked through `watchedFrom` or later,
    /// the event the watch began after. An older row keeps its ID and its time: the events
    /// between it and `watchedFrom` were never seen.
    func setChecked(volume: String, at root: String, through eventID: UInt64, watchedFrom: UInt64, time: Double)
    func oldestChecked(volume: String, under root: String) -> UInt64?
    /// The oldest `checkedAt` at `root` and below it: since when a folder above them may have
    /// moved unseen.
    func oldestCheckedAt(volume: String, under root: String) -> Double?
    /// Whether a row lies at `root` or below it (the stream may leave out only places holding
    /// none: their changes would never arrive).
    func hasRows(volume: String, atOrUnder root: String) -> Bool
    func deleteSubtree(volume: String, root: String, includingRoot: Bool)
    /// (Step-2 review round 3) Deletes the rows at `root` and below it computed and checked before
    /// event `id` (`event_id` and `checked_id` both lower); returns their paths.
    func deleteSubtree(volume: String, root: String, before id: UInt64) -> [String]
    /// Every cached path of the volume (the service's in-memory index, loaded once per session).
    func paths(volume: String) -> [String]
    /// The skipped places of every row of the volume that has some, by path.
    func skippedRoots(volume: String) -> [String: [String]]
    /// `.none`: never recorded; `.some(nil)`: recorded without FSEvents history.
    func volumeUUID(_ volume: String) -> String??
    func setVolumeUUID(_ volume: String, _ uuid: String?)
    func dropVolume(_ volume: String)
    func bumpLastUsed(volume: String, paths: [String])
    /// Deletes rows until at most `keepingAtMost` are left, never one whose path is in `keep`.
    func evict(keepingAtMost: Int, keep: Set<String>)
    var rowCount: Int { get }
    var dirtyCount: Int { get }
    /// The file, or nil in memory.
    var fileURL: URL? { get }
}

/// The size cache in SQLite: `FolderSizes-2.sqlite` (the schema version is in the name, so a
/// Debug build and the installed app with different schemas never destroy each other's
/// file), or an in-memory database.
///
/// Opening: a corrupt file is deleted and made again; a busy one (another instance holds it),
/// one that cannot be opened, or any other failure gives an in-memory cache for the session.
/// The file is never deleted for those: unlinking a database another process has open is a
/// documented way to corrupt it.
class SQLiteSizeCache: SizeCacheStore {
    /// Schema 2 (Step-2 review round 2): `checked_at`.
    static let fileName = "FolderSizes-2.sqlite"

    let fileURL: URL?
    private var handle: OpaquePointer?
    private let sql: SQLiteConnection

    /// The cache in `directory`, or in memory when nil (or when the file cannot be used).
    static func open(in directory: URL?) -> SQLiteSizeCache {
        guard let directory else { return SQLiteSizeCache(handle: Self.memoryHandle(), fileURL: nil) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(fileName)
        switch attempt(url) {
        case .success(let handle):
            return SQLiteSizeCache(handle: handle, fileURL: url)
        case .failure(let error) where error.code == SQLITE_CORRUPT || error.code == SQLITE_NOTADB:
            Log.files.error("Size cache corrupt (\(error.code)): made again")
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path(percentEncoded: false) + suffix)
            }
            if case .success(let handle) = attempt(url) { return SQLiteSizeCache(handle: handle, fileURL: url) }
        case .failure(let error):
            Log.files.error("Size cache unavailable (\(error.code)): kept in memory for this session")
        }
        return SQLiteSizeCache(handle: Self.memoryHandle(), fileURL: nil)
    }

    init(handle: OpaquePointer?, fileURL: URL?) {
        self.handle = handle
        self.fileURL = fileURL
        sql = SQLiteConnection(borrowing: handle)
    }

    isolated deinit {
        sql.close()
        sqlite3_close_v2(handle)
    }

    /// Opens the file and checks it can be read, with a short busy timeout: a launch never
    /// waits long for another instance. The SQLite code of the failure otherwise.
    private static func attempt(_ url: URL) -> Result<OpaquePointer, CodeError> {
        var handle: OpaquePointer?
        var code = sqlite3_open_v2(
            url.path(percentEncoded: false), &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            return .failure(CodeError(code: code))
        }
        sqlite3_busy_timeout(handle, 200)
        code = sqlite3_exec(handle, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;" + schema, nil, nil, nil)
        if code == SQLITE_OK {
            // The first real read: a file that is not a database fails here at the latest.
            code = sqlite3_exec(handle, "SELECT count(*) FROM folder_sizes", nil, nil, nil)
        }
        guard code == SQLITE_OK else {
            sqlite3_close_v2(handle)
            return .failure(CodeError(code: code))
        }
        sqlite3_busy_timeout(handle, 2000)
        return .success(handle)
    }

    struct CodeError: Error { let code: Int32 }

    static func memoryHandle() -> OpaquePointer? {
        var handle: OpaquePointer?
        sqlite3_open_v2(":memory:", &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        sqlite3_exec(handle, schema, nil, nil, nil)
        return handle
    }

    private static let schema = """
        CREATE TABLE IF NOT EXISTS folder_sizes(
          volume TEXT NOT NULL, path TEXT NOT NULL, file_id INTEGER,
          logical INTEGER NOT NULL, files INTEGER NOT NULL, folders INTEGER NOT NULL, exclusions TEXT,
          event_id INTEGER NOT NULL, checked_id INTEGER NOT NULL, checked_at REAL NOT NULL,
          computed REAL NOT NULL, walk_ms INTEGER NOT NULL, last_used REAL NOT NULL,
          role INTEGER NOT NULL, dirty INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (volume, path)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS volumes(volume TEXT PRIMARY KEY, fsevents_uuid TEXT) WITHOUT ROWID;
        """

    // MARK: Queries

    private static let columns =
        "path, file_id, logical, files, folders, exclusions, event_id, checked_id, computed, walk_ms, last_used, role, dirty, "
        + "checked_at"

    func row(volume: String, path: String) -> CachedSize? {
        run(nil) {
            let statement = try sql.prepared("SELECT \(Self.columns) FROM folder_sizes WHERE volume = ? AND path = ?")
            sql.bind(statement, 1, volume)
            sql.bind(statement, 2, path)
            defer { sqlite3_reset(statement) }
            return try sql.stepRow(statement) ? decode(statement) : nil
        }
    }

    func composable(volume: String, under root: String) -> [String: Checkpoint] {
        run([:]) {
            let range = Self.subtree(of: root)
            let statement = try sql.prepared(
                "SELECT path, file_id, logical, files, folders, exclusions, checked_id, computed FROM folder_sizes "
                    + "WHERE volume = ? AND path >= ? AND path < ? AND path != ? AND dirty = 0")
            sql.bind(statement, 1, volume)
            sql.bind(statement, 2, range.lower)
            sql.bind(statement, 3, range.upper)
            sql.bind(statement, 4, root)
            defer { sqlite3_reset(statement) }
            var result: [String: Checkpoint] = [:]
            while try sql.stepRow(statement) {
                let size = FolderSize(
                    logical: sqlite3_column_int64(statement, 2), files: Int(sqlite3_column_int64(statement, 3)),
                    folders: Int(sqlite3_column_int64(statement, 4)),
                    exclusions: Self.exclusions(sql.optionalText(statement, 5)))
                result[sql.text(statement, 0)] = Checkpoint(
                    size: size, fileID: sql.optionalInode(statement, 1),
                    checkedThrough: UInt64(bitPattern: sqlite3_column_int64(statement, 6)),
                    computed: sqlite3_column_double(statement, 7))
            }
            return result
        }
    }

    /// An upsert, not `INSERT OR REPLACE`: a replaced row would lose what the new one does
    /// not carry. A checkpoint saved over a row that was shown (an ancestor's walk found it)
    /// brings new values, but the row keeps its role, the time its own walk took (quiet period,
    /// cold-walk throttle) and its last use, which only showing it or composing from it bumps
    /// (§4.5). Otherwise eviction would rank it as a checkpoint, and drop it with that ancestor.
    func save(volume: String, rows: [CachedSize]) {
        guard !rows.isEmpty else { return }
        transaction {
            let statement = try sql.prepared(
                "INSERT INTO folder_sizes(volume, \(Self.columns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) "
                    + "ON CONFLICT(volume, path) DO UPDATE SET file_id = excluded.file_id, "
                    + "logical = excluded.logical, files = excluded.files, folders = excluded.folders, "
                    + "exclusions = excluded.exclusions, event_id = excluded.event_id, "
                    + "checked_id = excluded.checked_id, checked_at = excluded.checked_at, "
                    + "computed = excluded.computed, dirty = excluded.dirty, "
                    + "walk_ms = CASE WHEN excluded.role > role THEN walk_ms ELSE excluded.walk_ms END, "
                    + "last_used = CASE WHEN excluded.role = 0 THEN excluded.last_used ELSE last_used END, "
                    + "role = min(role, excluded.role)")
            for row in rows {
                sql.bind(statement, 1, volume)
                sql.bind(statement, 2, row.path)
                sql.bind(statement, 3, row.fileID)
                sql.bind(statement, 4, row.size.logical)
                sql.bind(statement, 5, Int64(row.size.files))
                sql.bind(statement, 6, Int64(row.size.folders))
                sql.bind(statement, 7, Self.json(row.size.exclusions))
                sql.bind(statement, 8, row.eventID)
                sql.bind(statement, 9, row.checkedID)
                sql.bind(statement, 10, row.computed)
                sql.bind(statement, 11, Int64(row.walkMilliseconds))
                sql.bind(statement, 12, row.lastUsed)
                sql.bind(statement, 13, Int64(row.role.rawValue))
                sql.bind(statement, 14, Int64(row.dirty ? 1 : 0))
                sql.bind(statement, 15, row.checkedAt)
                try sql.stepDone(statement)
            }
        }
    }

    func delete(volume: String, paths: [String]) {
        guard !paths.isEmpty else { return }
        transaction {
            let statement = try sql.prepared("DELETE FROM folder_sizes WHERE volume = ? AND path = ?")
            for path in paths {
                sql.bind(statement, 1, volume)
                sql.bind(statement, 2, path)
                try sql.stepDone(statement)
            }
        }
    }

    func markDirty(volume: String, paths: [String]) {
        guard !paths.isEmpty else { return }
        transaction {
            let statement = try sql.prepared("UPDATE folder_sizes SET dirty = 1 WHERE volume = ? AND path = ?")
            for path in paths {
                sql.bind(statement, 1, volume)
                sql.bind(statement, 2, path)
                try sql.stepDone(statement)
            }
        }
    }

    func setChecked(volume: String, at root: String, through eventID: UInt64, watchedFrom: UInt64, time: Double) {
        run(()) {
            let range = Self.subtree(of: root)
            let statement = try sql.prepared(
                "UPDATE folder_sizes SET checked_id = max(checked_id, ?), checked_at = max(checked_at, ?) "
                    + "WHERE volume = ? AND (path = ? OR (path >= ? AND path < ?)) AND checked_id >= ?")
            sql.bind(statement, 1, eventID)
            sql.bind(statement, 2, time)
            sql.bind(statement, 3, volume)
            sql.bind(statement, 4, root)
            sql.bind(statement, 5, range.lower)
            sql.bind(statement, 6, range.upper)
            sql.bind(statement, 7, watchedFrom)
            try sql.stepDone(statement)
        }
    }

    func oldestChecked(volume: String, under root: String) -> UInt64? {
        run(nil) {
            let range = Self.subtree(of: root)
            let statement = try sql.prepared(
                "SELECT min(checked_id) FROM folder_sizes WHERE volume = ? AND (path = ? OR (path >= ? AND path < ?))")
            sql.bind(statement, 1, volume)
            sql.bind(statement, 2, root)
            sql.bind(statement, 3, range.lower)
            sql.bind(statement, 4, range.upper)
            defer { sqlite3_reset(statement) }
            guard try sql.stepRow(statement) else { return nil }
            return sql.optionalInode(statement, 0)
        }
    }

    func oldestCheckedAt(volume: String, under root: String) -> Double? {
        run(nil) {
            let range = Self.subtree(of: root)
            let statement = try sql.prepared(
                "SELECT min(checked_at) FROM folder_sizes WHERE volume = ? AND (path = ? OR (path >= ? AND path < ?))")
            sql.bind(statement, 1, volume)
            sql.bind(statement, 2, root)
            sql.bind(statement, 3, range.lower)
            sql.bind(statement, 4, range.upper)
            defer { sqlite3_reset(statement) }
            guard try sql.stepRow(statement), sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
            return sqlite3_column_double(statement, 0)
        }
    }

    func hasRows(volume: String, atOrUnder root: String) -> Bool {
        run(false) {
            // Two lookups on the primary key: the row itself, then the first row of its subtree.
            let range = Self.subtree(of: root)
            let exact = try sql.prepared("SELECT 1 FROM folder_sizes WHERE volume = ? AND path = ?")
            sql.bind(exact, 1, volume)
            sql.bind(exact, 2, root)
            defer { sqlite3_reset(exact) }
            if try sql.stepRow(exact) { return true }
            let below = try sql.prepared(
                "SELECT 1 FROM folder_sizes WHERE volume = ? AND path >= ? AND path < ? LIMIT 1")
            sql.bind(below, 1, volume)
            sql.bind(below, 2, range.lower)
            sql.bind(below, 3, range.upper)
            defer { sqlite3_reset(below) }
            return try sql.stepRow(below)
        }
    }

    func deleteSubtree(volume: String, root: String, includingRoot: Bool) {
        run(()) {
            let range = Self.subtree(of: root)
            let statement = try sql.prepared(
                "DELETE FROM folder_sizes WHERE volume = ? AND ((path >= ? AND path < ? AND path != ?) OR (? AND path = ?))")
            sql.bind(statement, 1, volume)
            sql.bind(statement, 2, range.lower)
            sql.bind(statement, 3, range.upper)
            sql.bind(statement, 4, root)
            sql.bind(statement, 5, Int64(includingRoot ? 1 : 0))
            sql.bind(statement, 6, root)
            try sql.stepDone(statement)
        }
    }

    func deleteSubtree(volume: String, root: String, before id: UInt64) -> [String] {
        var deleted: [String] = []
        transaction {
            let range = Self.subtree(of: root)
            let rows = "WHERE volume = ? AND (path = ? OR (path >= ? AND path < ?)) AND event_id < ? AND checked_id < ?"
            let select = try sql.prepared("SELECT path FROM folder_sizes " + rows)
            let delete = try sql.prepared("DELETE FROM folder_sizes " + rows)
            for statement in [select, delete] {
                sql.bind(statement, 1, volume)
                sql.bind(statement, 2, root)
                sql.bind(statement, 3, range.lower)
                sql.bind(statement, 4, range.upper)
                sql.bind(statement, 5, id)
                sql.bind(statement, 6, id)
            }
            defer { sqlite3_reset(select) }
            while try sql.stepRow(select) { deleted.append(sql.text(select, 0)) }
            try sql.stepDone(delete)
        }
        return deleted
    }

    func paths(volume: String) -> [String] {
        run([]) {
            let statement = try sql.prepared("SELECT path FROM folder_sizes WHERE volume = ?")
            sql.bind(statement, 1, volume)
            defer { sqlite3_reset(statement) }
            var paths: [String] = []
            while try sql.stepRow(statement) { paths.append(sql.text(statement, 0)) }
            return paths
        }
    }

    func skippedRoots(volume: String) -> [String: [String]] {
        run([:]) {
            // Most rows leave nothing out (NULL); an empty list is written as [] (sorted keys).
            let statement = try sql.prepared(
                "SELECT path, exclusions FROM folder_sizes WHERE volume = ? AND exclusions IS NOT NULL "
                    + "AND exclusions NOT LIKE '%\"skippedRoots\":[]%'")
            sql.bind(statement, 1, volume)
            defer { sqlite3_reset(statement) }
            var result: [String: [String]] = [:]
            while try sql.stepRow(statement) {
                let roots = Self.exclusions(sql.optionalText(statement, 1)).skippedRoots
                if !roots.isEmpty { result[sql.text(statement, 0)] = roots }
            }
            return result
        }
    }

    func volumeUUID(_ volume: String) -> String?? {
        run(nil) {
            let statement = try sql.prepared("SELECT fsevents_uuid FROM volumes WHERE volume = ?")
            sql.bind(statement, 1, volume)
            defer { sqlite3_reset(statement) }
            guard try sql.stepRow(statement) else { return String??.none }
            return .some(sql.optionalText(statement, 0))
        }
    }

    func setVolumeUUID(_ volume: String, _ uuid: String?) {
        run(()) {
            let statement = try sql.prepared("INSERT OR REPLACE INTO volumes(volume, fsevents_uuid) VALUES (?, ?)")
            sql.bind(statement, 1, volume)
            sql.bind(statement, 2, uuid)
            try sql.stepDone(statement)
        }
    }

    func dropVolume(_ volume: String) {
        run(()) {
            let statement = try sql.prepared("DELETE FROM folder_sizes WHERE volume = ?")
            sql.bind(statement, 1, volume)
            try sql.stepDone(statement)
        }
    }

    func bumpLastUsed(volume: String, paths: [String]) {
        guard !paths.isEmpty else { return }
        let now = Date().timeIntervalSinceReferenceDate
        transaction {
            let statement = try sql.prepared("UPDATE folder_sizes SET last_used = ? WHERE volume = ? AND path = ?")
            for path in paths {
                sql.bind(statement, 1, now)
                sql.bind(statement, 2, volume)
                sql.bind(statement, 3, path)
                try sql.stepDone(statement)
            }
        }
    }

    /// Checkpoints that serve no cached row first (oldest use first), then the oldest rows
    /// nobody observes, each with the checkpoints only it served. A checkpoint so lives as long
    /// as a cached row it serves, and evicting never turns the next recompute of a cached big
    /// tree into a cold walk.
    ///
    /// Linear in the rows (times the depth of their paths): each checkpoint counts the shown rows
    /// above it once, and each shown row knows the checkpoints below it, so deleting a row only
    /// counts its own checkpoints down. Looking through every checkpoint for each deleted row
    /// held the main thread for seconds once a cache passed its cap [review: 55,001 → 50,000
    /// rows took 1 to 13 s at -O].
    func evict(keepingAtMost limit: Int, keep: Set<String>) {
        var count = rowCount
        guard count > limit else { return }
        struct Meta {
            let volume: String
            let path: String
            let role: CachedSize.Role
            let lastUsed: Double
        }
        let rows: [Meta] = run([]) {
            let statement = try sql.prepared("SELECT volume, path, role, last_used FROM folder_sizes")
            defer { sqlite3_reset(statement) }
            var rows: [Meta] = []
            while try sql.stepRow(statement) {
                rows.append(
                    Meta(
                        volume: sql.text(statement, 0), path: sql.text(statement, 1),
                        role: CachedSize.Role(rawValue: Int(sqlite3_column_int64(statement, 2))) ?? .shown,
                        lastUsed: sqlite3_column_double(statement, 3)))
            }
            return rows
        }
        // The shown rows of each volume, by path.
        var shown: [String: [String: Int]] = [:]
        for (index, row) in rows.enumerated() where row.role == .shown { shown[row.volume, default: [:]][row.path] = index }
        let checkpoints = rows.indices.filter { rows[$0].role == .checkpoint }
        // For each checkpoint, how many cached shown rows lie above it; for each shown row, the
        // checkpoints below it.
        var servers: [Int: Int] = [:]
        var served: [Int: [Int]] = [:]
        for index in checkpoints {
            var above = 0
            if let volume = shown[rows[index].volume] {
                for ancestor in FolderPath.ancestors(of: rows[index].path) {
                    guard let server = volume[ancestor] else { continue }
                    above += 1
                    served[server, default: []].append(index)
                }
            }
            servers[index] = above
        }
        var deleted: [Int] = []
        var gone: Set<Int> = []
        // 1. Checkpoints no cached row needs.
        for index in checkpoints.filter({ servers[$0] == 0 }).sorted(by: { rows[$0].lastUsed < rows[$1].lastUsed }) {
            guard count > limit else { break }
            deleted.append(index)
            gone.insert(index)
            count -= 1
        }
        // 2. The oldest rows nobody observes, with the checkpoints left serving nothing.
        let candidates = rows.indices.filter { rows[$0].role == .shown && !keep.contains(rows[$0].path) }
        for server in candidates.sorted(by: { rows[$0].lastUsed < rows[$1].lastUsed }) {
            guard count > limit else { break }
            deleted.append(server)
            count -= 1
            for index in served[server] ?? [] {
                let left = (servers[index] ?? 1) - 1
                servers[index] = left
                if left == 0, gone.insert(index).inserted {
                    deleted.append(index)
                    count -= 1
                }
            }
        }
        transaction {
            let statement = try sql.prepared("DELETE FROM folder_sizes WHERE volume = ? AND path = ?")
            for index in deleted {
                sql.bind(statement, 1, rows[index].volume)
                sql.bind(statement, 2, rows[index].path)
                try sql.stepDone(statement)
            }
        }
    }

    var rowCount: Int {
        run(0) {
            let statement = try sql.prepared("SELECT count(*) FROM folder_sizes")
            defer { sqlite3_reset(statement) }
            return try sql.stepRow(statement) ? Int(sqlite3_column_int64(statement, 0)) : 0
        }
    }

    var dirtyCount: Int {
        run(0) {
            let statement = try sql.prepared("SELECT count(*) FROM folder_sizes WHERE dirty = 1")
            defer { sqlite3_reset(statement) }
            return try sql.stepRow(statement) ? Int(sqlite3_column_int64(statement, 0)) : 0
        }
    }

    // MARK: Helpers

    /// The strict subtree of `root` as a range of paths, the idiom of the settings store's
    /// `followMove`: "/a/" ≤ path < "/a0" ('0' follows '/'). Root-aware: under "/", every
    /// absolute path but "/" itself.
    static func subtree(of root: String) -> (lower: String, upper: String) {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return (prefix, String(prefix.dropLast()) + "0")
    }

    private func decode(_ statement: OpaquePointer) -> CachedSize {
        CachedSize(
            path: sql.text(statement, 0), fileID: sql.optionalInode(statement, 1),
            size: FolderSize(
                logical: sqlite3_column_int64(statement, 2), files: Int(sqlite3_column_int64(statement, 3)),
                folders: Int(sqlite3_column_int64(statement, 4)),
                exclusions: Self.exclusions(sql.optionalText(statement, 5))),
            eventID: UInt64(bitPattern: sqlite3_column_int64(statement, 6)),
            checkedID: UInt64(bitPattern: sqlite3_column_int64(statement, 7)),
            computed: sqlite3_column_double(statement, 8), checkedAt: sqlite3_column_double(statement, 13),
            walkMilliseconds: Int(sqlite3_column_int64(statement, 9)), lastUsed: sqlite3_column_double(statement, 10),
            role: CachedSize.Role(rawValue: Int(sqlite3_column_int64(statement, 11))) ?? .shown,
            dirty: sqlite3_column_int64(statement, 12) != 0)
    }

    private static func json(_ exclusions: Exclusions) -> String? {
        guard !exclusions.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(exclusions)).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func exclusions(_ json: String?) -> Exclusions {
        guard let json else { return Exclusions() }
        return (try? JSONDecoder().decode(Exclusions.self, from: Data(json.utf8))) ?? Exclusions()
    }

    /// The cache is a convenience: a failed statement is logged and the walk's result is
    /// simply not kept (it is computed again next time).
    private func run<T>(_ fallback: T, _ body: () throws -> T) -> T {
        do {
            return try body()
        } catch {
            Log.files.error("Size cache: \(error.localizedDescription, privacy: .public)")
            return fallback
        }
    }

    private func transaction(_ body: () throws -> Void) {
        run(()) { try sql.transaction(body) }
    }
}

/// The session's cache: rows that must not be written down (inside a protected place, on a
/// volume without FSEvents history or on a network), or need not be (cheap to compute).
final class MemorySizeCache: SQLiteSizeCache {
    init() {
        super.init(handle: SQLiteSizeCache.memoryHandle(), fileURL: nil)
    }
}
