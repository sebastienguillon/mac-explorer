import Foundation
import os
import SQLite3

/// A `folder_views` row as it was, kept so an undo can put it back.
nonisolated struct StoredRow: Sendable, Equatable {
    let volume: String
    let inode: UInt64?
    let path: String
    let settings: String
    let updated: Double
    let parent: UInt64?
    let name: String?
    /// The row's mark (the column `made_for`): on a listed volume (FAT, exFAT), the inode of the
    /// folder a row keyed by path was made for. Nil for a row without one.
    var madeFor: UInt64? = nil
    /// The birth time of the folder `madeFor` names (the column `made_for_birth`), put back with
    /// the mark. Nil without a real mark.
    var madeForBirth: Double? = nil
    /// The UTC offset `madeForBirth` was read in (the column `made_for_offset`).
    var madeForOffset: Int? = nil
}

/// What one Apply to Subfolders wrote, enough to undo it (and to redo it: the source's record
/// and the targets found are kept).
nonisolated struct ApplyRecord: Sendable {
    /// A row Apply wrote. Undo finds it by the folder it belongs to (its inode, or its path on
    /// volumes keyed by path), never by its row id alone: SQLite gives the id of a removed
    /// highest row to the next new row, which may be any folder's.
    nonisolated struct WrittenRow: Sendable, Equatable {
        let id: Int64
        /// Nil for a row keyed by path.
        let inode: UInt64?
        let path: String
        /// What the row held before Apply: nil for a row Apply inserted.
        let old: String?
        let new: String
        /// On a listed volume, the mark the row had once Apply wrote it, and its birth: an undo
        /// changes the row at the path only while it is still that folder's (or has no mark).
        var mark: UInt64? = nil
        var birth: Double? = nil
    }

    /// The folder Apply ran from. On a volume keyed by path only its volume is used: it is not
    /// followed when renamed (see `following(_:)`).
    let folder: FolderIdentity
    let source: FolderViewOverrides
    private(set) var targets: [SubfolderTarget]
    /// The store's `pathKeyedMoveMark` when Apply wrote: the moves told from there on moved
    /// the rows Apply wrote on a volume keyed by path, and `following(_:)` finds them there.
    let moveMark: Int
    var inserted: [WrittenRow] = []
    var replaced: [WrittenRow] = []
    /// Targets' rows that became empty, and rows other folders left at the targets' places,
    /// settled: those of vanished folders and, on a listed volume, those marked for another
    /// folder than the target, and those without a mark at the path of a target listed alike
    /// (kept "owner unknown", rule B15j: an undo puts them back refused to every folder).
    var deleted: [StoredRow] = []
    /// How many of `deleted` were other folders' rows (settled).
    var settled = 0

    var volume: String { folder.key.volume }
    var persistentIDs: Bool { folder.supportsPersistentIDs }

    init(folder: FolderIdentity, source: FolderViewOverrides, targets: [SubfolderTarget], moveMark: Int) {
        self.folder = folder
        self.source = source
        self.targets = targets
        self.moveMark = moveMark
    }

    /// The record as it stands after the path-keyed moves told since Apply (`batches`, from
    /// `moveMark` on, as the store applied them to its rows): on a volume keyed by path a
    /// folder's row goes with the folder when a window sees it renamed or moved, so the rows
    /// Apply wrote, and the targets, are where those moves took them. A folder made since at a
    /// place one of them left is another folder, never taken for it. Each keeps its mark
    /// (`madeFor`): it is still the same folder's. Rows and targets known by inode do not move.
    func following(_ batches: [[(old: String, new: String)]]) -> ApplyRecord {
        guard !persistentIDs, !batches.isEmpty else { return self }
        func follow(_ path: String) -> String { FolderPath.following(path, through: batches) }
        var record = self
        record.targets = targets.map { target in
            guard target.inode == nil else { return target }
            let path = follow(target.path)
            return SubfolderTarget(
                path: path, inode: nil, parentInode: target.parentInode, name: FolderPath.lastComponent(of: path),
                madeFor: target.madeFor, listedAlike: target.listedAlike, birth: target.birth)
        }
        func followed(_ row: WrittenRow) -> WrittenRow {
            guard row.inode == nil else { return row }
            return WrittenRow(
                id: row.id, inode: nil, path: follow(row.path), old: row.old, new: row.new, mark: row.mark, birth: row.birth)
        }
        record.inserted = inserted.map(followed)
        record.replaced = replaced.map(followed)
        record.deleted = deleted.map { row in
            guard row.inode == nil else { return row }
            let path = follow(row.path)
            return StoredRow(
                volume: row.volume, inode: nil, path: path, settings: row.settings, updated: row.updated,
                parent: row.parent, name: row.name.map { _ in FolderPath.lastComponent(of: path) },
                madeFor: row.madeFor, madeForBirth: row.madeForBirth, madeForOffset: row.madeForOffset)
        }
        return record
    }
}

