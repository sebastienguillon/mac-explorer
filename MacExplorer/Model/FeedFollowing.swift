import Darwin
import Foundation
import SQLite3

/// A folder as `lstat` finds it on the feed's volume: its inode and its birth time.
nonisolated struct FeedStamp: Sendable, Equatable {
    let inode: UInt64
    let birth: Double
}

/// What a plan asks of the volume (rule B18). Every question opens nothing but the folders
/// asked about; the planner checks its cancel flag before each one, so an eject is never held
/// up (`WalkRegistry`).
nonisolated protocol FeedProbe: Sendable {
    /// The folder at `relative` (below the mount): a directory on the feed's device, or nil.
    func stamp(at relative: String) -> FeedStamp?
    /// `relative` spelled as the listings spell it (`FolderSpelling.keyPath`), each parent read
    /// at most once per `memo`.
    func keyPath(_ relative: String, memo: ListingMemo?) -> String
    /// Whether a name of `relative` is listed alike (`FolderSpelling.isListedAlike`).
    func isListedAlike(_ relative: String, memo: ListingMemo?) -> Bool
    /// The names `relative` lists that may be folders, as listed; nil when it cannot be read.
    func folderNames(in relative: String) -> [String]?
}

nonisolated extension FeedProbe {
    func folderNames(in relative: String) -> [String]? { nil }
}

/// The volume itself: `lstat` below the mount, on its device, and the listings.
nonisolated struct VolumeFeedProbe: FeedProbe {
    let mount: String
    let device: dev_t

    init(mount: String, device: dev_t) {
        self.mount = mount
        self.device = device
    }

    func stamp(at relative: String) -> FeedStamp? {
        let path = relative.isEmpty ? mount : (mount == "/" ? "/" + relative : mount + "/" + relative)
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device else { return nil }
        return FeedStamp(inode: FolderIdentity.inode(info, at: path), birth: FolderIdentity.birth(info, at: path))
    }

    func keyPath(_ relative: String, memo: ListingMemo?) -> String {
        FolderSpelling.keyPath(ofRelative: relative, belowMount: mount, memo: memo)
    }

    func isListedAlike(_ relative: String, memo: ListingMemo?) -> Bool {
        FolderSpelling.isListedAlike(relative: relative, belowMount: mount, memo: memo)
    }

    func folderNames(in relative: String) -> [String]? {
        let path = relative.isEmpty ? mount : (mount == "/" ? "/" + relative : mount + "/" + relative)
        guard let directory = opendir(path) else { return nil }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let type = Int32(entry.pointee.d_type)
            guard type == DT_DIR || type == DT_UNKNOWN else { continue }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        return names
    }
}

/// A row the feed may move: one with a stamp (a real mark and a birth), from the table or
/// displaced by a window's move (`FolderSettingsStore.displacedRows`).
nonisolated struct FeedRow: Sendable, Equatable {
    enum Source: Hashable, Sendable {
        case row(Int64)
        case displaced(Int)
    }

    let source: Source
    let key: String
    let mark: Int64
    let birth: Double
    /// The UTC offset `birth` was read in (`made_for_offset`). Nil: unknown (compared exactly).
    var offset: Int? = nil
    let updated: Double
}

/// A row at a target key that does not move in this plan, with its stamp when it has one.
nonisolated struct FeedOccupant: Sendable, Equatable {
    let id: Int64
    let mark: Int64?
    var birth: Double? = nil
    var offset: Int? = nil
}

/// One row to move: as the plan read it (the write checks it still is), and its target key.
nonisolated struct FeedMove: Sendable, Equatable {
    let row: FeedRow
    let to: String
}

/// A row a gone folder left (rule B9): its key, and the gone folder's birth, the offset it was
/// read in, and its inode (nil: kept by a build before schema 8). `bound`: the gone folder's
/// bound (`made_for_gone`), read only where the plan carries such rows (nil: unknown).
nonisolated struct GoneRow: Sendable, Equatable {
    let id: Int64
    let key: String
    let birth: Double
    var offset: Int? = nil
    var inode: Int64? = nil
    var bound: Double? = nil
}

/// A gone folder's row to carry with the rename of a folder above it (`FeedFollowing.plan`, step
/// 6): as the plan read it (the write checks it still is), and its target key.
nonisolated struct GoneMove: Sendable, Equatable {
    let row: GoneRow
    let to: String
}

/// What a plan found.
nonisolated struct FeedPlanResult: Sendable, Equatable {
    var moves: [FeedMove] = []
    /// Rows at targets replaced (rule 5), with the mark they had.
    var replaced: [FeedOccupant] = []
    var relevant = 0
    var movers = 0
    /// Gone folders' rows carried by the rename of a folder above them (step 6).
    var goneMoves: [GoneMove] = []
}

/// A plan to write on main (`FolderSettingsStore.applyFeedPlan`).
nonisolated struct FeedPlan: Sendable {
    let volume: String
    let mount: String
    var moves: [FeedMove]
    var replaced: [FeedOccupant]
    var goneMoves: [GoneMove] = []
}

