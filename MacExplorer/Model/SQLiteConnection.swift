import Foundation
import SQLite3

/// One SQLite connection: a cache of prepared statements and the helpers every SQLite user of
/// the app shares (the settings store, the size cache, Apply to Subfolders and its undo).
///
/// The settings store's own connection belongs to the main actor. A large batch runs on a
/// connection of its own instead, so the main thread keeps reading (WAL readers see the state
/// before the batch until it commits) and never waits for the writer's lock. Used by one task
/// at a time, never shared between threads at once; hence `@unchecked Sendable`, only so a
/// batch connection can be handed to its task.
nonisolated final class SQLiteConnection: @unchecked Sendable {
    private(set) var handle: OpaquePointer?
    /// False for a connection borrowed from the store (the in-memory store has no file another
    /// connection could open): it is not closed here.
    private let ownsHandle: Bool
    private var statements: [String: OpaquePointer] = [:]

    /// Opens the database file at `path` (it must exist unless `create`), in WAL mode with a
    /// busy timeout. `readOnly`: a reader beside the store's own connection (the feed's plans,
    /// rule B18). In WAL mode it never waits for a writer, and it cannot write by mistake.
    init(path: String, create: Bool = false, readOnly: Bool = false, busyTimeoutMilliseconds: Int32 = 5000) throws {
        var handle: OpaquePointer?
        let mode = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0)
        let code = sqlite3_open_v2(path, &handle, mode, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot allocate"
            sqlite3_close(handle)
            throw FolderSettingsStoreError.sqlite(code: code, message: message)
        }
        self.handle = handle
        ownsHandle = true
        sqlite3_busy_timeout(handle, busyTimeoutMilliseconds)
        Self.addFunctions(handle)
        // The file is in WAL mode already: the store's connection set it.
        if readOnly { return }
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=NORMAL")
    }

    /// `mx_utc_offset()`: the Mac's UTC offset now, in seconds east of UTC
    /// (`FolderIdentity.utcOffsetNow`). A birth recorded is kept with it (`made_for_offset`), and
    /// a kept birth is compared with one read now through it (`FolderIdentity.birthAllowsSQL`).
    /// Not deterministic: it changes with the time zone.
    static func addFunctions(_ handle: OpaquePointer) {
        sqlite3_create_function_v2(
            handle, "mx_utc_offset", 0, SQLITE_UTF8, nil,
            { context, _, _ in sqlite3_result_int64(context, Int64(FolderIdentity.utcOffsetNow())) }, nil, nil, nil)
    }

    /// Uses an open connection without taking it over.
    init(borrowing handle: OpaquePointer?) {
        self.handle = handle
        ownsHandle = false
    }

    deinit {
        close()
    }

    func close() {
        for statement in statements.values { sqlite3_finalize(statement) }
        statements.removeAll()
        if ownsHandle { sqlite3_close_v2(handle) }
        handle = nil
    }

    // MARK: Statements

    /// A cached statement, reset and unbound.
    func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            return statement
        }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil)
        guard code == SQLITE_OK, let statement else { throw failure(code) }
        statements[sql] = statement
        return statement
    }

    /// Runs every statement of `sql` to completion.
    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw failure(code) }
    }

    /// Runs `body` in one `BEGIN IMMEDIATE` transaction and returns what it returns. Committed
    /// when it returns (a `return` from the closure commits too), rolled back when it throws or
    /// the commit fails; the error is thrown again.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func stepDone(_ statement: OpaquePointer) throws {
        let code = sqlite3_step(statement)
        sqlite3_reset(statement)
        guard code == SQLITE_DONE else { throw failure(code) }
    }

    /// Steps once: true for a row, false when done; an error throws.
    func stepRow(_ statement: OpaquePointer) throws -> Bool {
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let code: throw failure(code)
        }
    }

    var lastInsertedRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    /// Rows the last INSERT, UPDATE or DELETE changed.
    var changes: Int32 { sqlite3_changes(handle) }

    // MARK: Values

    func bind(_ statement: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, Self.transient)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    func bind(_ statement: OpaquePointer, _ index: Int32, _ value: UInt64?) {
        if let value {
            sqlite3_bind_int64(statement, index, Int64(bitPattern: value))
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Int64) {
        sqlite3_bind_int64(statement, index, value)
    }

    func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Double) {
        sqlite3_bind_double(statement, index, value)
    }

    func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Double?) {
        if let value {
            sqlite3_bind_double(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    func optionalText(_ statement: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : text(statement, column)
    }

    func optionalInode(_ statement: OpaquePointer, _ column: Int32) -> UInt64? {
        sqlite3_column_type(statement, column) == SQLITE_NULL
            ? nil : UInt64(bitPattern: sqlite3_column_int64(statement, column))
    }

    func failure(_ code: Int32) -> FolderSettingsStoreError {
        .sqlite(code: code, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "closed")
    }

    /// SQLITE_TRANSIENT: SQLite copies bound strings before the call returns.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