/// Writes Apply to Subfolders and its undo, each in one transaction, on the connection it is
/// given (its own connection to the settings file, off the main thread, when there is a file).
nonisolated enum SettingsBatchWriter {
    /// Test hooks (Debug builds): run on the batch connection once it is open, and just before
    /// the commit.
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

    /// Gives every target exactly the source's own view options (its window size and keys a
    /// newer version wrote stay), and settles the rows vanished folders left at the targets'
    /// places, so none can later replace what Apply gave (step 1 hands a deleted folder's row
    /// to a folder made again at its place). One transaction: all or nothing. `moveMark`: see
    /// `ApplyRecord.moveMark`.
    ///
    /// On a listed volume (FAT, exFAT: the targets carry `madeFor`) a row keyed by path is one
    /// folder's own, by its mark (`FolderSettingsStore.pathOnlyRow`), and so are Apply's rows:
    /// - a row Apply inserts is marked for the target, with the inode the scan read;
    /// - a row without a mark at a target's path is the target's by path, as before. A fresh
    ///   Apply (`fresh`), whose scan has just found the target there, makes it the target's own,
    ///   unless the row already holds exactly what Apply would write: such a row is not written
    ///   at all (as on every volume), so it stays without a mark until its folder reads it and
    ///   is given it (`FolderSettingsStore.pathOnlyRow`). A redo looks at no folder and leaves
    ///   it without a mark;
    /// - a row marked for another folder is not the target's: that folder was replaced by the
    ///   target while no window looked, or replaced the target since. A fresh Apply removes it
    ///   (kept for undo, counted as settled) and gives the target a row of its own, with nothing
    ///   of that folder's. A redo cannot tell which of the two stands there now: it leaves the
    ///   row and gives that target nothing;
    /// - a row without a mark at the path of a target listed alike (`SubfolderTarget.listedAlike`)
    ///   is handled the same way: another folder can have that path, and the row may be that
    ///   one's. Merged into, its window size and whatever else it holds would stay with the
    ///   target. It is kept for undo with the mark "owner unknown" (rule B15j).
    /// `fresh` is false for a redo, whose targets were found by an earlier scan.
    static func apply(
        _ source: FolderViewOverrides, to targets: [SubfolderTarget], on folder: FolderIdentity, moveMark: Int,
        connection: SQLiteConnection, hooks: Hooks?, fresh: Bool = true
    ) throws -> ApplyRecord {
        try hooks?.connectionOpened?(connection)
        var record = ApplyRecord(folder: folder, source: source.viewOptions, targets: targets, moveMark: moveMark)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder()
        let volume = folder.key.volume
        let now = Date().timeIntervalSince1970

        try connection.transaction {
            for target in targets {
                var own = try ownRow(of: target, volume: volume, persistentIDs: record.persistentIDs, connection)
                if record.persistentIDs, let inode = target.inode {
                    try settle(at: target, inode: inode, on: folder, connection: connection, record: &record)
                }
                // Another folder's row at the target's path: marked for another inode, or for
                // the target's with another birth (FAT and exFAT give a freed inode to the next
                // folder made), or marked at all when the target's inode identifies nothing. Or a
                // row that cannot be shown to be the target's: without a mark, where two folders
                // can have the path.
                if !record.persistentIDs, let other = own, let found = target.madeFor,
                    other.row.madeFor.map({
                        $0 != found
                            || !FolderIdentity.birthAllows(other.row.madeForBirth, keptAt: other.row.madeForOffset, target.birth)
                    })
                        ?? target.listedAlike
                {
                    guard fresh else { continue }
                    let delete = try connection.prepared("DELETE FROM folder_views WHERE id = ?1")
                    connection.bind(delete, 1, other.id)
                    try connection.stepDone(delete)
                    // Rule B15j: a row without a mark comes back from an undo "owner unknown",
                    // refused to every folder. It was no folder's to give while the two were
                    // listed alike; by the undo one of them may have left, and the row, put back
                    // without a mark, went to the other, or followed the one that moved to a
                    // place where it is listed alone [re-code F3]. The bits of 2^64 - 1 are -1.
                    var settled = other.row
                    if settled.madeFor == nil {
                        settled.madeFor = UInt64.max
                        settled.madeForBirth = nil
                        settled.madeForOffset = nil
                    }
                    record.deleted.append(settled)
                    record.settled += 1
                    own = nil
                }
                let recorded = mark(for: target, persistentIDs: record.persistentIDs)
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
                        // A mark the row has stays, with its birth. One it lacks is given by a
                        // fresh Apply only, with the birth the scan read (the right-hand sides
                        // read the row as it was).
                        update = try connection.prepared(
                            """
                            UPDATE folder_views SET settings = ?2, updated = ?3, made_for = COALESCE(made_for, ?4),
                                made_for_birth = CASE WHEN made_for IS NULL AND ?4 IS NOT NULL THEN ?5
                                    ELSE made_for_birth END,
                                made_for_offset = CASE WHEN made_for IS NULL AND ?4 IS NOT NULL
                                    THEN \(FolderIdentity.offsetNowSQL(for: "?5")) ELSE made_for_offset END,
                                made_for_gone = CASE WHEN made_for IS NULL AND ?4 IS NOT NULL THEN NULL
                                    ELSE made_for_gone END,
                                made_for_gone_inode = CASE WHEN made_for IS NULL AND ?4 IS NOT NULL THEN NULL
                                    ELSE made_for_gone_inode END
                            WHERE id = ?1
                            """)
                        connection.bind(update, 4, fresh ? recorded : nil)
                        connection.bind(update, 5, fresh && recorded != nil ? target.birth : nil)
                    }
                    connection.bind(update, 1, own.id)
                    connection.bind(update, 2, json)
                    connection.bind(update, 3, now)
                    try connection.stepDone(update)
                    // The mark and birth the row has now (a redo gives none it lacked).
                    let given = fresh ? recorded : nil
                    record.replaced.append(
                        ApplyRecord.WrittenRow(
                            id: own.id, inode: own.row.inode, path: target.path, old: own.settings, new: json,
                            mark: own.row.madeFor ?? given,
                            birth: own.row.madeFor != nil ? own.row.madeForBirth : (given != nil ? target.birth : nil)))
                } else {
                    let insert = try connection.prepared(
                        """
                        INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name, made_for,
                            made_for_birth, made_for_offset)
                        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, \(FolderIdentity.offsetNowSQL(for: "?9")))
                        """)
                    connection.bind(insert, 1, volume)
                    connection.bind(insert, 2, record.persistentIDs ? target.inode : nil)
                    connection.bind(insert, 3, target.path)
                    connection.bind(insert, 4, json)
                    connection.bind(insert, 5, now)
                    connection.bind(insert, 6, record.persistentIDs ? target.parentInode : nil)
                    connection.bind(insert, 7, record.persistentIDs ? target.name : nil)
                    connection.bind(insert, 8, recorded)
                    connection.bind(insert, 9, recorded != nil ? target.birth : nil)
                    try connection.stepDone(insert)
                    record.inserted.append(
                        ApplyRecord.WrittenRow(
                            id: connection.lastInsertedRowID, inode: record.persistentIDs ? target.inode : nil,
                            path: target.path, old: nil, new: json, mark: recorded,
                            birth: recorded != nil ? target.birth : nil))
                }
            }
            hooks?.beforeCommit?()
        }
        return record
    }

    /// Undoes `record`: only the subfolders' rows that still hold exactly what Apply wrote go
    /// back, so a subfolder changed since keeps its later choice. Each is found by its folder,
    /// so another folder's row is never touched (on a volume keyed by path, `record` must be
    /// followed to where its folders are now: `ApplyRecord.following(_:)`). Rows Apply removed
    /// come back unless the folder has a row again, each with the mark it was kept with: the
    /// one it had, or "owner unknown" for a row without a mark settled (B15j). A settled row
    /// coming back means a folder made again at its place adopts it again, as it would have
    /// before Apply (on a listed volume: the folder it was made for finds it again, and no
    /// other). One transaction.
    static func revert(_ record: ApplyRecord, connection: SQLiteConnection, hooks: Hooks?) throws {
        try hooks?.connectionOpened?(connection)
        try connection.transaction {
            for row in record.inserted + record.replaced { try revert(row, of: record, connection) }
            for row in record.deleted.map({ located($0, on: record.folder) }) {
                if try rowExists(for: row, connection) { continue }
                let insert = try connection.prepared(
                    """
                    INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name, made_for,
                        made_for_birth, made_for_offset)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, CASE WHEN ?9 IS NOT NULL THEN ?10 END)
                    """)
                connection.bind(insert, 1, row.volume)
                connection.bind(insert, 2, row.inode)
                connection.bind(insert, 3, row.path)
                connection.bind(insert, 4, row.settings)
                connection.bind(insert, 5, row.updated)
                connection.bind(insert, 6, row.parent)
                connection.bind(insert, 7, row.name)
                connection.bind(insert, 8, row.madeFor)
                // A birth only with a real mark: "owner unknown" (-1) has none.
                connection.bind(insert, 9, row.madeFor.map(FolderIdentity.isRealInode) == true ? row.madeForBirth : nil)
                if let offset = row.madeForOffset {
                    sqlite3_bind_int64(insert, 10, Int64(offset))
                } else {
                    sqlite3_bind_null(insert, 10)
                }
                try connection.stepDone(insert)
            }
            hooks?.beforeCommit?()
        }
    }

    /// After a batch on a file: an undo gives its space back, and the WAL file goes back to
    /// empty. In that order: in WAL mode the vacuum only records the shorter file in the WAL,
    /// and the file itself is cut when that is checkpointed. Checkpointing first left a reverted
    /// 55,000-row Apply's 26 MB in the file until a later checkpoint [measured: `wp3-scripts`].
    static func compact(_ connection: SQLiteConnection, vacuum: Bool) {
        do {
            if vacuum { try connection.execute("PRAGMA incremental_vacuum") }
            try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        } catch {
            Log.settings.error("Compacting the settings file failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Undo, row by row

    /// Puts back one row Apply wrote, if its folder's row still holds what Apply wrote: removed
    /// if Apply inserted it, else given its earlier options back.
    private static func revert(_ row: ApplyRecord.WrittenRow, of record: ApplyRecord, _ connection: SQLiteConnection)
        throws
    {
        let byFolder: OpaquePointer
        if let inode = row.inode {
            byFolder = try connection.prepared(row.old == nil ? deleteByInode : restoreByInode)
            connection.bind(byFolder, 2, inode)
        } else {
            byFolder = try connection.prepared(row.old == nil ? deleteByPath : restoreByPath)
            connection.bind(byFolder, 2, row.path)
            // Still the folder's row: the mark Apply left (and its birth), or no mark then.
            connection.bind(byFolder, 5, row.mark)
            if let birth = row.birth { sqlite3_bind_double(byFolder, 6, birth) } else { sqlite3_bind_null(byFolder, 6) }
        }
        connection.bind(byFolder, 1, record.volume)
        connection.bind(byFolder, 3, row.new)
        if let old = row.old { connection.bind(byFolder, 4, old) }
        try connection.stepDone(byFolder)
        guard connection.changes == 0, let inode = row.inode, try isTakenOver(row, inode: inode, record, connection)
        else { return }
        let byID = try connection.prepared(row.old == nil ? deleteByID : restoreByID)
        connection.bind(byID, 1, row.id)
        connection.bind(byID, 3, row.new)
        if let old = row.old { connection.bind(byID, 4, old) }
        try connection.stepDone(byID)
    }

    /// Whether a folder made again at the target's place since Apply took the target's row over
    /// when it was shown: step 1 keeps the row and its id, and gives it the new folder's inode.
    /// The row with that id is still Apply's only while it stands at the target's place and the
    /// target is gone; anywhere else, or while the target lives on, it is another folder's.
    private static func isTakenOver(
        _ row: ApplyRecord.WrittenRow, inode: UInt64, _ record: ApplyRecord, _ connection: SQLiteConnection
    ) throws -> Bool {
        let select = try connection.prepared(takenOverQuery)
        connection.bind(select, 1, row.id)
        connection.bind(select, 2, record.volume)
        connection.bind(select, 3, row.path)
        connection.bind(select, 4, row.new)
        defer { sqlite3_reset(select) }
        guard try connection.stepRow(select), connection.optionalInode(select, 0) != inode else { return false }
        return record.folder.locationOfFolder(withInode: inode).isGone
    }

    /// ?1 the volume, ?2 the folder's inode or path, ?3 what Apply wrote, ?4 what the row held
    /// before. Each finds the row on an index (the tests check the plans). By path, ?5 and ?6:
    /// the mark and birth Apply left on the row; a row marked since for another folder (another
    /// inode, or the same inode with another birth) is that folder's, and is left.
    private static let deleteByInode = "DELETE FROM folder_views WHERE volume = ?1 AND inode = ?2 AND settings = ?3"
    private static let restoreByInode =
        "UPDATE folder_views SET settings = ?4 WHERE volume = ?1 AND inode = ?2 AND settings = ?3"
    private static let samePathKeyedFolder =
        "(?5 IS NULL OR (made_for = ?5 AND \(FolderIdentity.birthAllowsSQL("made_for_birth", "made_for_offset", "?6", readAt: "NULL"))))"
    private static let deleteByPath =
        "DELETE FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL AND settings = ?3 AND \(samePathKeyedFolder)"
    private static let restoreByPath =
        "UPDATE folder_views SET settings = ?4 WHERE volume = ?1 AND path = ?2 AND inode IS NULL AND settings = ?3 AND \(samePathKeyedFolder)"
    /// ?1 the row's id, ?2 the volume, ?3 the target's path, ?4 what Apply wrote.
    private static let takenOverQuery = """
        SELECT inode FROM folder_views WHERE id = ?1 AND volume = ?2 AND path = ?3 AND settings = ?4
        AND inode IS NOT NULL
        """
    /// ?1 the row's id, ?3 what Apply wrote, ?4 what the row held before.
    private static let deleteByID = "DELETE FROM folder_views WHERE id = ?1 AND settings = ?3"
    private static let restoreByID = "UPDATE folder_views SET settings = ?4 WHERE id = ?1 AND settings = ?3"

    static let revertQueries = [
        deleteByInode, restoreByInode, deleteByPath, restoreByPath, takenOverQuery, deleteByID, restoreByID,
    ]

    // MARK: Rows

    private struct OwnRow {
        let id: Int64
        let settings: String
        let row: StoredRow
    }

    /// The target's own row: by inode where inodes last, else the path-only row at its path.
    private static func ownRow(
        of target: SubfolderTarget, volume: String, persistentIDs: Bool, _ connection: SQLiteConnection
    ) throws -> OwnRow? {
        let statement: OpaquePointer
        if persistentIDs, let inode = target.inode {
            statement = try connection.prepared(
                """
                SELECT id, inode, path, settings, updated, parent, name, made_for, made_for_birth, made_for_offset FROM folder_views
                WHERE volume = ?1 AND inode = ?2
                """)
            connection.bind(statement, 2, inode)
        } else {
            statement = try connection.prepared(
                """
                SELECT id, inode, path, settings, updated, parent, name, made_for, made_for_birth, made_for_offset FROM folder_views
                WHERE volume = ?1 AND path = ?2 AND inode IS NULL
                """)
            connection.bind(statement, 2, target.path)
        }
        connection.bind(statement, 1, volume)
        defer { sqlite3_reset(statement) }
        guard try connection.stepRow(statement) else { return nil }
        let row = storedRow(statement, volume: volume, connection)
        return OwnRow(id: sqlite3_column_int64(statement, 0), settings: row.settings, row: row)
    }

    /// The rows left at `target`'s place by other folders (the query `adoptRowLeftAtPath` uses).
    /// A row of a folder that is gone, or a path-only row (on a volume where rows go by inode),
    /// is removed: the folder there now is not the one it was made for, and Apply gave it its
    /// own choices. A row whose folder lives elsewhere now gets its path corrected, as step 1
    /// does (bookkeeping, not undone). One that cannot be told is left alone, as step 1 does.
    private static func settle(
        at target: SubfolderTarget, inode: UInt64, on folder: FolderIdentity, connection: SQLiteConnection,
        record: inout ApplyRecord
    ) throws {
        let select = try connection.prepared(placeCandidatesQuery)
        connection.bind(select, 1, record.volume)
        connection.bind(select, 2, inode)
        connection.bind(select, 3, target.path)
        connection.bind(select, 4, target.parentInode)
        connection.bind(select, 5, target.name)
        var candidates: [(id: Int64, row: StoredRow)] = []
        while try connection.stepRow(select) {
            candidates.append((sqlite3_column_int64(select, 0), storedRow(select, volume: record.volume, connection)))
        }
        sqlite3_reset(select)

        for candidate in candidates {
            var location = FolderLocation.gone
            if let candidateInode = candidate.row.inode { location = folder.locationOfFolder(withInode: candidateInode) }
            switch location {
            case .gone, .inTrash:
                let delete = try connection.prepared("DELETE FROM folder_views WHERE id = ?1")
                connection.bind(delete, 1, candidate.id)
                try connection.stepDone(delete)
                record.deleted.append(candidate.row)
                record.settled += 1
            case .at(let absolutePath):
                guard let path = folder.relativePath(ofAbsolute: absolutePath) else { continue }
                let rehome = try connection.prepared(
                    "UPDATE folder_views SET path = ?2, parent = NULL, name = ?3 WHERE id = ?1")
                connection.bind(rehome, 1, candidate.id)
                connection.bind(rehome, 2, path)
                connection.bind(rehome, 3, FolderPath.lastComponent(of: path))
                try connection.stepDone(rehome)
            case .unknown:
                continue
            }
        }
    }

    /// Rows at a place (?3 the path, or ?4 the parent's inode and ?5 the name) that belong to
    /// another folder than ?2. Two lookups joined, each on its own index: written as one `OR`
    /// across the two indexes' columns, SQLite uses only the `volume` prefix of one index and
    /// reads every row of the volume, including those this Apply has just inserted, so the
    /// batch grew with the square of its size (20,000 subfolders in 53 s, 55,000 not done in
    /// 120 s) [measured: `verify-wp3`, `wp3-fix-spike`]. The tests check the plan.
    static let placeCandidatesQuery = """
        SELECT id, inode, path, settings, updated, parent, name, made_for, made_for_birth, made_for_offset FROM folder_views
        WHERE volume = ?1 AND (inode IS NULL OR inode != ?2) AND path = ?3
        UNION
        SELECT id, inode, path, settings, updated, parent, name, made_for, made_for_birth, made_for_offset FROM folder_views
        WHERE volume = ?1 AND (inode IS NULL OR inode != ?2) AND parent = ?4 AND name = ?5
        """

    /// A row Apply removed, put back where its folder is now (found by its inode, as `rehome`
    /// does), never at a place it left since, where a folder made later would take it. The row
    /// of a folder deleted, or in a Trash, goes back where it was: for a folder made again there
    /// to take, as before, or for Put Back to find.
    static func located(_ row: StoredRow, on folder: FolderIdentity) -> StoredRow {
        guard let inode = row.inode, let path = newPath(folder.locationOfFolder(withInode: inode), leaving: row.path, on: folder)
        else { return row }
        return StoredRow(
            volume: row.volume, inode: inode, path: path, settings: row.settings, updated: row.updated, parent: nil,
            name: FolderPath.lastComponent(of: path), madeFor: row.madeFor, madeForBirth: row.madeForBirth,
            madeForOffset: row.madeForOffset)
    }

    /// The targets of a redone Apply where their folders are now (found by their inodes). One
    /// deleted since is left out: a folder made at its place is another folder. One in a Trash
    /// is kept where it was, for Put Back to find [fatfix round 3 check, `trashundo.sh apfs redo`].
    static func located(_ targets: [SubfolderTarget], on folder: FolderIdentity) -> [SubfolderTarget] {
        targets.compactMap { target in
            guard let inode = target.inode else { return target }
            let location = folder.locationOfFolder(withInode: inode)
            if location == .gone { return nil }
            guard let path = newPath(location, leaving: target.path, on: folder) else { return target }
            return SubfolderTarget(
                path: path, inode: inode, parentInode: nil, name: FolderPath.lastComponent(of: path),
                madeFor: target.madeFor, listedAlike: target.listedAlike, birth: target.birth)
        }
    }

    /// A folder's place now (`locationOfFolder`) as a stored path, when it is not `path`.
    private static func newPath(_ location: FolderLocation, leaving path: String, on folder: FolderIdentity) -> String? {
        guard case .at(let absolute) = location,
            let now = folder.relativePath(ofAbsolute: FolderPath.normalised(absolute)), !now.utf8.elementsEqual(path.utf8)
        else { return nil }
        return now
    }

    /// Whether the folder `row` belonged to has a row again (the same inode, or the same path
    /// for a path-only row).
    private static func rowExists(for row: StoredRow, _ connection: SQLiteConnection) throws -> Bool {
        let statement: OpaquePointer
        if let inode = row.inode {
            statement = try connection.prepared("SELECT 1 FROM folder_views WHERE volume = ?1 AND inode = ?2")
            connection.bind(statement, 2, inode)
        } else {
            statement = try connection.prepared(
                "SELECT 1 FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL")
            connection.bind(statement, 2, row.path)
        }
        connection.bind(statement, 1, row.volume)
        defer { sqlite3_reset(statement) }
        return try connection.stepRow(statement)
    }

    /// Columns id, inode, path, settings, updated, parent, name, made_for, made_for_birth,
    /// made_for_offset.
    private static func storedRow(_ statement: OpaquePointer, volume: String, _ connection: SQLiteConnection)
        -> StoredRow
    {
        StoredRow(
            volume: volume, inode: connection.optionalInode(statement, 1), path: connection.text(statement, 2),
            settings: connection.text(statement, 3), updated: sqlite3_column_double(statement, 4),
            parent: connection.optionalInode(statement, 5), name: connection.optionalText(statement, 6),
            madeFor: connection.optionalInode(statement, 7),
            madeForBirth: sqlite3_column_type(statement, 8) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 8),
            madeForOffset: sqlite3_column_type(statement, 9) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 9)))
    }

    /// The mark of a row written for `target` (`made_for`): the inode the scan read, where it
    /// tells one folder from another. None for an inode that identifies nothing, for a target
    /// found off listed volumes, and on every row keyed by inode.
    private static func mark(for target: SubfolderTarget, persistentIDs: Bool) -> UInt64? {
        guard !persistentIDs, let madeFor = target.madeFor, FolderIdentity.isRealInode(madeFor) else { return nil }
        return madeFor
    }
}
