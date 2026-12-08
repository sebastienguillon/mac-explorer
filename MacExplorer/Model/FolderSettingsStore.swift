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
/// (FAT, exFAT, most network shares) key rows by path. On FAT and exFAT such a row also
/// remembers the folder it was made for (its inode, in `made_for`), and is given to no other
/// folder at that path: that one shows the defaults, and a choice made in it replaces the row
/// (see `pathOnlyRow` and `set`). Its path is spelled as the folders' listings spell it
/// (`FolderIdentity.resolve`); a row an earlier build left under another spelling is moved there
/// when its folder is first read (`legacyRow`). A row that remembers no folder is given by path,
/// except to a folder listed alike (`FolderIdentity.isListedAlike`): two such folders can have
/// one path. Elsewhere a row keyed by path is given by path alone.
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
    /// the stored path. It also remembers the folder it was read or written for
    /// (`FolderIdentity.madeFor`): what one folder was given, or refused, is never served to
    /// another folder at the same path.
    private var cache: [CacheKey: (path: String, overrides: FolderViewOverrides, madeFor: Int64?)] = [:]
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
        /// Folders seen moved (`foldersMoved`), with the keys of the pairs listed alike they
        /// broke, found when they were told.
        case moves([(old: FolderIdentity, new: FolderIdentity)], broken: [Departure])
        /// Folders seen gone on a volume (`foldersGone`): those whose marks are cleared (B9), and
        /// the pairs listed alike they broke (B15).
        case gone(String, cleared: [(path: String, inode: UInt64)], broken: [Departure])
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
        // Cached for another folder that stood at this path: read again, for this one.
        if let cached = cache[cacheKey], cached.madeFor != folder.madeFor { cache[cacheKey] = nil }
        if let cached = cache[cacheKey] {
            if sameBytes(cached.path, folder.key.path) { return cached.overrides }
            // The stored path is brought up to date after the batch, on a later read.
            if isWritingBatch, !cached.overrides.isEmpty { return cached.overrides }
            if !cached.overrides.isEmpty {
                // Renamed or moved since it was read: keep the stored path current.
                followMoveIfPossible(of: folder, from: cached.path)
                cache[cacheKey] = (folder.key.path, cached.overrides, folder.madeFor)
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
                switch try pathOnlyRow(folder) {
                case .given(let overrides): result = overrides
                // Another folder's row: this folder shows the defaults.
                case .refused: result = FolderViewOverrides()
                case .none: result = try legacyRow(for: folder) ?? FolderViewOverrides()
                }
            }
            // During a batch the bookkeeping that goes with a read (a moved folder's path, an
            // adoption, a row's mark, a row's move to its folder's key) is not written, so the
            // read is not cached as done: the next read after the batch does it.
            if !isWritingBatch { cache[cacheKey] = (folder.key.path, result, folder.madeFor) }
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

    /// What `pathOnlyRow` found at a folder's path.
    private enum PathRow {
        /// No row there.
        case none
        /// A row made for another folder, or one that cannot be shown to be this folder's: not
        /// this folder's to show.
        case refused
        case given(FolderViewOverrides)
    }

    /// Path-only rows, for volumes without persistent inodes. A row written with an inode
    /// for such a volume (by version 1) is turned into a path-only row when first read.
    ///
    /// On a volume whose folders are found by their parents' listings (`folder.madeFor` is not
    /// nil: FAT, exFAT) a row carries a mark, the inode of the folder it was made for:
    /// - no mark (a row from before schema 5, one whose folder was seen deleted or moved to a
    ///   Trash, one written while its folder was away): given by path, as before. It becomes
    ///   this folder's then, if this folder has a real inode and stands at its path now (one
    ///   `lstat`): a window still showing a folder that is gone can never mark a row.
    ///   Not for a folder listed alike (`FolderIdentity.isListedAlike`): another folder can have
    ///   this very path in another mount session, and the row may be that one's. Refused, and
    ///   nothing is written: no mark, and a version-1 row stays as it is. The listings are read
    ///   for this only here, when such a row is about to be given: a read that finds no row, or
    ///   a row with a mark, costs no listing pass.
    /// - this folder's mark: given.
    /// - another mark: refused. Another folder was made at this path, or renamed onto it,
    ///   while nobody looked. Showing it that row would be showing a folder settings chosen for
    ///   another one. The row is left as it is: its folder may come back.
    /// A version-1 row follows the mark too: B15f gives it "owner unknown" when the pair at its
    /// key is broken (B15l), and it is then refused and left as it is.
    /// A folder whose inode identifies nothing (`madeFor` 0) is given only a row without a mark
    /// and never marks one. An identity built without looking (`madeFor` nil) is given the row
    /// whatever its mark, listed alike or not, as in schema 4.
    private func pathOnlyRow(_ folder: FolderIdentity) throws -> PathRow {
        let statement = try sql.prepared(
            """
            SELECT id, settings, inode IS NULL, made_for FROM folder_views WHERE volume = ?1 AND path = ?2
            ORDER BY inode IS NULL DESC, updated DESC LIMIT 1
            """)
        sql.bind(statement, 1, folder.key.volume)
        sql.bind(statement, 2, folder.key.path)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            let id = sqlite3_column_int64(statement, 0)
            let settings = sql.text(statement, 1)
            let isPathOnly = sqlite3_column_int(statement, 2) != 0
            let mark = sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 3)
            sqlite3_reset(statement)
            let madeFor = folder.madeFor
            if let mark {
                guard madeFor == nil || madeFor == mark else { return .refused }
                return .given(decodeOverrides(settings))
            }
            // No mark tells whose row this is. During a batch too: this is no bookkeeping.
            if madeFor != nil, folder.isListedAlike { return .refused }
            // Bookkeeping, not written during a batch: the next read after it does it.
            if !isWritingBatch {
                var recorded: Int64?
                if let madeFor, madeFor > 0, folder.standing == .itself { recorded = madeFor }
                if !isPathOnly {
                    // A version-1 row: found whatever its inode, which means nothing here.
                    let normalise = try sql.prepared(
                        "UPDATE folder_views SET inode = NULL, parent = NULL, made_for = ?2 WHERE id = ?1")
                    sqlite3_bind_int64(normalise, 1, id)
                    bind(normalise, 2, mark: recorded)
                    try? sql.stepDone(normalise)
                } else if let recorded {
                    let record = try sql.prepared(
                        "UPDATE folder_views SET made_for = ?2 WHERE id = ?1 AND made_for IS NULL")
                    sqlite3_bind_int64(record, 1, id)
                    sqlite3_bind_int64(record, 2, recorded)
                    try? sql.stepDone(record)
                }
            }
            return .given(decodeOverrides(settings))
        case SQLITE_DONE:
            sqlite3_reset(statement)
            return .none
        case let code:
            sqlite3_reset(statement)
            throw sql.failure(code)
        }
    }

    /// The row a build from before the listed spelling left for `folder` under another
    /// spelling of its path, moved to the folder's key; nil when there is none to give it.
    ///
    /// That build keyed a folder of a FAT or exFAT volume by the path `realpath` gave: the
    /// spelling of the mount session's first lookup, in any case, and composed where the
    /// listing is decomposed. So, for a folder found by the listings (`keyedByListing`) with no
    /// row at its key, two other spellings are looked up, in this order: the path `realpath`
    /// gives now (`foundPath`), and the composed form of the key (a name made on this Mac was
    /// stored composed). Not when a row at the key was refused: that is a row, not a lack of one.
    ///
    /// A row found there is this folder's only if its path leads to this very folder now:
    /// `lstat` of it gives the device and inode `lstat` of the folder's own path gives, and that
    /// inode is the identity's. Where two entries stand for one name the other spelling can be
    /// another folder's, and a window still showing a folder that is gone proves nothing. The
    /// row's mark must allow it too, as in `pathOnlyRow`. A path that leads to no folder proves
    /// nothing either: the row is left where it is, and none is ever removed here. For a folder
    /// listed alike the `lstat` proves nothing for a row without a mark: in this mount session
    /// the other folder's path leads here as well. Such a row is left where it is too (asked
    /// once, and only when one is about to be given).
    ///
    /// The one row accepted is moved to the key and becomes this folder's (the mark is kept, or
    /// set as in `pathOnlyRow`: the folder was just seen at its path). If the move cannot be
    /// written the row is not given: shown from another path than the key, it would not be the
    /// row a later choice replaces. During a batch it is given and left where it is; the next
    /// read after the batch moves it.
    private func legacyRow(for folder: FolderIdentity) throws -> FolderViewOverrides? {
        let key = folder.key.path
        // The volume's root has the empty key and no other spelling.
        guard folder.keyedByListing, !key.isEmpty else { return nil }
        var candidates: [String] = []
        for candidate in [folder.foundPath, key.precomposedStringWithCanonicalMapping] {
            guard let candidate, !sameBytes(candidate, key), !candidates.contains(where: { sameBytes($0, candidate) })
            else { continue }
            candidates.append(candidate)
        }
        let madeFor = folder.madeFor
        var listedAlike: Bool?
        for candidate in candidates {
            let statement = try sql.prepared(Self.legacyRowQuery)
            sql.bind(statement, 1, folder.key.volume)
            sql.bind(statement, 2, candidate)
            let code = sqlite3_step(statement)
            guard code == SQLITE_ROW else {
                sqlite3_reset(statement)
                if code == SQLITE_DONE { continue }
                throw sql.failure(code)
            }
            let id = sqlite3_column_int64(statement, 0)
            let settings = sql.text(statement, 1)
            let mark = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2)
            sqlite3_reset(statement)
            guard mark == nil || madeFor == nil || madeFor == mark else { continue }
            guard let there = FolderAncestry.stamp(at: folder.absolutePath(forRelative: candidate)),
                let here = FolderAncestry.stamp(at: folder.path),
                there.device == here.device, there.inode == here.inode, here.inode == folder.inode
            else { continue }
            if mark == nil, madeFor != nil {
                let alike = listedAlike ?? folder.isListedAlike
                listedAlike = alike
                if alike { continue }
            }
            // Bookkeeping, not written during a batch: the next read after it does it.
            guard !isWritingBatch else { return decodeOverrides(settings) }
            let move = try sql.prepared(
                "UPDATE folder_views SET path = ?2, made_for = COALESCE(made_for, NULLIF(?3, 0)) WHERE id = ?1")
            sqlite3_bind_int64(move, 1, id)
            sql.bind(move, 2, key)
            bind(move, 3, mark: madeFor)
            do {
                try sql.stepDone(move)
            } catch {
                Log.settings.error(
                    "Moving settings to their folder's key failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
            return decodeOverrides(settings)
        }
        return nil
    }

    /// The row keyed by path at another spelling (?2) of a folder's path, for `legacyRow`: one
    /// lookup on the index of the rows keyed by path, at most twice for a folder without a row
    /// (the tests check the plan). A row version 1 wrote with an inode is not looked for there.
    static let legacyRowQuery = """
        SELECT id, settings, made_for FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL
        """

    /// Binds a mark (`FolderIdentity.madeFor`, or a row's `made_for`): NULL for nil.
    private func bind(_ statement: OpaquePointer, _ index: Int32, mark: Int64?) {
        if let mark {
            sqlite3_bind_int64(statement, index, mark)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    /// Whether the row keyed by path at `folder`'s key has no mark: one lookup on the index of
    /// the rows keyed by path. Asked before the listings are read, so that Restore to Defaults
    /// reads them only when there is such a row.
    private func hasRowWithoutMark(at folder: FolderIdentity) throws -> Bool {
        let statement = try sql.prepared(
            "SELECT 1 FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL AND made_for IS NULL")
        sql.bind(statement, 1, folder.key.volume)
        sql.bind(statement, 2, folder.key.path)
        let code = sqlite3_step(statement)
        sqlite3_reset(statement)
        guard code == SQLITE_ROW || code == SQLITE_DONE else { throw sql.failure(code) }
        return code == SQLITE_ROW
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
    ///
    /// Through a folder found on a listed volume (`keyedByListing`), the write depends on what
    /// stands at the folder's path now (one `lstat`). Every writer comes through here: a click,
    /// `update`, the undo and redo of Restore to Defaults, a window size recorded once it
    /// settles, the changes made again after a batch.
    /// - The folder itself: its row is replaced, settings and mark. So a choice made in a folder
    ///   that was refused another folder's row replaces that row.
    /// - Another folder: nothing is written, cached or told. What was kept for a folder that
    ///   was replaced since never lands on the folder standing there, nor removes its row.
    /// - Nothing (the folder is in a Trash, say): written by path without a mark, as before,
    ///   for Put Back to find. A row marked for another folder is left alone.
    /// Restore to Defaults removes the row only if it has no mark or this folder's. A row
    /// without a mark is left when the folder is listed alike: it was not given to this folder
    /// (`pathOnlyRow`), so it is not this folder's to remove.
    func set(_ value: FolderViewOverrides, for folder: FolderIdentity) {
        guard !isWritingBatch else {
            queue({ $0 = value }, showing: value, for: folder)
            return
        }
        // A row names where its folder is now (by inode; one `stat` when it is in place): a
        // window yet to follow its folder names the place it left, where a folder made later
        // would take the row. A folder gone gets none.
        guard let folder = value.isEmpty || !folder.supportsPersistentIDs ? folder : folder.locatedNow() else { return }
        let standing = folder.keyedByListing && !folder.supportsPersistentIDs ? folder.standing : nil
        if standing == .another { return }
        do {
            if value.isEmpty {
                let statement: OpaquePointer
                if folder.supportsPersistentIDs {
                    statement = try sql.prepared("DELETE FROM folder_views WHERE volume = ?1 AND inode = ?2")
                    sqlite3_bind_int64(statement, 2, Int64(bitPattern: folder.inode))
                } else {
                    // The listings are read only when there is a row without a mark to remove.
                    let leavesUnmarked =
                        try folder.madeFor != nil && hasRowWithoutMark(at: folder) && folder.isListedAlike
                    // ?3 the folder's mark. ?4: 1 when a row without a mark is not its to remove.
                    statement = try sql.prepared(
                        """
                        DELETE FROM folder_views WHERE volume = ?1 AND path = ?2 AND inode IS NULL
                            AND (?3 IS NULL OR (made_for IS NULL AND ?4 = 0) OR made_for = ?3)
                        """)
                    sql.bind(statement, 2, folder.key.path)
                    bind(statement, 3, mark: folder.madeFor)
                    sqlite3_bind_int(statement, 4, leavesUnmarked ? 1 : 0)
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
                } else if standing == .nothing {
                    // ?6 the folder's mark. The folder is away: a new row has no mark, and only
                    // a row without a mark, or with this folder's, is changed. Its mark stays.
                    statement = try sql.prepared(
                        """
                        INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
                        VALUES (?1, NULL, ?3, ?4, ?5, NULL)
                        ON CONFLICT(volume, path) WHERE inode IS NULL
                        DO UPDATE SET settings = excluded.settings, updated = excluded.updated
                        WHERE ?6 IS NULL OR folder_views.made_for IS NULL OR folder_views.made_for = ?6
                        """)
                    bind(statement, 6, mark: folder.madeFor)
                } else {
                    // ?6 the folder's mark. NULL (nothing is compared): a row's mark stays as
                    // it is, as in schema 4. 0 (an inode that identifies nothing): no mark.
                    // Else the row becomes this folder's.
                    statement = try sql.prepared(
                        """
                        INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
                        VALUES (?1, NULL, ?3, ?4, ?5, NULLIF(?6, 0))
                        ON CONFLICT(volume, path) WHERE inode IS NULL
                        DO UPDATE SET settings = excluded.settings, updated = excluded.updated,
                            made_for = CASE WHEN ?6 IS NULL THEN folder_views.made_for ELSE NULLIF(?6, 0) END
                        """)
                    bind(statement, 6, mark: folder.madeFor)
                }
                sql.bind(statement, 1, folder.key.volume)
                sql.bind(statement, 3, folder.key.path)
                sql.bind(statement, 4, json)
                sqlite3_bind_double(statement, 5, Date().timeIntervalSince1970)
                try sql.stepDone(statement)
                // Another folder's row stood in the way: nothing was written, nothing is shown.
                if standing == .nothing, sql.changes == 0 { return }
            }
        } catch {
            // The choice still applies for this session.
            Log.settings.error("Saving settings failed: \(error.localizedDescription, privacy: .public)")
        }
        cache[CacheKey(folder)] = (folder.key.path, value, folder.madeFor)
        postChange(of: folder)
    }

    /// During a batch: `value` is shown at once (cache and windows), and `change` is made again
    /// once the batch has ended, on the folder's row as it left it.
    private func queue(
        _ change: @escaping (inout FolderViewOverrides) -> Void, showing value: FolderViewOverrides,
        for folder: FolderIdentity
    ) {
        queuedWrites.append(.change(change, folder))
        cache[CacheKey(folder)] = (folder.key.path, value, folder.madeFor)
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
                    source, to: targets, on: folder, moveMark: mark, connection: connection, hooks: hooks, fresh: true)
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
                    on: record.folder, moveMark: mark, connection: connection, hooks: hooks, fresh: false)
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
            case .moves(let moves, let broken): applyPathKeyedMoves(moves, broken: broken)
            case .gone(let volume, let cleared, let broken): forget(on: volume, cleared: cleared, broken: broken)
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
    ///
    /// On a FAT or exFAT volume a folder that moved may leave behind another folder listed with
    /// the name it had: the two were listed alike, and a row without a mark at that key, or
    /// below it, is not shown to be either one's (rule B15, `brokenPairs`). Those rows stay,
    /// marked "owner unknown", and a row with a mark there goes only with its folder. `seen`:
    /// what the windows saw of the folders that left their keys (their inode, when they were
    /// last seen there), none off FAT and exFAT. Nil: each moved folder found on a listed volume
    /// tells its own (`folder(_:movedTo:)`, tests).
    func foldersMoved(_ moves: [(old: FolderIdentity, new: FolderIdentity)], seen departures: [Departure]? = nil) {
        let moves = moves.filter { move in
            !move.old.supportsPersistentIDs && !move.new.supportsPersistentIDs
                && move.old.key.volume == move.new.key.volume && !move.old.key.path.isEmpty
                && !move.new.key.path.isEmpty
        }
        let changed = moves.filter { !sameBytes($0.old.key.path, $0.new.key.path) }
        guard !changed.isEmpty else { return }
        let told =
            departures
            ?? changed.compactMap { move in
                move.old.madeFor == nil
                    ? nil
                    : Departure(key: move.old.key, inode: move.old.inode, mount: move.old.volumeRootPath, seenThereAt: nil)
            }
        let left = told.filter { departure in
            changed.contains { $0.old.key.volume == departure.key.volume && sameBytes($0.old.key.path, departure.key.path) }
        }
        // Listed now, after the move, also during a batch: later the parent may hold anything.
        let broken = brokenPairs(left)
        // Told at once, even during a batch: an undo made meanwhile must find its folder there.
        pathKeyedMoves.append(moves)
        guard !isWritingBatch else {
            queuedWrites.append(.moves(moves, broken: broken))
            return
        }
        applyPathKeyedMoves(moves, broken: broken)
    }

    /// A folder a window saw leave its key on a FAT or exFAT volume: renamed, moved, deleted or
    /// put in a Trash (rule B15).
    nonisolated struct Departure: Sendable {
        /// The key it left.
        let key: FolderKey
        /// Its inode while it was there (`FolderAncestry.Held.inode`; 0 when none was read).
        let inode: UInt64
        /// The mount point of its volume: where the key's parent is listed.
        let mount: String
        /// When the window last saw it at its key, in seconds since 1970. Nil: unknown.
        let seenThereAt: Double?
        /// When the window read the note that told it left, in seconds since 1970. Nil: no note
        /// was read, or unknown.
        var toldAt: Double? = nil
        /// What the listing pass of the window's last look told of it there (rule B15h,
        /// `FolderAncestry.Held.look`). Nil: unknown.
        var look: FolderSpelling.Look? = nil
        /// Deleted, as its kqueue told: not put in a Trash (rule B15i).
        var deleted = false
    }

    /// Rule B15: the folders of `departures` that were one of two folders listed alike. While two
    /// folders are listed alike, a row without a mark at their key is refused to both (B14).
    /// Once one has left, the other is listed alone there; the rows went with the one that moved
    /// and were given to it at its new place, or were given to the one left [verify F1, review
    /// F1, break F1, review F5]. Nothing tells whose such a row is. The key's parent is listed
    /// once for each folder told (`FolderSpelling.isNameLeftToAnother`, with what the window's
    /// last look told of the folder: B15h), outermost first: a key below a broken pair's is
    /// covered by it, and not listed.
    ///
    /// B15g: a folder that leaves a key below a name listed alike now (`FolderSpelling
    /// .isListedAlike` of the key's parent) left a key two folders shared too, in the other's
    /// mount sessions: moved out from under that name, it was given the row it had been refused
    /// [re-code F2]. One more pass per name above the key, asked only when no other folder
    /// carries the key's own name.
    ///
    /// Not seen, a pair is not broken here: a deletion or a rename no window saw gives the rows
    /// to the other folder, as before (accepted in section 5 of the addendum).
    private func brokenPairs(_ departures: [Departure]) -> [Departure] {
        var broken: [Departure] = []
        var asked: [Departure] = []
        for departure in departures.sorted(by: { $0.key.path.utf8.count < $1.key.path.utf8.count })
        where !departure.key.path.isEmpty {
            func holds(_ other: Departure) -> Bool {
                other.key.volume == departure.key.volume && FolderPath.isAtOrInside(departure.key.path, other.key.path)
            }
            if broken.contains(where: holds) { continue }
            // Two windows on one folder tell it twice.
            if asked.contains(where: { $0.key.volume == departure.key.volume && sameBytes($0.key.path, departure.key.path) }) {
                continue
            }
            asked.append(departure)
            let parent = FolderPath.parent(of: departure.key.path) ?? ""
            if FolderSpelling.isNameLeftToAnother(
                relative: departure.key.path, belowMount: departure.mount, leftBy: departure.inode,
                seenThereAt: departure.seenThereAt, toldAt: departure.toldAt, look: departure.look)
                || !parent.isEmpty && FolderSpelling.isListedAlike(relative: parent, belowMount: departure.mount)
            {
                broken.append(departure)
            }
        }
        if !broken.isEmpty { Log.settings.info("Rows of two folders listed alike kept from both") }
        return broken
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
        // Still the folder a window found, if it was one: what is written for it stays under
        // the rule in `set`. Still on its own mount too: a rename does not change the volume.
        return FolderIdentity(
            key: FolderKey(volume: folder.key.volume, path: path),
            url: URL(fileURLWithPath: folder.absolutePath(forRelative: path), isDirectory: true),
            inode: folder.inode, volumeRootPath: folder.volumeRootPath, supportsPersistentIDs: false,
            keyedByListing: folder.keyedByListing, mountVolume: folder.mountVolume)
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

    private func applyPathKeyedMoves(_ moves: [(old: FolderIdentity, new: FolderIdentity)], broken: [Departure]) {
        var movedKeys: [FolderKey] = []
        var marked = false
        for (volume, moves) in Dictionary(grouping: moves, by: { $0.old.key.volume }) {
            do {
                let pairs = broken.filter { $0.key.volume == volume }
                let done = try movePathKeyedRows(on: volume, moves.map { ($0.old.key.path, $0.new.key.path) }, broken: pairs)
                if done.moved { movedKeys += moves.filter { !sameBytes($0.old.key.path, $0.new.key.path) }.map(\.new.key) }
                if done.marked { marked = true }
            } catch {
                Log.settings.error("Moving a folder's settings failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        // A folder given a row now owner unknown (one under another spelling of the key, which
        // did not move) is refused it at its next read.
        if marked { cache.removeAll() }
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

    /// `moved` false when no row was at any of the old paths. At and below the key of a pair
    /// listed alike that a move broke (`broken`), a row without a mark stays, marked "owner
    /// unknown", under that key's bytes and under every other spelling of it (B15a, B15f:
    /// `marked` true when one was), and a row with a mark goes only with its folder (B15b).
    private func movePathKeyedRows(on volume: String, _ moves: [(old: String, new: String)], broken: [Departure]) throws
        -> (moved: Bool, marked: Bool)
    {
        // Nothing found returns from the transaction, which commits (it only read, or marked).
        return try sql.transaction {
            // Before the rows that move are read: those marked now stay where they are.
            let marked = try markRowsWithoutAMark(on: volume, atOrBelow: broken.map(\.key.path))
            var rows: [Int64: (path: String, settings: String, updated: Double, madeFor: Int64?)] = [:]
            for move in moves where !sameBytes(move.old, move.new) {
                for query in [Self.movedOwnRowQuery, Self.movedRowsBelowQuery] {
                    let select = try sql.prepared(query)
                    sql.bind(select, 1, volume)
                    sql.bind(select, 2, move.old)
                    while sqlite3_step(select) == SQLITE_ROW {
                        rows[sqlite3_column_int64(select, 0)] = (
                            sql.text(select, 1), sql.text(select, 2), sqlite3_column_double(select, 3),
                            sqlite3_column_type(select, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(select, 4)
                        )
                    }
                    sqlite3_reset(select)
                }
            }
            guard !rows.isEmpty else { return (false, marked) }
            // Rows that stay where they are: every row at or below a broken pair's key, but one
            // with a mark whose folder moved with the folder that left.
            var staying: Set<Int64> = []
            for (id, row) in rows {
                guard let pair = broken.first(where: { FolderPath.isAtOrInside(row.path, $0.key.path) }) else { continue }
                if let mark = row.madeFor, mark > 0, let path = FolderPath.moved(row.path, by: moves),
                    Self.goesWithItsFolder(at: row.path, markedFor: mark, to: path, leaving: pair)
                {
                    continue
                }
                staying.insert(id)
            }
            for id in rows.keys where !staying.contains(id) { try delete(id: id) }
            // A row goes with the innermost moved folder that holds it, with its mark: it is
            // still that folder's. What was stored at its new place belonged to a folder that is
            // no longer there, and is replaced whole.
            let place = try sql.prepared(
                """
                INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
                VALUES (?1, NULL, ?2, ?3, ?4, ?5)
                ON CONFLICT(volume, path) WHERE inode IS NULL
                DO UPDATE SET settings = excluded.settings, updated = excluded.updated, made_for = excluded.made_for
                """)
            for (id, row) in rows where !staying.contains(id) {
                guard let path = FolderPath.moved(row.path, by: moves) else { continue }
                sql.bind(place, 1, volume)
                sql.bind(place, 2, path)
                sql.bind(place, 3, row.settings)
                sqlite3_bind_double(place, 4, row.updated)
                bind(place, 5, mark: row.madeFor)
                try sql.stepDone(place)
            }
            return (true, marked)
        }
    }

    /// B15b: a row marked for a folder (`mark`, a real inode), at or below the key a broken
    /// pair's folder left, goes to `path` with the move when it is that folder's own row, or
    /// when `lstat` there gives that inode: the folder it was made for moved with it. Otherwise
    /// it may be the other folder's, or a subfolder's that is not there: it stays.
    private static func goesWithItsFolder(at old: String, markedFor mark: Int64, to path: String, leaving pair: Departure) -> Bool {
        if old.utf8.elementsEqual(pair.key.path.utf8), FolderIdentity.isRealInode(pair.inode), mark == Int64(pair.inode) {
            return true
        }
        var info = stat()
        let absolute = pair.mount == "/" ? "/" + path : pair.mount + "/" + path
        return lstat(absolute, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && Int64(bitPattern: UInt64(info.st_ino)) == mark
    }

    /// B15a: the mark "owner unknown" given to one row: no folder has the inode -1.
    static let ownerUnknownStatement = "UPDATE folder_views SET made_for = -1 WHERE id = ?1"

    /// The row at a moved folder's old path (?2), and the rows of the folders inside it. Two
    /// lookups on the index of the rows keyed by path: written as one statement with `OR`,
    /// SQLite read every row of the volume (11 ms per moved folder with 200,000 rows on it,
    /// against 0.001 ms and 0.6 ms) [measured: known/design-final, `sql.py`]. The tests check
    /// the plans.
    static let movedOwnRowQuery = """
        SELECT id, path, settings, updated, made_for FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND path = ?2
        """
    static let movedRowsBelowQuery = """
        SELECT id, path, settings, updated, made_for FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND path >= ?2 || '/' AND path < ?2 || '0'
        """

    // MARK: Folders seen gone

    /// Windows saw folders deleted, or moved to a Trash, on a volume keyed by path: each is
    /// the key the folder had and its inode. The row at that path, if it was made for that
    /// folder, and the rows of the folders inside it lose their mark. Their settings stay. So a
    /// folder made again there, or put back, takes them by path, as it always did on these
    /// volumes: to the user it is the same folder. Without this it would be refused them as
    /// another folder (`pathOnlyRow`). A row at the path made for another folder is left: that
    /// folder was made there since, and chose.
    ///
    /// No setting changes, so no window is told. During a batch it waits for the batch to end,
    /// in turn with the moves told meanwhile.
    ///
    /// Each folder as the window saw it (`Departure`): where another folder is still listed with
    /// its name, the two were listed alike (rule B15, `brokenPairs`). Then no mark at or below
    /// its key is cleared, and the rows without a mark there, under any spelling of the key, are
    /// marked "owner unknown": the folder left there, listed alone now, was given them (B15a,
    /// B15f). A folder made again there later is refused them too: a loss, accepted. After a
    /// deletion the rows marked for the folders that were there are marked so too (B15i): FAT,
    /// and exFAT, give a folder made later a freed cluster, so its inode, and it was given them.
    func foldersGone(_ gone: [Departure]) {
        // The volume's root (an empty path) is never gone.
        let gone = gone.filter { !$0.key.path.isEmpty }
        guard !gone.isEmpty else { return }
        // Listed now, after the event, also during a batch.
        let broken = brokenPairs(gone)
        for volume in Set(gone.map(\.key.volume)) {
            let pairs = broken.filter { $0.key.volume == volume }
            let cleared = gone.filter { folder in
                folder.key.volume == volume && !pairs.contains { FolderPath.isAtOrInside(folder.key.path, $0.key.path) }
            }
            forgetOrQueue(on: volume, cleared: cleared.map { ($0.key.path, $0.inode) }, broken: pairs)
        }
    }

    /// The same for folders known by their key and inode alone (tests): their marks are
    /// cleared, nothing is listed.
    func foldersGone(on volume: String, _ gone: [(path: String, inode: UInt64)]) {
        forgetOrQueue(on: volume, cleared: gone.filter { !$0.path.isEmpty }, broken: [])
    }

    /// Rule B15m: folders a window let go of on a FAT or exFAT volume after they left their
    /// keys by a way it did not see (moved where it could not follow, or deleted before their
    /// note was read: `FolderAncestry.takeLeaving`). Only B15's check runs for each: where the
    /// folder was one of two listed alike, the rows at and below its key are marked as for a
    /// pair broken by a move or a deletion seen (B15a, B15f, and B15i for those taken for
    /// deleted). Nothing is moved and no mark is cleared: nothing proves where the folder went.
    func foldersLeft(_ left: [Departure]) {
        let left = left.filter { !$0.key.path.isEmpty }
        guard !left.isEmpty else { return }
        let broken = brokenPairs(left)
        for volume in Set(broken.map(\.key.volume)) {
            forgetOrQueue(on: volume, cleared: [], broken: broken.filter { $0.key.volume == volume })
        }
    }

    /// `forget` now, or once the batch writing now ends.
    private func forgetOrQueue(on volume: String, cleared: [(path: String, inode: UInt64)], broken: [Departure]) {
        guard !cleared.isEmpty || !broken.isEmpty else { return }
        guard !isWritingBatch else {
            queuedWrites.append(.gone(volume, cleared: cleared, broken: broken))
            return
        }
        forget(on: volume, cleared: cleared, broken: broken)
    }

    /// Clears the marks of `cleared` (B9), and gives the mark "owner unknown" to the rows at and
    /// below the key of each pair of `broken` that are not shown to be anyone's (B15a, B15f,
    /// B15i). One transaction.
    private func forget(on volume: String, cleared gone: [(path: String, inode: UInt64)], broken: [Departure]) {
        do {
            let changed = try sql.transaction {
                var changed = try markRowsWithoutAMark(on: volume, atOrBelow: broken.map(\.key.path))
                if try markRowsOfFoldersDeleted(on: volume, atOrBelow: broken.filter(\.deleted)) { changed = true }
                for folder in gone {
                    // No row is marked for an inode that identifies nothing, and the bits of
                    // 2^64 - 1 (an exFAT folder without a cluster) are those of "owner unknown".
                    if FolderIdentity.isRealInode(folder.inode) {
                        let own = try sql.prepared(Self.goneOwnRowStatement)
                        sql.bind(own, 1, volume)
                        sql.bind(own, 2, folder.path)
                        sqlite3_bind_int64(own, 3, Int64(bitPattern: folder.inode))
                        try sql.stepDone(own)
                        if sql.changes > 0 { changed = true }
                    }
                    let below = try sql.prepared(Self.goneRowsBelowStatement)
                    sql.bind(below, 1, volume)
                    sql.bind(below, 2, folder.path)
                    try sql.stepDone(below)
                    if sql.changes > 0 { changed = true }
                }
                return changed
            }
            // A folder refused one of these rows is given it at its next read; a folder given
            // one of those now owner unknown is refused it.
            if changed { cache.removeAll() }
        } catch {
            // The rows stay guarded: a folder made again there shows the defaults.
            Log.settings.error("Forgetting a deleted folder failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The row at a gone folder's path (?2) made for it (?3), and the marked rows of the
    /// folders inside it. Two statements, each on the index of the rows keyed by path: joined
    /// with `OR` they read every row of the volume (12 ms with 200,000 rows on it, against
    /// 0.001 ms and 0.3 ms) [measured: known/design-final, `sql.py`]. The tests check the plans.
    static let goneOwnRowStatement = """
        UPDATE folder_views SET made_for = NULL WHERE volume = ?1 AND inode IS NULL AND path = ?2 AND made_for = ?3
        """
    static let goneRowsBelowStatement = """
        UPDATE folder_views SET made_for = NULL WHERE volume = ?1 AND inode IS NULL AND made_for > 0
          AND path >= ?2 || '/' AND path < ?2 || '0'
        """

    /// B15a, B15f: the rows without a mark at or below the keys of broken pairs (`keys`), marked
    /// "owner unknown"; true when one was.
    ///
    /// At and below each key as FAT and exFAT compare names (`isAtOrInside(_:sameNamesAs:)`), not
    /// only at its bytes. A build from before the listed spelling stored rows under `realpath`'s
    /// spelling (composed, in another case), and `legacyRow` gives such a row to the folder its
    /// path leads to: the one left, once it is listed alone [re-sticks F1, re-code F1, real exFAT
    /// with the Release build]. Every row without a mark of the volume is read for that, on an
    /// index of the volume's rows: a broken pair is rare.
    private func markRowsWithoutAMark(on volume: String, atOrBelow keys: [String]) throws -> Bool {
        guard !keys.isEmpty else { return false }
        let select = try sql.prepared(Self.rowsWithoutAMarkQuery)
        defer { sqlite3_reset(select) }
        sql.bind(select, 1, volume)
        var found: [Int64] = []
        // To its end: a read stopped by an error throws, and nothing is marked.
        while try sql.stepRow(select) {
            let path = sql.text(select, 1)
            if keys.contains(where: { Self.isAtOrInside(path, sameNamesAs: $0) }) { found.append(sqlite3_column_int64(select, 0)) }
        }
        try markOwnerUnknown(found)
        return !found.isEmpty
    }

    /// B15i: after a deletion seen of one of two folders listed alike, the rows at and below its
    /// key (`gone`) marked for a folder that does not stand at their path now get the mark
    /// "owner unknown"; true when one did. Those are the deleted folder's and its subfolders':
    /// FAT gives a folder made later a freed cluster, so the inode of one of them, and that
    /// folder was given its row [re-sticks F3, FAT32]. Not those of the folder left there, nor of
    /// its subfolders (one `lstat` each), and not after a move to a Trash: such a folder keeps its
    /// cluster and its rows, for Put Back.
    private func markRowsOfFoldersDeleted(on volume: String, atOrBelow gone: [Departure]) throws -> Bool {
        var found: [Int64] = []
        for pair in gone {
            for query in [Self.movedOwnRowQuery, Self.movedRowsBelowQuery] {
                let select = try sql.prepared(query)
                defer { sqlite3_reset(select) }
                sql.bind(select, 1, volume)
                sql.bind(select, 2, pair.key.path)
                // To its end, as above.
                while try sql.stepRow(select) {
                    guard sqlite3_column_type(select, 4) != SQLITE_NULL else { continue }
                    let mark = sqlite3_column_int64(select, 4)
                    if mark > 0, !Self.stands(markedFor: mark, at: sql.text(select, 1), below: pair.mount) {
                        found.append(sqlite3_column_int64(select, 0))
                    }
                }
            }
        }
        try markOwnerUnknown(found)
        return !found.isEmpty
    }

    private func markOwnerUnknown(_ rows: [Int64]) throws {
        guard !rows.isEmpty else { return }
        let mark = try sql.prepared(Self.ownerUnknownStatement)
        for id in rows {
            sqlite3_reset(mark)
            sqlite3_bind_int64(mark, 1, id)
            try sql.stepDone(mark)
        }
    }

    /// The folder at `path` (a key below the mount point `mount`) has the inode `mark` (one
    /// `lstat`).
    private static func stands(markedFor mark: Int64, at path: String, below mount: String) -> Bool {
        var info = stat()
        let absolute = mount == "/" ? "/" + path : mount + "/" + path
        return lstat(absolute, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR && Int64(bitPattern: UInt64(info.st_ino)) == mark
    }

    /// B15f, B15l: every row without a mark on a volume (?1), on an index of that volume's rows
    /// (the tests check the plan). A row version 1 wrote there (its inode set, meaning nothing
    /// on such a volume) too: `pathOnlyRow` gives it by path, as a row keyed by path.
    static let rowsWithoutAMarkQuery = """
        SELECT id, path FROM folder_views WHERE volume = ?1 AND made_for IS NULL
        """

    /// Whether `path` is `key` or below it, names compared as FAT and exFAT compare them: one
    /// name in two canonically equivalent spellings, or in two cases, is one name (rule B15f).
    /// Names are cut by bytes, as keys are, and compared one by one. Foundation's comparison
    /// takes a few more names for one ("ß" and "SS"): a broken pair then marks one row too many,
    /// a loss, never another folder's choices.
    nonisolated static func isAtOrInside(_ path: String, sameNamesAs key: String) -> Bool {
        let slash = UInt8(ascii: "/")
        let keyNames = key.utf8.split(separator: slash)
        let names = path.utf8.split(separator: slash)
        guard !keyNames.isEmpty, names.count >= keyNames.count else { return false }
        return zip(keyNames, names).allSatisfy { keyName, name in
            keyName.elementsEqual(name)
                || String(decoding: keyName, as: UTF8.self).compare(String(decoding: name, as: UTF8.self), options: .caseInsensitive)
                    == .orderedSame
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

    #if DEBUG
        /// Tests: the store's own SQLite connection (to make one of its reads end with an error).
        var connectionForTesting: OpaquePointer? { sql.handle }
    #endif

    // MARK: Schema and upkeep

    /// Brings the database to version 5 in one transaction. Version 4 added the app's defaults
    /// table; the folders' new options live in their JSON. Version 5 adds `made_for` to
    /// `folder_views`: the inode of the folder a row keyed by path was made for (see
    /// `pathOnlyRow`), NULL on every row from before and on every row keyed by inode. No index
    /// is added. A version-4 build still works on the file: it does not migrate, and each of
    /// its statements names its columns (the tests run them).
    private func migrate() throws {
        guard try schemaVersion() < 5 else { return }
        try sql.transaction {
            // Read again under the lock: another copy of the app (an installed one beside a Debug
            // build, or a second launch) may have migrated the file while this one waited for it.
            // Read only before, the version was 4 and `made_for` was added twice: "duplicate
            // column name", and the store did not open [review F3].
            let version = try schemaVersion()
            guard version < 5 else { return }
            if version < 3 { try migrateToVersion3(from: version) }
            try sql.execute(
                """
                CREATE TABLE IF NOT EXISTS view_defaults(
                    scope TEXT PRIMARY KEY CHECK (scope IN ('list', 'thumbnails')),
                    settings TEXT NOT NULL,
                    updated REAL NOT NULL
                ) WITHOUT ROWID;
                """)
            // A new file gets the column the same way: the steps above make the table without it.
            try sql.execute("ALTER TABLE folder_views ADD COLUMN made_for INTEGER")
            try sql.execute("PRAGMA user_version = 5")
        }
    }

    /// The file's `user_version`.
    private func schemaVersion() throws -> Int32 {
        let statement = try sql.prepared("PRAGMA user_version")
        defer { sqlite3_reset(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : 0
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
    /// for the path of that object, believed only when the folder is found there (below). Only
    /// meaningful where `supportsPersistentIDs` is true. The volume is the one at this folder's
    /// path or, when nothing is there any more (a folder kept for later, moved since), at the
    /// nearest folder above it, never above the volume's root nor at "/" (the startup disk's
    /// System volume; its folders are on its Data volume).
    nonisolated func locationOfFolder(withInode inode: UInt64) -> FolderLocation {
        var volume = statfs()
        var place = path
        while statfs(place, &volume) != 0 {
            guard place != volumeRootPath, let parent = FolderPath.parent(of: place), parent != "/" else { return .unknown }
            place = parent
        }
        var fsid = volume.f_fsid
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var found =
            fsgetpath(&buffer, buffer.count, &fsid, inode) >= 0
            ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : nil
        let failure = errno
        #if DEBUG
            if let answer = Self.fsgetpathAnswersForTesting.withLock({ $0[inode] }) { found = answer }
        #endif
        guard let found else { return failure == ENOENT ? .gone : .unknown }
        // The answer is checked: APFS went on answering for a deleted folder with the path it
        // had, for minutes and across relaunches (5 runs of 16 of `rm -rf P; mkdir -p P/s P/a`
        // under a window on P/a). Believed, the deleted P lived on where the new P stood, and
        // neither P nor P/a took back its choices [measured: known/remake, `remake.sh apfs`].
        // The folder is there when `lstat` gives its inode, on the device of a folder known to
        // be on the volume (`statfs` gives another ID on the startup disk's System volume
        // [`measure-system.out`]). When another folder is there, or nothing, it is gone if the
        // file system does not find it by its ID either: ENOENT each time in that state, never
        // for a living folder, also while the folders above it were being renamed
        // [`stale-variants.sh`, `mxspike-fsgrace`]. Else it moved this instant: place unknown.
        // A place that cannot be looked at is taken as answered, as before.
        var here = stat()
        var there = stat()
        guard stat(place, &here) == 0 else { return .unknown }
        let isNotThere =
            lstat(found, &there) == 0
            ? there.st_dev != here.st_dev || there.st_ino != inode : errno == ENOENT || errno == ENOTDIR
        if isNotThere {
            let byID = "/.vol/\(UInt32(bitPattern: fsid.val.0))/\(inode)"
            return stat(byID, &there) != 0 && errno == ENOENT ? .gone : .unknown
        }
        let components = found.split(separator: "/")
        if components.contains(".Trash") || components.contains(".Trashes") { return .inTrash }
        return .at(found)
    }

    #if DEBUG
        /// Tests: what `fsgetpath` answers for these inodes, whatever the file system says (the
        /// path a deleted folder had, see `locationOfFolder`). By inode and behind a lock: tests
        /// run side by side, and Apply to Subfolders asks off the main thread.
        nonisolated static let fsgetpathAnswersForTesting = OSAllocatedUnfairLock(initialState: [UInt64: String]())
    #endif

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
