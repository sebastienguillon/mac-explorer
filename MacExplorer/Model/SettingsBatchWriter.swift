import Foundation
import SQLite3

/// A snapshot of a `folder_views` row kept so an Apply to Subfolders batch can be undone cleanly.
nonisolated struct StoredRow: Sendable, Equatable {
    let volume: String
    let inode: UInt64?
    let path: String
    let settings: String
    let updated: Double
    let parent: UInt64?
    let name: String?
}

/// What one Apply to Subfolders batch wrote, sufficient to undo or reapply it.
nonisolated struct ApplyRecord: Sendable {
    nonisolated struct WrittenRow: Sendable, Equatable {
        let id: Int64
        let inode: UInt64?
        let path: String
        let old: String?
        let new: String
    }

    let folder: FolderIdentity
    let source: FolderViewOverrides
    let targets: [SubfolderTarget]
    var inserted: [WrittenRow] = []
    var replaced: [WrittenRow] = []
    var deleted: [StoredRow] = []

    var volume: String { folder.key.volume }
    var persistentIDs: Bool { folder.supportsPersistentIDs }
}

/// Applies or reverts a batch of subfolder view options in a single SQLite transaction.
nonisolated enum SettingsBatchWriter {
    nonisolated struct Hooks: Sendable {
        var connectionOpened: (@Sendable (SQLiteConnection) throws -> Void)?
        var beforeCommit: (@Sendable () -> Void)?

        init(
            connectionOpened: (@Sendable (SQLiteConnection) throws -> Void)? = nil,
            beforeCommit: (@Sendable () -> Void)? = nil
        ) {
            self.connectionOpened = connectionOpened
            self.beforeCommit = beforeCommit
        }
    }

    static func apply(
        _ source: FolderViewOverrides, to targets: [SubfolderTarget], on folder: FolderIdentity,
        connection: SQLiteConnection, hooks: Hooks?
    ) throws -> ApplyRecord {
        try hooks?.connectionOpened?(connection)
        var record = ApplyRecord(folder: folder, source: source.viewOptions, targets: targets)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        let volume = folder.key.volume
        let now = Date().timeIntervalSince1970

        try connection.transaction {
            for target in targets {
                let own = try ownRow(of: target, volume: volume, persistentIDs: record.persistentIDs, connection)
                let existing =
                    own.flatMap { try? decoder.decode(FolderViewOverrides.self, from: Data($0.settings.utf8)) }
                    ?? FolderViewOverrides()
                let merged = existing.takingViewOptions(of: source)
                if own != nil, merged == existing, !merged.isEmpty { continue }

                if merged.isEmpty {
                    guard let own else { continue }
                    let delete = try connection.prepared("DELETE FROM folder_views WHERE id = ?1")
                    connection.bind(delete, 1, own.id)
                    try connection.stepDone(delete)
                    record.deleted.append(own.row)
                    continue
                }

                let json = String(decoding: try encoder.encode(merged), as: UTF8.self)
                if let own {
                    let update: OpaquePointer
                    if record.persistentIDs {
                        update = try connection.prepared(
                            "UPDATE folder_views SET settings = ?2, updated = ?3, path = ?4, parent = ?5, name = ?6 WHERE id = ?1")
                        connection.bind(update, 4, target.path)
                        connection.bind(update, 5, target.parentInode)
                        connection.bind(update, 6, target.name)
                    } else {
                        update = try connection.prepared(
                            "UPDATE folder_views SET settings = ?2, updated = ?3 WHERE id = ?1")
                    }
                    connection.bind(update, 1, own.id)
                    connection.bind(update, 2, json)
                    connection.bind(update, 3, now)
                    try connection.stepDone(update)
                    record.replaced.append(
                        ApplyRecord.WrittenRow(
                            id: own.id, inode: own.row.inode, path: target.path, old: own.settings, new: json))
                } else {
                    let insert = try connection.prepared(
                        """
                        INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name)
                        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                        """)
                    connection.bind(insert, 1, volume)
                    connection.bind(insert, 2, record.persistentIDs ? target.inode : nil)
                    connection.bind(insert, 3, target.path)
                    connection.bind(insert, 4, json)
                    connection.bind(insert, 5, now)
                    connection.bind(insert, 6, record.persistentIDs ? target.parentInode : nil)
                    connection.bind(insert, 7, record.persistentIDs ? target.name : nil)
                    try connection.stepDone(insert)
                    record.inserted.append(
                        ApplyRecord.WrittenRow(
                            id: connection.lastInsertedRowID, inode: record.persistentIDs ? target.inode : nil,
                            path: target.path, old: nil, new: json))
                }
            }
            hooks?.beforeCommit?()
        }
        if record.inserted.count >= 1000 {
            try? connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        return record
    }

    static func undo(_ record: ApplyRecord, connection: SQLiteConnection, hooks: Hooks?) throws {
        try hooks?.connectionOpened?(connection)
        let volume = record.volume
        let now = Date().timeIntervalSince1970

        try connection.transaction {
            for row in record.inserted {
                guard let current = try currentRow(for: row, volume: volume, connection),
                    current.settings == row.new
                else { continue }
                let delete = try connection.prepared("DELETE FROM folder_views WHERE id = ?1")
                connection.bind(delete, 1, current.id)
                try connection.stepDone(delete)
            }

            for row in record.replaced {
                guard let old = row.old,
                    let current = try currentRow(for: row, volume: volume, connection),
                    current.settings == row.new
                else { continue }
                let update = try connection.prepared("UPDATE folder_views SET settings = ?2, updated = ?3 WHERE id = ?1")
                connection.bind(update, 1, current.id)
                connection.bind(update, 2, old)
                connection.bind(update, 3, now)
                try connection.stepDone(update)
            }

            for row in record.deleted {
                let insert = try connection.prepared(
                    """
                    INSERT OR IGNORE INTO folder_views(volume, inode, path, settings, updated, parent, name)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                    """)
                connection.bind(insert, 1, row.volume)
                connection.bind(insert, 2, row.inode)
                connection.bind(insert, 3, row.path)
                connection.bind(insert, 4, row.settings)
                connection.bind(insert, 5, row.updated)
                connection.bind(insert, 6, row.parent)
                connection.bind(insert, 7, row.name)
                try connection.stepDone(insert)
            }
            hooks?.beforeCommit?()
        }
        if record.inserted.count >= 1000 {
            // Reclaim space after undoing a large batch on the background batch connection.
            try? connection.execute("VACUUM")
            try? connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    private struct FoundRow {
        let id: Int64
        let row: StoredRow
        var settings: String { row.settings }
    }

    private static func ownRow(
        of target: SubfolderTarget, volume: String, persistentIDs: Bool, _ connection: SQLiteConnection
    ) throws -> FoundRow? {
        let statement: OpaquePointer
        if persistentIDs, let inode = target.inode {
            statement = try connection.prepared(
                "SELECT id, volume, inode, path, settings, updated, parent, name FROM folder_views WHERE volume = ?1 AND inode = ?2")
            connection.bind(statement, 2, inode)
        } else {
            statement = try connection.prepared(
                "SELECT id, volume, inode, path, settings, updated, parent, name FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL")
            connection.bind(statement, 2, target.path)
        }
        connection.bind(statement, 1, volume)
        guard try connection.stepRow(statement) else { return nil }
        let found = FoundRow(
            id: sqlite3_column_int64(statement, 0),
            row: StoredRow(
                volume: connection.text(statement, 1),
                inode: connection.optionalInode(statement, 2),
                path: connection.text(statement, 3),
                settings: connection.text(statement, 4),
                updated: sqlite3_column_double(statement, 5),
                parent: connection.optionalInode(statement, 6),
                name: connection.optionalText(statement, 7)))
        sqlite3_reset(statement)
        return found
    }

    private static func currentRow(
        for written: ApplyRecord.WrittenRow, volume: String, _ connection: SQLiteConnection
    ) throws -> (id: Int64, settings: String)? {
        let statement: OpaquePointer
        if let inode = written.inode {
            statement = try connection.prepared(
                "SELECT id, settings FROM folder_views WHERE volume = ?1 AND inode = ?2")
            connection.bind(statement, 2, inode)
        } else {
            statement = try connection.prepared(
                "SELECT id, settings FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL")
            connection.bind(statement, 2, written.path)
        }
        connection.bind(statement, 1, volume)
        guard try connection.stepRow(statement) else { return nil }
        let result = (sqlite3_column_int64(statement, 0), connection.text(statement, 1))
        sqlite3_reset(statement)
        return result
    }
}