/// What the write did.
nonisolated enum FeedWriteOutcome: Sendable, Equatable {
    /// Table rows moved, and displaced rows written at their folders.
    case written(moved: Int, restored: Int)
    /// A batch was writing: the plan is made again after it.
    case retry
    /// The feed stopped: nothing was written.
    case discarded
}

/// A mark early marking gives (rule B17), as the plan read the row.
nonisolated struct EarlyMark: Sendable, Equatable {
    let id: Int64
    let path: String
    let mark: Int64
    let birth: Double
    /// True: the row had no mark. False: a marked row whose birth is set.
    let unmarked: Bool
}

/// The feed's own connection to the settings file, opened read-only (rule B18): its reads on
/// the work queue never wait for the store's writes, and never write. Used on one queue.
nonisolated final class FeedRowReader: @unchecked Sendable {
    private let sql: SQLiteConnection

    init(path: String) throws {
        sql = try SQLiteConnection(path: path, readOnly: true)
    }

    func close() { sql.close() }

    /// The rows the feed may move: keyed by path, with a stamp. On the index of the volume's
    /// rows keyed by path (a test checks the plan).
    static let rowsQuery = """
        SELECT id, path, made_for, made_for_birth, updated, made_for_offset FROM folder_views
        INDEXED BY folder_views_path_only
        WHERE volume = ?1 AND inode IS NULL AND made_for > 0 AND made_for_birth IS NOT NULL
        """

    static let occupantsQuery = """
        SELECT id, made_for, made_for_birth, made_for_offset FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND path = ?2
        """

    /// Not a gone folder's row (a birth without a mark, rule B9): the window decides it.
    static let unmarkedQuery = """
        SELECT id, path FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND made_for IS NULL AND made_for_birth IS NULL AND id > ?2
        ORDER BY id LIMIT ?3
        """

    /// The row a gone folder left at a key (rule B9: no mark, its birth, and its inode from
    /// schema 8), on the index of the rows keyed by path.
    static let goneRowQuery = """
        SELECT id, made_for_birth, made_for_offset, made_for_gone_inode, path FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND path = ?2 AND made_for IS NULL AND made_for_birth IS NOT NULL
        """

    /// The rows gone folders left below a key (?2), on the same index.
    static let goneRowsBelowQuery = """
        SELECT id, made_for_birth, made_for_offset, made_for_gone_inode, path FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND path >= ?2 || '/' AND path < ?2 || '0' AND made_for IS NULL
          AND made_for_birth IS NOT NULL
        """

    func goneRow(on volume: String, at key: String) throws -> GoneRow? {
        try goneRows(Self.goneRowQuery, on: volume, key).first
    }

    func goneRows(on volume: String, below key: String) throws -> [GoneRow] {
        try goneRows(Self.goneRowsBelowQuery, on: volume, key)
    }

    /// Every row gone folders left on a volume, with their bounds (`plan`, step 6).
    static let allGoneRowsQuery = """
        SELECT id, made_for_birth, made_for_offset, made_for_gone_inode, path, made_for_gone FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND made_for IS NULL AND made_for_birth IS NOT NULL
        """

    func goneRows(on volume: String) throws -> [GoneRow] {
        let select = try sql.prepared(Self.allGoneRowsQuery)
        defer { sqlite3_reset(select) }
        sql.bind(select, 1, volume)
        var found: [GoneRow] = []
        while sqlite3_step(select) == SQLITE_ROW {
            found.append(GoneRow(
                id: sqlite3_column_int64(select, 0), key: sql.text(select, 4), birth: sqlite3_column_double(select, 1),
                offset: sqlite3_column_type(select, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(select, 2)),
                inode: sqlite3_column_type(select, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(select, 3),
                bound: sqlite3_column_type(select, 5) == SQLITE_NULL ? nil : sqlite3_column_double(select, 5)))
        }
        return found
    }

    private func goneRows(_ query: String, on volume: String, _ key: String) throws -> [GoneRow] {
        let select = try sql.prepared(query)
        defer { sqlite3_reset(select) }
        sql.bind(select, 1, volume)
        sql.bind(select, 2, key)
        var found: [GoneRow] = []
        while sqlite3_step(select) == SQLITE_ROW {
            found.append(GoneRow(
                id: sqlite3_column_int64(select, 0), key: sql.text(select, 4), birth: sqlite3_column_double(select, 1),
                offset: sqlite3_column_type(select, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(select, 2)),
                inode: sqlite3_column_type(select, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(select, 3)))
        }
        return found
    }

    static let markedQuery = """
        SELECT id, path, made_for, made_for_birth FROM folder_views
        WHERE volume = ?1 AND inode IS NULL AND made_for > 0 AND made_for_birth IS NULL AND id > ?2 ORDER BY id LIMIT ?3
        """

    func rows(on volume: String) throws -> [FeedRow] {
        let select = try sql.prepared(Self.rowsQuery)
        defer { sqlite3_reset(select) }
        sql.bind(select, 1, volume)
        var rows: [FeedRow] = []
        while sqlite3_step(select) == SQLITE_ROW {
            rows.append(FeedRow(
                source: .row(sqlite3_column_int64(select, 0)), key: sql.text(select, 1),
                mark: sqlite3_column_int64(select, 2), birth: sqlite3_column_double(select, 3),
                offset: sqlite3_column_type(select, 5) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(select, 5)),
                updated: sqlite3_column_double(select, 4)))
        }
        return rows
    }

    func occupants(on volume: String, at key: String) throws -> [FeedOccupant] {
        let select = try sql.prepared(Self.occupantsQuery)
        defer { sqlite3_reset(select) }
        sql.bind(select, 1, volume)
        sql.bind(select, 2, key)
        var found: [FeedOccupant] = []
        while sqlite3_step(select) == SQLITE_ROW {
            found.append(FeedOccupant(
                id: sqlite3_column_int64(select, 0),
                mark: sqlite3_column_type(select, 1) == SQLITE_NULL ? nil : sqlite3_column_int64(select, 1),
                birth: sqlite3_column_type(select, 2) == SQLITE_NULL ? nil : sqlite3_column_double(select, 2),
                offset: sqlite3_column_type(select, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(select, 3))))
        }
        return found
    }

    func unmarkedRows(on volume: String, after id: Int64, limit: Int) throws -> [(id: Int64, path: String)] {
        let select = try sql.prepared(Self.unmarkedQuery)
        defer { sqlite3_reset(select) }
        sql.bind(select, 1, volume)
        sqlite3_bind_int64(select, 2, id)
        sqlite3_bind_int64(select, 3, Int64(limit))
        var rows: [(id: Int64, path: String)] = []
        while sqlite3_step(select) == SQLITE_ROW { rows.append((sqlite3_column_int64(select, 0), sql.text(select, 1))) }
        return rows
    }

    func markedRows(on volume: String, after id: Int64, limit: Int) throws
        -> [(id: Int64, path: String, mark: Int64, birth: Double?)]
    {
        let select = try sql.prepared(Self.markedQuery)
        defer { sqlite3_reset(select) }
        sql.bind(select, 1, volume)
        sqlite3_bind_int64(select, 2, id)
        sqlite3_bind_int64(select, 3, Int64(limit))
        var rows: [(id: Int64, path: String, mark: Int64, birth: Double?)] = []
        while sqlite3_step(select) == SQLITE_ROW {
            rows.append((
                sqlite3_column_int64(select, 0), sql.text(select, 1), sqlite3_column_int64(select, 2),
                sqlite3_column_type(select, 3) == SQLITE_NULL ? nil : sqlite3_column_double(select, 3)
            ))
        }
        return rows
    }
}

/// The planner of rule B18: where the folders a burst of renames moved stand now, and which
/// rows go to them. Strings first (relevance), then `lstat` (places), then a search that moves
/// a row only to a key where `lstat` finds its stamp: its mark (inode) and its birth. Missing
/// or out-of-order events only mean fewer moves.
nonisolated enum FeedFollowing {
    struct Cancelled: Error {}

    /// Positions past which every fileID counts as relevant.
    static let positionCap = 100_000

    /// Whether a row's birth, kept in the offset `offset`, and a birth read now are one folder's
    /// (`FolderIdentity.sameBirth(_:keptAt:_:readAt:)`). FAT and exFAT cut a birth down to their
    /// tick when the folder is made (2 s, 10 ms), and the folder reads that same birth after a
    /// rename, a move and a remount [measured: `mxspike-births.sh`], but FAT reads it in the
    /// Mac's offset of now, so a change of offset moves it by exactly that change [measured:
    /// `mxspike-fatdot.py`]. A birth one tick off, or a quarter hour off in one offset, is
    /// another folder, made later with a freed inode: FAT gives a deleted folder's inode to the
    /// next one made anywhere [follow re-check R1].
    static func sameBirth(kept: Double, keptAt offset: Int?, read: Double) -> Bool {
        FolderIdentity.sameBirth(kept, keptAt: offset, read, readAt: FolderIdentity.utcOffsetNow())
    }

    /// How many folders `gapRenames` looks at, at most.
    static let gapLooks = 20_000

    /// Renames made while the stream was stopped for an eject that then failed (follow re-check
    /// R5). fseventsd gave nothing of them afterwards: a stream started again from the last
    /// event, after a failed eject, replayed nothing, not even a rename made before the attempt
    /// [measured: `mxspike-fix2-histgap.sh`]. So they are found by looking. A row whose folder
    /// no longer stands at its key (no folder with its inode there), in a parent that lists
    /// exactly one other folder with its inode and its birth, was renamed in that parent: a
    /// rename pair is made up for it. A folder moved to another parent is not found. Rows below
    /// a folder found renamed are not looked at: the plan takes them with it. `skipping`: the
    /// inodes the feed has events of.
    static func gapRenames(rows: [FeedRow], skipping: Set<UInt64>, probe: any FeedProbe, cancel: CancelFlag)
        -> [(inode: UInt64, old: String, new: String)]
    {
        var found: [(inode: UInt64, old: String, new: String)] = []
        var renamed: [String] = []
        // Per parent: its folders by inode, each looked at once.
        var listed: [String: [UInt64: [(key: String, birth: Double)]]] = [:]
        var looks = 0
        for row in rows.sorted(by: { $0.key.utf8.count < $1.key.utf8.count }) {
            if cancel.isSet || looks > gapLooks { break }
            let inode = UInt64(bitPattern: row.mark)
            guard !skipping.contains(inode), !renamed.contains(where: { FolderPath.isAtOrInside(row.key, $0) }) else {
                continue
            }
            looks += 1
            if probe.stamp(at: row.key)?.inode == inode { continue }
            let parent = (row.key as NSString).deletingLastPathComponent
            let name = (row.key as NSString).lastPathComponent
            if listed[parent] == nil {
                var byInode: [UInt64: [(key: String, birth: Double)]] = [:]
                for other in probe.folderNames(in: parent) ?? [] {
                    if cancel.isSet || looks > gapLooks { break }
                    looks += 1
                    let key = parent.isEmpty ? other : parent + "/" + other
                    if let stamp = probe.stamp(at: key) { byInode[stamp.inode, default: []].append((key, stamp.birth)) }
                }
                listed[parent] = byInode
            }
            let candidates = (listed[parent]?[inode] ?? []).filter {
                $0.key != row.key && ($0.key as NSString).lastPathComponent != name
                    && sameBirth(kept: row.birth, keptAt: row.offset, read: $0.birth)
            }
            guard candidates.count == 1 else { continue }
            found.append((inode, row.key, candidates[0].key))
            renamed.append(row.key)
        }
        return cancel.isSet ? [] : found
    }

    // MARK: Names

    /// A path cut into names once, with its bytes.
    struct Path: Hashable {
        let bytes: [UInt8]
        let names: [ArraySlice<UInt8>]

        init(_ string: String) {
            bytes = Array(string.utf8)
            names = bytes.split(separator: UInt8(ascii: "/"))
        }

        init(bytes: [UInt8]) {
            self.bytes = bytes
            names = bytes.split(separator: UInt8(ascii: "/"))
        }

        var string: String { String(decoding: bytes, as: UTF8.self) }

        static func == (a: Path, b: Path) -> Bool { a.bytes == b.bytes }
        func hash(into hasher: inout Hasher) { hasher.combine(bytes) }
    }

    /// Names compared as FAT and exFAT compare them (`FolderSettingsStore.isAtOrInside(_:sameNamesAs:)`):
    /// bytes, else ASCII without case, else Foundation's comparison, remembered per pair.
    final class Names {
        private var memo: [[UInt8]: [[UInt8]: Bool]] = [:]

        func same(_ a: ArraySlice<UInt8>, _ b: ArraySlice<UInt8>) -> Bool {
            if a.elementsEqual(b) { return true }
            // ASCII names: Foundation's answer, without Foundation (most names on a stick).
            if a.allSatisfy({ $0 < 0x80 }) && b.allSatisfy({ $0 < 0x80 }) {
                return a.count == b.count && zip(a, b).allSatisfy { Self.lower($0) == Self.lower($1) }
            }
            let left = Array(a)
            let right = Array(b)
            if let known = memo[left]?[right] { return known }
            let answer = String(decoding: left, as: UTF8.self).compare(
                String(decoding: right, as: UTF8.self), options: .caseInsensitive) == .orderedSame
            memo[left, default: [:]][right] = answer
            return answer
        }

        private static func lower(_ byte: UInt8) -> UInt8 {
            (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
        }

        /// `p` is `c` or below it, names compared as the volume compares them.
        func inside(_ p: Path, _ c: Path) -> Bool {
            guard !c.names.isEmpty, p.names.count >= c.names.count else { return false }
            // The deepest name first: it tells most paths apart at once.
            var index = c.names.count - 1
            while index >= 0 {
                if !same(p.names[index], c.names[index]) { return false }
                index -= 1
            }
            return true
        }

        func strictlyInside(_ p: Path, _ c: Path) -> Bool { p.names.count > c.names.count && inside(p, c) }
    }

    /// `k`, followed by the names of `p` beyond the number of names in `c`, in `p`'s bytes.
    static func rebase(_ p: Path, _ c: Path, _ k: Path) -> Path {
        var bytes = k.bytes
        for name in p.names.dropFirst(c.names.count) {
            if !bytes.isEmpty { bytes.append(UInt8(ascii: "/")) }
            bytes.append(contentsOf: name)
        }
        return Path(bytes: bytes)
    }

    // MARK: Step 1: relevance

    /// Each fileID's event paths, distinct by bytes, the highest event id first.
    static func eventPaths(_ entries: [FolderEvent]) -> [UInt64: [Path]] {
        var latest: [UInt64: [Path: UInt64]] = [:]
        for entry in entries {
            let path = Path(entry.path)
            latest[entry.fileID, default: [:]][path] = max(latest[entry.fileID]?[path] ?? 0, entry.id)
        }
        return latest.mapValues { paths in
            paths.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.bytes.lexicographicallyPrecedes($1.key.bytes) }
                .map(\.key)
        }
    }

    /// `relevance` of a burst's entries for rows at these keys: whether a plan has anything to
    /// look at. None: no flush of the windows and no write.
    static func relevance(entries: [FolderEvent], keys: [String]) -> Set<UInt64> {
        relevance(paths: eventPaths(entries), keys: keys, names: Names())
    }

    /// The fileIDs whose events can concern a row (strings only, no disk): those with a path
    /// holding a row's key, or a position rebased from one through another fileID's paths. In
    /// parren (Photos renamed Pictures, then 2024 renamed 2025) with only 2024's row at
    /// r/Photos/2024, 2024's own paths hold its rebase r/Pictures/2024, not the key.
    static func relevance(paths byFile: [UInt64: [Path]], keys: [String], names: Names) -> Set<UInt64> {
        var positions = Set(keys.map(Path.init))
        var queue = Array(positions)
        var relevant = Set<UInt64>()
        let files = byFile.keys.sorted()
        while let position = queue.popLast() {
            for file in files {
                let paths = byFile[file] ?? []
                for e in paths where names.inside(position, e) {
                    relevant.insert(file)
                    for other in paths where other != e {
                        let moved = rebase(position, e, other)
                        guard positions.insert(moved).inserted else { continue }
                        if positions.count > positionCap { return Set(files) }
                        queue.append(moved)
                    }
                }
            }
        }
        return relevant
    }

    // MARK: The plan

    /// Plans the moves of `rows` (each with a stamp) after the renames of `entries`, and of the
    /// rows gone folders left (`gone`, step 6). `occupants(key)` gives the rows stored at a key
    /// (the read-only connection). `removed` and `made`: the buffer's, as `entries`. Throws
    /// `Cancelled` when `cancel` is set: nothing is written then.
    static func plan(
        entries: [FolderEvent], rows: [FeedRow], gone: [GoneRow] = [],
        removed: [(fileID: UInt64, id: UInt64, arrival: Double)] = [], made: [FolderEvent] = [], probe: any FeedProbe,
        cancel: CancelFlag, occupants: (String) throws -> [FeedOccupant]
    ) throws -> FeedPlanResult {
        var result = FeedPlanResult()
        let names = Names()
        let byFile = eventPaths(entries)
        let relevant = relevance(paths: byFile, keys: rows.map(\.key) + gone.map(\.key), names: names)
        result.relevant = relevant.count
        guard !relevant.isEmpty else { return result }

        func check() throws { if cancel.isSet { throw Cancelled() } }
        var stamps: [Path: FeedStamp?] = [:]
        func stamp(_ path: Path) throws -> FeedStamp? {
            if let known = stamps[path] { return known }
            try check()
            let found = probe.stamp(at: path.string)
            stamps[path] = found
            return found
        }
        func stands(_ path: Path, _ file: UInt64) throws -> Bool { try stamp(path)?.inode == file }
        func proves(_ path: Path, _ row: FeedRow) throws -> Bool {
            guard let found = try stamp(path) else { return false }
            return Int64(bitPattern: found.inode) == row.mark && sameBirth(kept: row.birth, keptAt: row.offset, read: found.birth)
        }
        var keys: [Path: Path] = [:]
        // Many folders of one parent are spelled in one plan: each parent read once.
        let listings = ListingMemo()
        func keyPath(_ path: Path) throws -> Path {
            if let known = keys[path] { return known }
            try check()
            let key = Path(probe.keyPath(path.string, memo: listings))
            keys[path] = key
            return key
        }

        // Step 3: places, by the inode alone (every row move below is proven by the stamp).
        let files = relevant.sorted()
        var place: [UInt64: Path] = [:]
        for file in files {
            for e in byFile[file] ?? [] where try stands(e, file) {
                place[file] = e
                break
            }
        }
        var found = true
        while found {
            found = false
            for file in files where place[file] == nil {
                search: for e in byFile[file] ?? [] {
                    for other in files where other != file {
                        guard let there = place[other] else { continue }
                        for c in byFile[other] ?? [] where names.strictlyInside(e, c) {
                            let p = rebase(e, c, there)
                            if try stands(p, file) {
                                place[file] = p
                                found = true
                                break search
                            }
                        }
                    }
                }
            }
        }
        var key: [UInt64: Path] = [:]
        for file in files {
            guard let p = place[file] else { continue }
            let k = try keyPath(p)
            if try stands(k, file) { key[file] = k }
        }
        // Movers: a key outside any Trash (a folder put in a Trash is left to the windows'
        // rules, its rows kept for Put Back), and event paths other than it.
        var movers: [(file: UInt64, key: Path, candidates: [Path])] = []
        for file in files {
            guard let k = key[file], !FolderPath.isInTrash(k.string) else { continue }
            let candidates = (byFile[file] ?? []).filter { $0.bytes != k.bytes }
            if !candidates.isEmpty { movers.append((file, k, candidates)) }
        }
        result.movers = movers.count
        let moverFiles = Set(movers.map(\.file))

        // Step 4: the target of each row whose key is relevant.
        var planned: [FeedMove] = []
        for row in rows {
            let k = Path(row.key)
            // A window told of a folder above moving carries the rows below to its new path under
            // their old names: to keys no folder may ever have had, when a folder between was
            // renamed too (renparren with a window inside). Undone through that move, they are
            // searched from where they were.
            let undone = movers.flatMap { mover in
                names.strictlyInside(k, mover.key) ? mover.candidates.map { rebase(k, mover.key, $0) } : []
            }
            let through = !undone.isEmpty || movers.contains { mover in mover.candidates.contains { names.inside(k, $0) } }
            guard through else { continue }
            // In place: the stamp stands at the key, spelled as listed. A volume that finds "P"
            // at "p" proves a key a case-only rename left behind; that row is respelled.
            if try proves(k, row), try keyPath(k).bytes == k.bytes { continue }
            var visited: Set<Path> = [k]
            var frontier = [k]
            var targets: Set<Path> = []
            for u in undone where visited.insert(u).inserted {
                if try proves(u, row) {
                    let d = try keyPath(u)
                    if try proves(d, row), d.bytes != k.bytes { targets.insert(d) }
                } else {
                    frontier.append(u)
                }
            }
            var depth = 0
            while !frontier.isEmpty, depth < movers.count {
                depth += 1
                var next: [Path] = []
                for p in frontier {
                    for mover in movers {
                        for c in mover.candidates where names.inside(p, c) {
                            let q = rebase(p, c, mover.key)
                            guard visited.insert(q).inserted else { continue }
                            if try proves(q, row) {
                                let d = try keyPath(q)
                                if try proves(d, row), d.bytes != k.bytes { targets.insert(d) }
                            } else {
                                next.append(q)
                            }
                        }
                    }
                }
                frontier = next
            }
            // Exactly one place proven: the row goes there. None, or several: it stays.
            if targets.count == 1, let target = targets.first { planned.append(FeedMove(row: row, to: target.string)) }
        }

        // Step 5: collisions. Rule 1: one row per target, the latest.
        var byTarget: [[UInt8]: FeedMove] = [:]
        for move in planned {
            let target = Array(move.to.utf8)
            if let other = byTarget[target], other.row.updated >= move.row.updated { continue }
            byTarget[target] = move
        }
        var moving = Array(byTarget.values).sorted { $0.to.utf8.lexicographicallyPrecedes($1.to.utf8) }
        var atKey: [String: [FeedOccupant]] = [:]
        var alike: [String: Bool] = [:]
        var replaced: [Int64: FeedOccupant] = [:]
        var changed = true
        while changed {
            changed = false
            replaced = [:]
            let movingIDs = Set(moving.compactMap { move -> Int64? in
                if case .row(let id) = move.row.source { return id }
                return nil
            })
            var staying: Set<[UInt8]> = []
            for move in moving {
                if atKey[move.to] == nil {
                    try check()
                    atKey[move.to] = try occupants(move.to)
                }
                for occupant in atKey[move.to] ?? [] where !movingIDs.contains(occupant.id) {
                    // Rule 2: the folder already has its row there: its mark, and its birth when
                    // both are known. The row of an earlier folder with its inode (FAT gives a
                    // deleted folder's inode to the next one made) is another folder's [code
                    // re-check A].
                    if occupant.mark == move.row.mark,
                        FolderIdentity.birthAllows(
                            occupant.birth, keptAt: occupant.offset, move.row.birth, keptAt: move.row.offset)
                    {
                        staying.insert(Array(move.to.utf8))
                        continue
                    }
                    if let mark = occupant.mark, mark > 0 {
                        // Rule 3: that folder moved, and stands elsewhere; its row is never
                        // destroyed. A mover with that inode and another birth (read where it
                        // stands now, a look the plan made already) is another folder: the row
                        // is an earlier folder's [code re-check A].
                        if moverFiles.contains(UInt64(mark)),
                            try movers.contains(where: { mover in
                                guard mover.file == UInt64(mark) else { return false }
                                guard let birth = occupant.birth, let found = try stamp(mover.key) else { return true }
                                return sameBirth(kept: birth, keptAt: occupant.offset, read: found.birth)
                            })
                        {
                            staying.insert(Array(move.to.utf8))
                            continue
                        }
                        // Rule 4: the target may be a twin's key.
                        if alike[move.to] == nil {
                            try check()
                            alike[move.to] = probe.isListedAlike(move.to, memo: nil)
                        }
                        if alike[move.to] == true {
                            staying.insert(Array(move.to.utf8))
                            continue
                        }
                    }
                    // Rule 5: no mark, owner unknown, or the mark of no placed folder.
                    replaced[occupant.id] = occupant
                }
            }
            if !staying.isEmpty {
                moving.removeAll { staying.contains(Array($0.to.utf8)) }
                changed = true
            }
        }
        result.moves = moving
        result.replaced = replaced.values.sorted { $0.id < $1.id }

        // Step 6: the rows gone folders left (rule B9: no mark, a birth) below a folder another
        // process renamed, no window told: they go with it, as a window's move carries them
        // (`FolderSettingsStore.movePathKeyedRows`) [final re-check, RC4-3: a tree made again at
        // a gone folder's path, its parent then renamed with no window on it, lost its rows: on
        // exFAT with the build before, 1 of 1, and with check4 on FAT32 and exFAT]. They wait for a
        // folder made again where they stood, which B9 decides when it is read. Only when the
        // rename is the one place the gone folder can have been in: the one rename heard whose
        // old path holds the key, of a folder placed now (a mover, outside any Trash), heard
        // after the bound (the window saw the gone folder there before it); nothing else heard
        // coming to the key or above it since the bound, nor leaving the key but the gone folder
        // itself; nothing standing at the rename's old path now, nor heard made there since; and
        // at the target no row, no other row going there, and nothing heard leaving or coming
        // since the rename. Anything else: the row stays.
        guard !gone.isEmpty, !movers.isEmpty else { return result }
        func same(_ a: Path, _ b: Path) -> Bool { names.inside(a, b) && names.inside(b, a) }
        let renames = FeedBuffer.renames(entries, removed: removed)
        var heard: [UInt64: Double] = [:]
        for entry in entries { heard[entry.id] = entry.arrival }
        var placed: [UInt64: Path] = [:]
        for mover in movers { placed[mover.file] = mover.key }
        let targets = Set(moving.map { Array($0.to.utf8) })
        var carried: [[UInt8]: [GoneMove]] = [:]
        for row in gone {
            try check()
            guard let bound = row.bound, !FolderPath.isInTrash(row.key), replaced[row.id] == nil,
                !targets.contains(Array(row.key.utf8))
            else { continue }
            let k = Path(row.key)
            let holding = renames.filter { rename in rename.old.map { names.strictlyInside(k, $0) } ?? false }
            guard holding.count == 1, let rename = holding.first, let old = rename.old, let key = placed[rename.fileID],
                let at = heard[rename.id], at > bound
            else { continue }
            let unclear = renames.contains { other in
                guard other.id != rename.id else { return false }
                if names.inside(k, other.new), (heard[other.id] ?? .infinity) > bound { return true }
                if let from = other.old, same(from, k), row.inode != Int64(bitPattern: other.fileID) { return true }
                return false
            }
            if unclear { continue }
            if made.contains(where: { $0.id > rename.id && same(Path($0.path), old) }) { continue }
            if try stamp(old) != nil { continue }
            let target = rebase(k, old, key)
            let changed = renames.contains { other in
                other.id > rename.id && other.fileID != rename.fileID
                    && (names.inside(target, other.new) || other.old.map { names.inside(target, $0) } == true)
            }
            if changed { continue }
            carried[Array(target.string.utf8), default: []].append(GoneMove(row: row, to: target.string))
        }
        var goneMoves: [GoneMove] = []
        for (target, moves) in carried where moves.count == 1 && !targets.contains(target) {
            let to = moves[0].to
            if atKey[to] == nil {
                try check()
                atKey[to] = try occupants(to)
            }
            if atKey[to]?.isEmpty == true { goneMoves.append(moves[0]) }
        }
        result.goneMoves = goneMoves.sorted { $0.to.utf8.lexicographicallyPrecedes($1.to.utf8) }
        return result
    }

    // MARK: Gone folders' rows (B9)

    /// Rule B9 with births [follow re-check R2]: the rows gone folders left at keys where a
    /// folder arrived by a rename (the latest entry of its inode since its last removal, carried
    /// by the renames of the folders above it heard since, where `lstat` finds it now) that is not
    /// the gone folder (another inode, or another birth: two folders made in one FAT tick have one
    /// birth [re-check 3, sticks G1]). And the rows gone folders left below such a key, where a
    /// folder stands now that is not theirs and was not heard made where the row stood (`made`):
    /// it came with the folder renamed there [re-check 3, code F2: n/sub took a/sub's row, 3 of
    /// 3]. Not a row that rename carried itself (a window's move took it from below the rename's
    /// old path, `rowWasAt`: the keys each carried row had before, by its key now): what came with
    /// that folder stood where the row stood [final re-check, RC4-3: a tree made again, its parent
    /// then renamed, lost its rows]. Nothing standing there: left. Looked up at the event's
    /// spelling of the key. `lstat` only where the inode's latest entry does not find it.
    static func goneRowsTaken(
        entries: [FolderEvent], removed: [(fileID: UInt64, id: UInt64, arrival: Double)], made: [FolderEvent] = [],
        rowWasAt: [String: [String]] = [:], probe: any FeedProbe, cancel: CancelFlag, goneRow: (String) throws -> GoneRow?,
        goneRowsBelow: (String) throws -> [GoneRow] = { _ in [] }
    ) throws -> [(id: Int64, key: String, birth: Double)] {
        var taken: [(id: Int64, key: String, birth: Double)] = []
        var seen: Set<Int64> = []
        func isGone(_ row: GoneRow, _ found: FeedStamp) -> Bool {
            (row.inode.map { $0 == Int64(bitPattern: found.inode) } ?? true)
                && sameBirth(kept: row.birth, keptAt: row.offset, read: found.birth)
        }
        let names = Names()
        func same(_ a: Path, _ b: Path) -> Bool { names.inside(a, b) && names.inside(b, a) }
        let latest = FeedBuffer.latestRenames(entries, removed: removed)
        let renames = FeedBuffer.renames(entries, removed: removed)
        // The old path of each inode's latest rename, when heard.
        var from: [UInt64: Path] = [:]
        for rename in renames { from[rename.fileID] = rename.old }
        for (file, entry) in latest.sorted(by: { $0.value.id < $1.value.id }) {
            if cancel.isSet { throw Cancelled() }
            // Where it stands: its entry's path, unless renames above it carried it since. Looked
            // at (`lstat`) only where a gone folder's row is [final re-check, RC4-5].
            let place = FeedBuffer.carried(entry.path, of: file, after: entry.id, renames: renames)
            let own = try goneRow(place)
            let below = try goneRowsBelow(place).filter { !seen.contains($0.id) }
            guard own != nil || !below.isEmpty else { continue }
            if cancel.isSet { throw Cancelled() }
            guard let found = probe.stamp(at: place), found.inode == file else { continue }
            if let row = own, !isGone(row, found), seen.insert(row.id).inserted {
                taken.append((row.id, row.key, row.birth))
            }
            let arrival = Path(place)
            for row in below where !seen.contains(row.id) {
                if cancel.isSet { throw Cancelled() }
                let key = Path(row.key)
                let before = (rowWasAt[row.key] ?? []).map(Path.init)
                // Carried by this very rename: a window's move took it from below the old path.
                if let old = from[file] {
                    let was = rebase(key, arrival, old)
                    if before.contains(where: { same(was, $0) }) { continue }
                }
                guard let there = probe.stamp(at: row.key), !isGone(row, there) else { continue }
                // Made where the row stood (its key, or one it had before), inside the folder
                // renamed there, since: made there again.
                if let making = FeedBuffer.latestMaking(of: there.inode, made: made, entries: entries, removed: removed) {
                    let at = Path(making.path)
                    if same(at, key) || before.contains(where: { same(at, $0) }) { continue }
                }
                seen.insert(row.id)
                taken.append((row.id, row.key, row.birth))
            }
        }
        return taken
    }

    // MARK: Early marking (B17)

    /// Rule B17, (a): rows without a mark whose folder stands at their key get its mark and
    /// birth, as B4 would at the folder's first read. Not a row under another spelling (left to
    /// A7), not one at a name listed alike (B14), and not one a rename in the buffer touched
    /// (the replay included): that row may be another folder's. Each parent is read once per
    /// run (`memo`).
    static func earlyMarks(
        unmarked rows: [(id: Int64, path: String)], probe: any FeedProbe, memo: ListingMemo, recent: [FolderEvent],
        cancel: CancelFlag
    ) throws -> [EarlyMark] {
        let names = Names()
        let touched = Set(recent.map { Path($0.path) })
        var marks: [EarlyMark] = []
        for row in rows where !row.path.isEmpty {
            // A folder in a Trash was moved there: a row without a mark at its key was left by
            // another folder (one emptied from the Trash, say).
            if FolderPath.isInTrash(row.path) { continue }
            let k = Path(row.path)
            if touched.contains(where: { names.inside(k, $0) }) { continue }
            if cancel.isSet { throw Cancelled() }
            guard let found = probe.stamp(at: row.path), FolderIdentity.isRealInode(found.inode) else { continue }
            if cancel.isSet { throw Cancelled() }
            guard probe.keyPath(row.path, memo: memo).utf8.elementsEqual(row.path.utf8) else { continue }
            if cancel.isSet { throw Cancelled() }
            guard !probe.isListedAlike(row.path, memo: memo) else { continue }
            marks.append(EarlyMark(
                id: row.id, path: row.path, mark: Int64(found.inode), birth: found.birth, unmarked: true))
        }
        return marks
    }

    /// Rule B17, (b): a marked row without a birth whose folder stands at its key gets that
    /// folder's birth. A row with another birth is left as it is: the folder there now was made
    /// with a freed inode, and is another one (sticks F7).
    static func earlyBirths(
        marked rows: [(id: Int64, path: String, mark: Int64, birth: Double?)], probe: any FeedProbe, cancel: CancelFlag
    ) throws -> [EarlyMark] {
        var marks: [EarlyMark] = []
        for row in rows where !row.path.isEmpty && row.birth == nil {
            if cancel.isSet { throw Cancelled() }
            guard let found = probe.stamp(at: row.path), Int64(bitPattern: found.inode) == row.mark else { continue }
            marks.append(EarlyMark(id: row.id, path: row.path, mark: row.mark, birth: found.birth, unmarked: false))
        }
        return marks
    }
}
