import Darwin
import Foundation
import SQLite3
import Testing
import os

@testable import MacExplorer

/// On a volume whose rows are keyed by path and whose folders are found by their parents'
/// listings (FAT, exFAT), a row remembers the folder it was made for: its inode, in the column
/// `made_for` (schema 5). The row is given to that folder only. Another folder at the same path
/// shows the defaults, and a choice made there replaces the row. A write kept for a folder that
/// was replaced since is not made. Losing settings is allowed here; showing another folder's
/// settings is not.
///
/// The store looks at the folder (`lstat`), so these tests use real scratch folders, known as a
/// window on such a volume would know them: keyed by path, `keyedByListing` true. The scratch
/// volume is APFS, which never gives an inode twice: a folder removed and made again is another
/// folder.
@Suite("A row remembers the folder it was made for")
@MainActor
struct MadeForTests {
    let scratch: Scratch
    /// The scratch folder's volume key and stored path.
    let volume: String
    let rootKey: String

    init() throws {
        scratch = try Scratch()
        let root = try #require(FolderIdentity.resolve(scratch.root))
        volume = root.key.volume
        rootKey = root.key.path
    }

    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    /// The stored path of `relative`.
    private func key(_ relative: String) -> String { rootKey + "/" + relative }

    /// The folder at `relative` as found on a listed volume: the row's mark is compared. Its
    /// inode must be a real one (at most `UInt32.max`), as every folder's is on FAT and exFAT:
    /// an APFS volume whose inodes have passed that would make every folder here one whose
    /// inode identifies nothing, and no mark or refusal could be seen.
    private func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    /// The same, with an inode given: one that identifies nothing, or another folder's.
    private func listed(_ relative: String, inode: UInt64) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        return FolderIdentity(
            key: found.key, url: found.url, inode: inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    /// The folder at `relative` as an identity built without looking knows it (a network share,
    /// the tests of earlier rounds): keyed by path, nothing compared.
    private func unlisted(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false)
    }

    /// The folder at `relative` as found on a listed volume while `realpath` spells it `found`
    /// (the mount session's first lookup was made in that spelling, by any process). Its key is
    /// the listed spelling; a build from before the listed spelling keyed it by the other one.
    private func listed(_ relative: String, foundAs found: String) throws -> FolderIdentity {
        var folder = try listed(relative)
        folder.foundPath = key(found)
        return folder
    }

    /// An identity that names a place and looks at nothing (no folder is needed).
    private func keyed(_ relative: String, on volume: String? = nil) -> FolderIdentity {
        FolderIdentity(
            key: FolderKey(volume: volume ?? self.volume, path: key(relative)), url: scratch.url(relative), inode: 0,
            volumeRootPath: "/", supportsPersistentIDs: false)
    }

    /// Another folder made where `relative` stood: removed and made again. A refusal can only be
    /// seen when both inodes are real ones and differ.
    private func replaced(_ relative: String) throws -> FolderIdentity {
        let old = try listed(relative)
        try FileManager.default.removeItem(at: scratch.url(relative))
        try scratch.makeFolder(relative)
        let new = try listed(relative)
        try #require(new.inode != old.inode)
        return new
    }

    // MARK: The file, read without the store

    private struct Row: Hashable {
        var path: String
        var settings: String
        /// The mark (`made_for`).
        var madeFor: Int64?
        /// Nil for a row keyed by path.
        var inode: Int64? = nil
    }

    /// Raw SQLite on a connection of its own.
    private final class File {
        private var db: OpaquePointer?

        init(_ url: URL) throws {
            guard sqlite3_open(FolderIdentity.fileSystemPath(url), &db) == SQLITE_OK else {
                throw FolderSettingsStoreError.sqlite(code: 1, message: "cannot open")
            }
            sqlite3_busy_timeout(db, 2000)
        }

        isolated deinit { sqlite3_close(db) }

        @discardableResult
        func execute(_ sql: String) -> Int32 { sqlite3_exec(db, sql, nil, nil, nil) }

        /// Every column of every row, as text ("NULL" for a null).
        func table(_ sql: String) throws -> [[String]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw FolderSettingsStoreError.sqlite(
                    code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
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

        func strings(_ sql: String) throws -> [String] { try table(sql).map { $0.first ?? "NULL" } }
    }

    private func file() throws -> File { try File(scratch.databaseURL) }

    /// Every `folder_views` row on the scratch volume, by path.
    private func rows(on volume: String? = nil) throws -> [Row] {
        try file().table(
            """
            SELECT path, settings, made_for, inode FROM folder_views WHERE volume = '\(volume ?? self.volume)'
            ORDER BY path
            """
        ).map { Row(path: $0[0], settings: $0[1], madeFor: Int64($0[2]), inode: Int64($0[3])) }
    }

    /// The marks by path relative to the scratch folder.
    private func marks(on volume: String? = nil) throws -> [String: Int64?] {
        Dictionary(
            uniqueKeysWithValues: try rows(on: volume).map { row in
                (String(row.path.dropFirst(rootKey.count + 1)), row.madeFor)
            })
    }

    /// The stored paths on the scratch volume, as hexadecimal bytes: Strings call a composed and
    /// a decomposed name equal, and rows do not.
    private func storedPaths() throws -> [String] {
        try file().strings("SELECT hex(path) FROM folder_views WHERE volume = '\(volume)' ORDER BY path")
    }

    private func hex(_ path: String) -> String { path.utf8.map { String(format: "%02X", $0) }.joined() }

    /// Everything the file holds, to tell that nothing at all was written.
    private func snapshot() throws -> [[String]] {
        try file().table("SELECT * FROM folder_views ORDER BY id")
    }

    /// A row written behind the store's back: by path, with the mark given (nil: a row from
    /// before schema 5).
    private func insert(
        _ relative: String, _ settings: String, madeFor: Int64?, on volume: String? = nil, updated: Double = 1
    ) throws {
        let code = try file().execute(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
            VALUES ('\(volume ?? self.volume)', NULL, '\(key(relative))', '\(settings)', \(updated),
                \(madeFor.map(String.init) ?? "NULL"))
            """)
        #expect(code == SQLITE_OK)
    }

    private final class Counter {
        var value = 0
    }

    /// How many change notifications the store posts during `body`.
    private func posted(by store: FolderSettingsStore, during body: () throws -> Void) rethrows -> Int {
        let counter = Counter()
        let token = NotificationCenter.default.addObserver(
            forName: FolderSettingsStore.didChangeNotification, object: store, queue: nil
        ) { _ in
            MainActor.assumeIsolated { counter.value += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try body()
        return counter.value
    }

    private let text15 = #"{"textSize":15}"#
    private let thumbnails = #"{"layout":"thumbnails"}"#

    // MARK: The identity

    @Test func madeForIsNilZeroOrTheInode() {
        func identity(inode: UInt64, persistent: Bool, listed: Bool) -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: "V", path: "a"), url: URL(fileURLWithPath: "/nowhere/a", isDirectory: true),
                inode: inode, volumeRootPath: "/nowhere", supportsPersistentIDs: persistent, keyedByListing: listed)
        }
        // Nil: nothing is compared. Where inodes last the row is keyed by the inode itself, and
        // an identity built without looking proves nothing about the folder.
        #expect(identity(inode: 77, persistent: true, listed: false).madeFor == nil)
        #expect(identity(inode: 77, persistent: true, listed: true).madeFor == nil)
        #expect(identity(inode: 77, persistent: false, listed: false).madeFor == nil)
        #expect(identity(inode: 0, persistent: false, listed: false).madeFor == nil)
        // A real inode: 1 to 4,294,967,295.
        #expect(identity(inode: 1, persistent: false, listed: true).madeFor == 1)
        #expect(identity(inode: 77, persistent: false, listed: true).madeFor == 77)
        #expect(identity(inode: UInt64(UInt32.max), persistent: false, listed: true).madeFor == Int64(UInt32.max))
        // Any other inode identifies nothing.
        #expect(identity(inode: 0, persistent: false, listed: true).madeFor == 0)
        #expect(identity(inode: UInt64(UInt32.max) + 1, persistent: false, listed: true).madeFor == 0)
        #expect(identity(inode: UInt64.max, persistent: false, listed: true).madeFor == 0)
        // The memberwise identity of earlier rounds is one built without looking.
        let plain = FolderIdentity(
            key: FolderKey(volume: "V", path: "a"), url: URL(fileURLWithPath: "/nowhere/a", isDirectory: true),
            inode: 77, volumeRootPath: "/nowhere", supportsPersistentIDs: false)
        #expect(!plain.keyedByListing && plain.madeFor == nil)
    }

    @Test func standingTellsItselfAnotherAndNothing() throws {
        try scratch.makeFolder("t/X")
        let old = try listed("t/X")
        #expect(old.standing == .itself)

        let new = try replaced("t/X")
        #expect(old.standing == .another)
        #expect(new.standing == .itself)
        // An inode that identifies nothing is never compared: a folder whose inode identifies
        // nothing too will do there. A folder with a real inode there is another one (B16a).
        #expect(try listed("t/X", inode: 0).standing == .another)
        #expect(try listed("t/X", inode: UInt64(UInt32.max) + 1).standing == .another)
        let place = new.path
        FolderIdentity.inodesForTesting.withLock { $0[place] = UInt64.max - 4 }
        #expect(try listed("t/X", inode: 0).standing == .itself)
        #expect(try listed("t/X", inode: UInt64(UInt32.max) + 1).standing == .itself)
        FolderIdentity.inodesForTesting.withLock { $0[place] = nil }

        // Nothing there, a file there, a link to a folder there: nothing stands at the path.
        try scratch.makeFolder("t/Elsewhere")
        let nameless = try listed("t/X", inode: 0)
        try FileManager.default.removeItem(at: scratch.url("t/X"))
        #expect(new.standing == .nothing)
        #expect(nameless.standing == .nothing)
        try scratch.makeFile("t/X", bytes: 1)
        #expect(new.standing == .nothing)
        #expect(nameless.standing == .nothing)
        try FileManager.default.removeItem(at: scratch.root.appendingPathComponent("t/X"))
        #expect(symlink(scratch.url("t/Elsewhere").path, new.path) == 0)
        #expect(new.standing == .nothing)
        #expect(nameless.standing == .nothing)
    }

    // MARK: Reading (B2 to B5, B11)

    @Test func rowIsGivenToItsInode() throws {
        try scratch.makeFolder("t/X")
        let x = try listed("t/X")
        do {
            let store = try openStore()
            store.update(x) { $0.textSize = 15 }
            #expect(store.overrides(for: x).textSize == 15)
            store.close()
        }
        // The row holds the folder's inode as its mark and stays keyed by path.
        #expect(try rows() == [Row(path: key("t/X"), settings: text15, madeFor: Int64(x.inode))])
        let store = try openStore()
        #expect(store.overrides(for: try listed("t/X")).textSize == 15)
        #expect(try rows() == [Row(path: key("t/X"), settings: text15, madeFor: Int64(x.inode))])
    }

    @Test func rowIsNotGivenToAnotherInode() throws {
        try scratch.makeFolder("t/X")
        let old = try listed("t/X")
        do {
            let store = try openStore()
            store.update(old) { $0.textSize = 15 }
            store.close()
        }
        let new = try replaced("t/X")
        let before = try snapshot()
        let store = try openStore()
        #expect(store.overrides(for: new).isEmpty)
        #expect(store.settings(for: new) == .defaults)
        #expect(store.overrides(for: new).isEmpty)  // the refusal, read again
        // The row is left as it was: it is still its own folder's.
        #expect(try snapshot() == before)
        #expect(try rows() == [Row(path: key("t/X"), settings: text15, madeFor: Int64(old.inode))])
    }

    @Test func unmarkedRowIsGivenAndMarkedWhenTheFolderStands() throws {
        try scratch.makeFolder("t/X")
        let x = try listed("t/X")
        let store = try openStore()
        try insert("t/X", text15, madeFor: nil)  // a row from before
        #expect(store.overrides(for: x).textSize == 15)
        #expect(try rows() == [Row(path: key("t/X"), settings: text15, madeFor: Int64(x.inode))])
        // From then on it is that folder's alone.
        let new = try replaced("t/X")
        #expect(store.overrides(for: new).isEmpty)
        store.close()
        #expect(try openStore().overrides(for: new).isEmpty)
    }

    /// A window still showing a folder that is gone reads by path, as before, and can never
    /// make the row its own: another folder may stand there now.
    @Test(arguments: [false, true])
    func unmarkedRowReadThroughAGoneIdentityIsGivenAndNotMarked(anotherStandsThere: Bool) throws {
        try scratch.makeFolder("t/X")
        let gone = try listed("t/X")
        let store = try openStore()
        try insert("t/X", text15, madeFor: nil)
        try FileManager.default.removeItem(at: scratch.url("t/X"))
        if anotherStandsThere { try scratch.makeFolder("t/X") }
        #expect(store.overrides(for: gone).textSize == 15)
        #expect(try rows() == [Row(path: key("t/X"), settings: text15, madeFor: nil)])
    }

    @Test(arguments: [0, UInt64(UInt32.max) + 1])
    func inodeThatIdentifiesNothingIsGivenOnlyAnUnmarkedRowAndMarksNothing(inode: UInt64) throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/Y")
        let x = try listed("t/X", inode: inode)
        let y = try listed("t/Y", inode: inode)
        // Folders whose inodes identify nothing stand at their paths (exFAT folders without a
        // cluster): a folder with a real inode there would be another one (B16a).
        let (xPlace, yPlace) = (x.path, y.path)
        FolderIdentity.inodesForTesting.withLock { $0[xPlace] = UInt64.max - 6 }
        defer {
            FolderIdentity.inodesForTesting.withLock {
                $0[xPlace] = nil
                $0[yPlace] = nil
            }
        }
        let store = try openStore()
        // An unmarked row: given by path, and it stays unmarked, also once the folder chose.
        try insert("t/X", text15, madeFor: nil)
        #expect(store.overrides(for: x).textSize == 15)
        #expect(try marks() == ["t/X": nil])
        store.update(x) { $0.layout = .thumbnails }
        #expect(
            try rows() == [Row(path: key("t/X"), settings: #"{"layout":"thumbnails","textSize":15}"#, madeFor: nil)])
        store.set(FolderViewOverrides(), for: x)
        #expect(try rows().isEmpty)

        // A marked row is some folder's, and this one cannot show that it is that folder. It
        // stands where that folder stood.
        let real = try listed("t/Y")
        store.update(real) { $0.sortKey = .size }
        #expect(try marks() == ["t/Y": Int64(real.inode)])
        FolderIdentity.inodesForTesting.withLock { $0[yPlace] = UInt64.max - 7 }
        #expect(store.overrides(for: y).isEmpty)
        // Restore to Defaults there leaves the row; a choice replaces it, without a mark.
        store.set(FolderViewOverrides(), for: y)
        #expect(try marks() == ["t/Y": Int64(real.inode)])
        store.update(y) { $0.textSize = 12 }
        #expect(try rows() == [Row(path: key("t/Y"), settings: #"{"textSize":12}"#, madeFor: nil)])
    }

    /// Network shares and every identity built without looking: as in schema 4.
    @Test func identityBuiltWithoutLookingIsGivenAndKeepsTheMark() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/Z")
        let old = try listed("t/X")
        let store = try openStore()
        store.update(old) { $0.textSize = 15 }
        _ = try replaced("t/X")  // the mark names a folder that is gone
        let blind = try unlisted("t/X")
        #expect(blind.inode != old.inode)
        #expect(store.overrides(for: blind).textSize == 15)
        store.update(blind) { $0.layout = .thumbnails }
        #expect(
            try rows() == [
                Row(path: key("t/X"), settings: #"{"layout":"thumbnails","textSize":15}"#, madeFor: Int64(old.inode))
            ])
        // A row it makes has no mark, whatever its inode; reading it records none.
        store.update(try unlisted("t/Z")) { $0.sortKey = .kind }
        store.discardCache()
        #expect(store.overrides(for: try unlisted("t/Z")).sortKey == .kind)
        #expect(try marks() == ["t/X": Int64(old.inode), "t/Z": nil])
        // Restore to Defaults removes the row at its path, as before.
        store.set(FolderViewOverrides(), for: blind)
        #expect(try marks() == ["t/Z": nil])
    }

    /// Where inodes last (APFS, HFS+) the row is the inode's: no mark, ever.
    @Test func inodeKeyedRowsNeverGetAMark() throws {
        try scratch.makeFolder("t/X/c")
        let store = try openStore()
        store.update(try scratch.identity("t/X")) { $0.textSize = 15 }
        store.update(try scratch.identity("t/X/c")) { $0.layout = .thumbnails }
        try scratch.move("t/X", to: "t/Y")
        store.discardCache()
        #expect(store.overrides(for: try scratch.identity("t/Y")).textSize == 15)
        #expect(store.overrides(for: try scratch.identity("t/Y/c")).layout == .thumbnails)
        store.update(try scratch.identity("t/Y")) { $0.sortKey = .size }
        let stored = try rows()
        #expect(stored.count == 2)
        #expect(stored.allSatisfy { $0.madeFor == nil && $0.inode != nil })
    }

    @Test func cacheDoesNotServeAnotherInode() throws {
        try scratch.makeFolder("t/X")
        let old = try listed("t/X")
        let store = try openStore()
        store.update(old) { $0.textSize = 15 }
        #expect(store.overrides(for: old).textSize == 15)  // cached for the folder that chose
        // Same key, same store, nothing discarded: the folder made there is not served it.
        let new = try replaced("t/X")
        #expect(store.overrides(for: new).isEmpty)
        #expect(store.settings(for: new) == .defaults)
        // Nor is the refusal served to an identity of the row's own folder.
        #expect(store.overrides(for: old).textSize == 15)
        #expect(store.overrides(for: new).isEmpty)
    }

    // MARK: Writing (B6, B7)

    @Test func choiceInARefusedFolderReplacesRowAndMark() throws {
        try scratch.makeFolder("t/X")
        let old = try listed("t/X")
        let store = try openStore()
        store.update(old) { $0.textSize = 15 }
        let new = try replaced("t/X")
        #expect(store.overrides(for: new).isEmpty)
        store.update(new) { $0.layout = .thumbnails }
        // Nothing of the earlier folder's row is left: not its options, not its mark.
        #expect(try rows() == [Row(path: key("t/X"), settings: thumbnails, madeFor: Int64(new.inode))])
        #expect(store.overrides(for: new).layout == .thumbnails)
        #expect(store.overrides(for: new).textSize == nil)
        store.close()
        let relaunched = try openStore()
        #expect(relaunched.overrides(for: new).layout == .thumbnails)
        #expect(relaunched.overrides(for: old).isEmpty)
    }

    @Test func restoreInARefusedFolderLeavesTheRow() throws {
        try scratch.makeFolder("t/X")
        let old = try listed("t/X")
        let store = try openStore()
        store.update(old) { $0.textSize = 15 }
        let new = try replaced("t/X")
        let before = try snapshot()
        store.set(FolderViewOverrides(), for: new)
        #expect(try snapshot() == before)
        #expect(store.overrides(for: new).isEmpty)
    }

    /// Restore to Defaults removes the folder's own row, and a row without a mark.
    @Test func restoreRemovesTheFoldersOwnRowAndAnUnmarkedOne() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/Y")
        try scratch.makeFolder("t/.Trash")
        let x = try listed("t/X")
        let y = try listed("t/Y")
        let store = try openStore()
        store.update(x) { $0.textSize = 15 }
        try insert("t/Y", text15, madeFor: nil)
        #expect(try marks() == ["t/X": Int64(x.inode), "t/Y": nil])
        store.set(FolderViewOverrides(), for: x)
        // In a Trash meanwhile (nothing stands at its path): the row without a mark still goes.
        try scratch.move("t/Y", to: "t/.Trash/Y")
        store.set(FolderViewOverrides(), for: y)
        #expect(try rows().isEmpty)
    }

    /// An undo, a redo, a window size settling or a late click, kept for a folder that was
    /// replaced since: the folder standing there now keeps its row, or its lack of one.
    @Test func writeThroughAnIdentityWhoseFolderWasReplacedChangesNothing() throws {
        try scratch.makeFolder("t/X")
        let old = try listed("t/X")
        let store = try openStore()
        let new = try replaced("t/X")
        var sized = FolderViewOverrides()
        sized.windowWidth = 900

        // No row at the path: none is made.
        var count = posted(by: store) {
            store.update(old) { $0.textSize = 15 }
            store.set(sized, for: old)
            store.set(FolderViewOverrides(), for: old)
        }
        #expect(count == 0)
        #expect(try rows().isEmpty)
        #expect(store.overrides(for: old).isEmpty)  // not kept for the session either
        #expect(store.overrides(for: new).isEmpty)

        // The new folder's row: not changed, not removed.
        store.update(new) { $0.layout = .thumbnails }
        let before = try snapshot()
        count = posted(by: store) {
            store.update(old) { $0.textSize = 15 }
            store.set(sized, for: old)
            store.set(FolderViewOverrides(), for: old)
        }
        #expect(count == 0)
        #expect(try snapshot() == before)
        #expect(try rows() == [Row(path: key("t/X"), settings: thumbnails, madeFor: Int64(new.inode))])
        #expect(store.overrides(for: new).layout == .thumbnails)
        #expect(store.overrides(for: new).textSize == nil)
        #expect(store.overrides(for: old).isEmpty)
    }

    /// A folder in a Trash keeps its choices at its path, by path, as before.
    @Test func writeForAFolderThatIsAwayIsUnmarked() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/.Trash")
        let x = try listed("t/X")
        let store = try openStore()
        try scratch.move("t/X", to: "t/.Trash/X")
        let count = posted(by: store) { store.update(x) { $0.textSize = 15 } }
        #expect(count == 1)
        #expect(try rows() == [Row(path: key("t/X"), settings: text15, madeFor: nil)])
        store.update(x) { $0.layout = .thumbnails }
        #expect(
            try rows() == [Row(path: key("t/X"), settings: #"{"layout":"thumbnails","textSize":15}"#, madeFor: nil)])
        // Put back, and read afresh: given, and its own from then on.
        try scratch.move("t/.Trash/X", to: "t/X")
        store.close()
        let relaunched = try openStore()
        #expect(relaunched.overrides(for: try listed("t/X")).textSize == 15)
        #expect(try marks() == ["t/X": Int64(x.inode)])
    }

    /// The row already made for the folder that is away is changed, and its mark stays.
    @Test func writeForAFolderThatIsAwayKeepsItsOwnMark() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/.Trash")
        let x = try listed("t/X")
        let store = try openStore()
        store.update(x) { $0.textSize = 15 }
        try scratch.move("t/X", to: "t/.Trash/X")
        store.update(x) { $0.layout = .thumbnails }
        #expect(
            try rows() == [
                Row(path: key("t/X"), settings: #"{"layout":"thumbnails","textSize":15}"#, madeFor: Int64(x.inode))
            ])
    }

    @Test func writeForAFolderThatIsAwayLeavesARowMarkedForAnother() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/.Trash")
        let old = try listed("t/X")
        let store = try openStore()
        // The folder goes to a Trash; another is made at its path, chooses, and is removed.
        try scratch.move("t/X", to: "t/.Trash/X")
        try scratch.makeFolder("t/X")
        let new = try listed("t/X")
        try #require(new.inode != old.inode)
        store.update(new) { $0.layout = .thumbnails }
        try FileManager.default.removeItem(at: scratch.url("t/X"))
        #expect(old.standing == .nothing)

        let before = try snapshot()
        let count = posted(by: store) { store.update(old) { $0.textSize = 15 } }
        #expect(count == 0)
        #expect(try snapshot() == before)
        #expect(store.overrides(for: old).isEmpty)  // not kept for the session either
        // Restore to Defaults for the folder that is away leaves it too.
        store.set(FolderViewOverrides(), for: old)
        #expect(try snapshot() == before)
        #expect(try rows() == [Row(path: key("t/X"), settings: thumbnails, madeFor: Int64(new.inode))])
    }

    // MARK: Moves (B8)

    @Test func moveCarriesTheMark() throws {
        try scratch.makeFolder("t/P/c")
        let p = try listed("t/P")
        let c = try listed("t/P/c")
        let store = try openStore()
        store.update(p) { $0.layout = .thumbnails }
        store.update(c) { $0.textSize = 15 }
        try scratch.move("t/P", to: "t/Q")
        let q = try listed("t/Q")
        store.folder(p, movedTo: q)
        #expect(
            try rows() == [
                Row(path: key("t/Q"), settings: thumbnails, madeFor: Int64(p.inode)),
                Row(path: key("t/Q/c"), settings: text15, madeFor: Int64(c.inode)),
            ])
        #expect(store.overrides(for: q).layout == .thumbnails)
        #expect(store.overrides(for: try listed("t/Q/c")).textSize == 15)
        // The guard moved with the rows: another folder at the new place is refused.
        let other = try replaced("t/Q/c")
        #expect(store.overrides(for: other).isEmpty)
    }

    /// What was stored at the new place belonged to a folder that is no longer there: the moved
    /// row replaces it whole, its mark or its lack of one included.
    @Test func movedRowBringsItsMarkToItsNewPlace() throws {
        let store = try openStore()
        try insert("t/P", thumbnails, madeFor: 111, updated: 5)
        try insert("t/P/c", text15, madeFor: nil, updated: 6)
        try insert("t/P/d", text15, madeFor: 444, updated: 7)
        try insert("t/Q", #"{"sortKey":"size"}"#, madeFor: 222)
        try insert("t/Q/c", #"{"sortKey":"kind"}"#, madeFor: 333)
        try insert("t/Pc", #"{"sortKey":"kind"}"#, madeFor: 555)  // a name that begins alike stays
        store.foldersMoved([(keyed("t/P"), keyed("t/Q"))])
        #expect(
            try rows() == [
                Row(path: key("t/Pc"), settings: #"{"sortKey":"kind"}"#, madeFor: 555),
                Row(path: key("t/Q"), settings: thumbnails, madeFor: 111),
                Row(path: key("t/Q/c"), settings: text15, madeFor: nil),
                Row(path: key("t/Q/d"), settings: text15, madeFor: 444),
            ])
        #expect(try file().strings("SELECT updated FROM folder_views ORDER BY path") == ["1.0", "5.0", "6.0", "7.0"])
    }

    /// A folder kept for later (the undo of Restore to Defaults, a window size) and followed
    /// through a move is still the folder a window found: the rule applies to what it writes.
    @Test func folderKeptForLaterStaysUnderTheRuleAfterAMove() throws {
        try scratch.makeFolder("t/P/c")
        let p = try listed("t/P")
        let c = try listed("t/P/c")
        let store = try openStore()
        let mark = store.pathKeyedMoveMark
        try scratch.move("t/P", to: "t/Q")
        store.folder(p, movedTo: try listed("t/Q"))
        let now = try #require(store.folder(c, followedSince: mark))
        #expect(now.key.path == key("t/Q/c"))
        #expect(now.keyedByListing)
        #expect(now.madeFor == Int64(c.inode))
        #expect(now.standing == .itself)
        var value = FolderViewOverrides()
        value.textSize = 15
        store.set(value, for: now)
        #expect(try rows() == [Row(path: key("t/Q/c"), settings: text15, madeFor: Int64(c.inode))])
        // Replaced since: what was kept for it is not written over the new folder's place.
        let other = try replaced("t/Q/c")
        store.set(FolderViewOverrides(), for: now)
        value.layout = .thumbnails
        store.set(value, for: now)
        #expect(try rows() == [Row(path: key("t/Q/c"), settings: text15, madeFor: Int64(c.inode))])
        #expect(store.overrides(for: other).isEmpty)
        // An identity built without looking stays one.
        #expect(store.folder(try unlisted("t/Q/c"), followedSince: mark)?.keyedByListing == false)
        #expect(store.folder(keyed("t/P/c"), followedSince: mark)?.keyedByListing == false)
    }

    // MARK: Folders seen gone (B9)

    @Test func foldersGoneClearsOwnRowOfThatInodeAndAllBelow() throws {
        let store = try openStore()
        try insert("t/X", text15, madeFor: 10)
        try insert("t/X/c", text15, madeFor: 11)
        try insert("t/X/c/d", text15, madeFor: 12)
        try insert("t/X/e", text15, madeFor: nil)
        // Names that begin alike are other folders ("." sorts before "/", "0" just after it).
        try insert("t/Xy", text15, madeFor: 13)
        try insert("t/X.old", text15, madeFor: 14)
        try insert("t/X0", text15, madeFor: 15)
        try insert("t/W", text15, madeFor: 16)
        try insert("t", text15, madeFor: 17)
        // The same paths on another volume.
        try insert("t/X", text15, madeFor: 10, on: "OTHER")
        try insert("t/X/c", text15, madeFor: 11, on: "OTHER")
        let before = try file().strings("SELECT id || settings || updated FROM folder_views ORDER BY id")

        store.foldersGone(on: volume, [(path: key("t/X"), inode: 10)])
        #expect(
            try marks() == [
                "t/X": nil, "t/X/c": nil, "t/X/c/d": nil, "t/X/e": nil, "t/Xy": 13, "t/X.old": 14, "t/X0": 15,
                "t/W": 16, "t": 17,
            ])
        #expect(try marks(on: "OTHER") == ["t/X": 10, "t/X/c": 11])
        // Only marks: no row is moved, changed or removed.
        #expect(try file().strings("SELECT id || settings || updated FROM folder_views ORDER BY id") == before)
    }

    /// The reason for clearing: the folder made again where one was seen deleted takes the
    /// settings, as it always did on these volumes, and the row becomes its own.
    @Test func folderMadeWhereOneWasSeenGoneTakesItsRow() throws {
        try scratch.makeFolder("t/X/c")
        let old = try listed("t/X")
        let oldChild = try listed("t/X/c")
        let store = try openStore()
        store.update(old) { $0.textSize = 15 }
        store.update(oldChild) { $0.layout = .thumbnails }
        let new = try replaced("t/X")
        try scratch.makeFolder("t/X/c")
        let newChild = try listed("t/X/c")
        #expect(store.overrides(for: new).isEmpty)  // unseen: refused, and cached so
        #expect(store.overrides(for: newChild).isEmpty)

        store.foldersGone(on: volume, [(path: old.key.path, inode: old.inode)])
        // Nothing discarded by the test: the store forgot the refusals it had cached.
        #expect(store.overrides(for: new).textSize == 15)
        #expect(store.overrides(for: newChild).layout == .thumbnails)
        #expect(try marks() == ["t/X": Int64(new.inode), "t/X/c": Int64(newChild.inode)])
    }

    @Test func foldersGoneLeavesAnOwnRowOfAnotherInode() throws {
        let store = try openStore()
        try insert("t/X", text15, madeFor: 20)
        try insert("t/X/c", text15, madeFor: 21)
        try insert("t/Y", text15, madeFor: 30)
        // The folder told gone had inode 10: the row at its path is another folder's (one made
        // there since, which chose). The rows below lose their marks all the same.
        store.foldersGone(on: volume, [(path: key("t/X"), inode: 10), (path: key("t/Y"), inode: 31)])
        #expect(try marks() == ["t/X": 20, "t/X/c": nil, "t/Y": 30])
    }

    /// The volume's root (key "") is never told gone.
    @Test func foldersGoneSkipsAnEmptyPath() throws {
        let store = try openStore()
        #expect(
            try file().execute(
                """
                INSERT INTO folder_views(volume, inode, path, settings, updated, made_for) VALUES
                    ('V', NULL, '', '{}', 1, 2), ('V', NULL, 'a', '{}', 1, 3), ('V', NULL, '/a', '{}', 1, 4)
                """) == SQLITE_OK)
        store.foldersGone(on: "V", [(path: "", inode: 2)])
        let left = try file().strings("SELECT made_for FROM folder_views WHERE volume = 'V' ORDER BY id")
        #expect(left == ["2", "3", "4"])
    }

    @Test func foldersGonePostsNothing() throws {
        try scratch.makeFolder("t/X/c")
        let x = try listed("t/X")
        let store = try openStore()
        store.update(x) { $0.textSize = 15 }
        store.update(try listed("t/X/c")) { $0.layout = .thumbnails }
        let count = posted(by: store) {
            store.foldersGone(on: volume, [(path: x.key.path, inode: x.inode)])
            store.foldersGone(on: volume, [(path: x.key.path, inode: x.inode)])  // told twice: nothing left to do
        }
        #expect(count == 0)  // no setting changed
        #expect(try marks() == ["t/X": nil, "t/X/c": nil])
    }

    // MARK: During a batch

    /// Runs `body` while a batch (an Apply to Subfolders with nothing to write) holds the file's
    /// write lock, just before its commit, then lets it end and waits for it.
    private func duringABatch(_ store: FolderSettingsStore, _ body: () throws -> Void) async throws {
        let paused = ProgressCounter()
        let resume = DispatchSemaphore(value: 0)
        store.batchHooks = SettingsBatchWriter.Hooks(beforeCommit: {
            paused.add(1)
            resume.wait()
        })
        let folder = keyed("t")
        let batch = Task { try await store.applyViewOptions(FolderViewOverrides(), to: [], on: folder) }
        let deadline = Date().addingTimeInterval(10)
        while paused.value < 1, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let outcome = Result {
            #expect(paused.value == 1 && store.isWritingBatch)
            try body()
        }
        store.batchHooks = nil
        resume.signal()
        _ = try await batch.value
        await store.waitUntilBatchesEnd()
        try outcome.get()
    }

    @Test func foldersGoneDuringABatchRunsAfterIt() async throws {
        try scratch.makeFolder("t/X/c")
        let x = try listed("t/X")
        let c = try listed("t/X/c")
        let store = try openStore()
        store.update(x) { $0.textSize = 15 }
        store.update(c) { $0.layout = .thumbnails }
        let clock = ContinuousClock()
        try await duringABatch(store) {
            // Seen deleted, then (another folder) seen renamed from that path, in that order.
            let start = clock.now
            store.foldersGone(on: volume, [(path: x.key.path, inode: x.inode)])
            store.foldersMoved([(keyed("t/X"), keyed("t/Y"))])
            #expect(clock.now - start < .seconds(1))  // queued: no wait for the batch's lock
            let meanwhile = try marks()
            #expect(meanwhile == ["t/X": Int64(x.inode), "t/X/c": Int64(c.inode)])
        }
        // In order: the marks were cleared where the rows were, then the rows moved. The other
        // way round nothing would have been cleared.
        #expect(try marks() == ["t/Y": nil, "t/Y/c": nil])
    }

    /// A read during a batch writes nothing (the main thread never waits for the batch's lock):
    /// the mark is recorded by the next read after it.
    @Test func readDuringABatchMarksNothingUntilItEnds() async throws {
        try scratch.makeFolder("t/X")
        let x = try listed("t/X")
        let store = try openStore()
        try insert("t/X", text15, madeFor: nil)
        let clock = ContinuousClock()
        try await duringABatch(store) {
            let start = clock.now
            #expect(store.overrides(for: x).textSize == 15)
            #expect(clock.now - start < .seconds(1))
            let meanwhile = try marks()
            #expect(meanwhile == ["t/X": nil])
        }
        #expect(store.overrides(for: x).textSize == 15)
        #expect(try marks() == ["t/X": Int64(x.inode)])
    }

    /// A choice made during a batch is made again after it, through `set`: for a folder that
    /// was replaced it is not written.
    @Test func changeMadeAgainAfterABatchForAReplacedFolderIsNotWritten() async throws {
        try scratch.makeFolder("t/X")
        let old = try listed("t/X")
        let store = try openStore()
        let new = try replaced("t/X")
        store.update(new) { $0.layout = .thumbnails }
        let before = try snapshot()
        try await duringABatch(store) {
            store.update(old) { $0.textSize = 15 }
            // The folder standing there is not shown what was queued for the other one.
            #expect(store.overrides(for: new).layout == .thumbnails)
            #expect(store.overrides(for: new).textSize == nil)
        }
        #expect(try snapshot() == before)
        #expect(store.overrides(for: new).layout == .thumbnails)
        #expect(store.overrides(for: new).textSize == nil)
        #expect(store.overrides(for: old).isEmpty)
    }

    // MARK: Rows from before, under another spelling (A7)

    // A build from before the listed spelling keyed a folder by the path `realpath` gave: the
    // spelling of the mount session's first lookup, in any case, and composed where the listing
    // is decomposed. A folder with no row at its key is given such a row, moved to its key, when
    // the row's path leads to this very folder now.

    /// Makes the folder with exactly these bytes as its name (Foundation would decompose them).
    private func makeFolderSpelled(_ relative: String) throws {
        let root = try scratch.identity("").path
        try #require(mkdir(root + "/" + relative, 0o755) == 0, "mkdir \(relative): errno \(errno)")
    }

    @Test func rowUnderRealpathsBytesIsMoved() throws {
        try scratch.makeFolder("t/Photos")
        // Listed "Photos", looked up first as "photos" when its row was stored.
        let photos = try listed("t/Photos", foundAs: "t/photos")
        let store = try openStore()
        try insert("t/photos", text15, madeFor: nil, updated: 7)
        let count = posted(by: store) { #expect(store.overrides(for: photos).textSize == 15) }
        #expect(count == 0)  // no setting changed
        // The one row, at the key now, and this folder's own. Nothing else of it changed.
        #expect(try rows() == [Row(path: key("t/Photos"), settings: text15, madeFor: Int64(photos.inode))])
        #expect(try storedPaths() == [hex(key("t/Photos"))])
        #expect(try file().strings("SELECT updated FROM folder_views") == ["7.0"])
        #expect(store.overrides(for: photos).textSize == 15)
        store.close()

        // From then on by its key, however the kernel spells the folder.
        let relaunched = try openStore()
        #expect(relaunched.overrides(for: try listed("t/Photos")).textSize == 15)
        #expect(relaunched.overrides(for: try listed("t/Photos", foundAs: "t/PHOTOS")).textSize == 15)
        // And guarded like any row: another folder made there is refused it.
        let other = try replaced("t/Photos")
        #expect(relaunched.overrides(for: other).isEmpty)
    }

    @Test func rowUnderComposedSpellingIsMoved() throws {
        let composed = "t/P\u{E9}"
        let decomposed = "t/Pe\u{301}"
        try #require(hex(composed) != hex(decomposed))
        try scratch.makeFolder("t")
        try makeFolderSpelled(decomposed)
        // Listed decomposed and found so now: nothing but the key names the row's old place.
        let folder = try listed(decomposed)
        try #require(hex(folder.key.path) == hex(key(decomposed)))
        #expect(folder.foundPath == nil)
        let store = try openStore()
        try insert(composed, text15, madeFor: nil)
        #expect(try storedPaths() == [hex(key(composed))])

        #expect(store.overrides(for: folder).textSize == 15)
        #expect(try storedPaths() == [hex(key(decomposed))])
        #expect(try rows().map(\.madeFor) == [Int64(folder.inode)])
        #expect(try rows().map(\.settings) == [text15])
        store.close()
        #expect(try openStore().overrides(for: try listed(decomposed)).textSize == 15)
    }

    /// The kernel's spelling tried first, then the composed form; the first row that leads to
    /// the folder is moved, and that one alone. Not in section 7.
    @Test func secondLegacyCandidateIsTriedAndOneRowIsMoved() throws {
        try scratch.makeFolder("t")
        for name in ["Pe\u{301}", "Re\u{301}"] { try makeFolderSpelled("t/" + name) }
        let store = try openStore()
        // No row under the kernel's spelling: the composed form is looked for next.
        let p = try listed("t/Pe\u{301}", foundAs: "t/PE\u{301}")
        try insert("t/P\u{E9}", text15, madeFor: nil)
        #expect(store.overrides(for: p).textSize == 15)
        // A row under each: the kernel's spelling wins, the other row stays where it is.
        let r = try listed("t/Re\u{301}", foundAs: "t/RE\u{301}")
        try insert("t/RE\u{301}", thumbnails, madeFor: nil)
        try insert("t/R\u{E9}", text15, madeFor: nil)
        #expect(store.overrides(for: r).layout == .thumbnails)
        #expect(store.overrides(for: r).textSize == nil)
        #expect(
            try storedPaths() == [hex(key("t/Pe\u{301}")), hex(key("t/Re\u{301}")), hex(key("t/R\u{E9}"))])
        #expect(try rows().map(\.madeFor) == [Int64(p.inode), Int64(r.inode), nil])
    }

    /// Twin entries: the name `realpath` gives can be the other entry's. A row there is that
    /// folder's.
    @Test func legacyRowWhosePathLeadsToAnotherFolderIsLeft() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/Y")
        let x = try listed("t/X", foundAs: "t/Y")
        let store = try openStore()
        try insert("t/Y", text15, madeFor: nil)
        let before = try snapshot()
        #expect(store.overrides(for: x).isEmpty)
        #expect(store.settings(for: x) == .defaults)
        #expect(try snapshot() == before)
        // It is still there for the folder its path names.
        #expect(store.overrides(for: try listed("t/Y")).textSize == 15)
    }

    /// A stored path that names no folder now proves nothing: nothing there, a file, or a link
    /// (even one to the folder itself: a link is never followed).
    @Test(arguments: ["nothing", "file", "link"])
    func legacyRowWhosePathDoesNotResolveIsLeft(there: String) throws {
        try scratch.makeFolder("t/X")
        let x = try listed("t/X", foundAs: "t/Old")
        switch there {
        case "file": try scratch.makeFile("t/Old", bytes: 1)
        case "link": try #require(symlink(x.path, try scratch.identity("t").path + "/Old") == 0)
        default: break
        }
        let store = try openStore()
        try insert("t/Old", text15, madeFor: nil)
        let before = try snapshot()
        #expect(store.overrides(for: x).isEmpty)
        #expect(try snapshot() == before)
    }

    /// A row at the key made for another folder is a refusal, not a lack of row: nothing is
    /// looked for elsewhere, and nothing lands on the refused row. Also during a batch, when a
    /// row found elsewhere is given without being moved.
    @Test func noLegacyLookupWhenTheRowWasRefused() async throws {
        try scratch.makeFolder("t/Photos")
        let old = try listed("t/Photos")
        let store = try openStore()
        store.update(old) { $0.layout = .thumbnails }
        var new = try replaced("t/Photos")
        new.foundPath = key("t/photos")
        try insert("t/photos", text15, madeFor: nil)
        let before = try snapshot()
        let refused = new
        try await duringABatch(store) { #expect(store.overrides(for: refused).isEmpty) }
        #expect(store.overrides(for: new).isEmpty)
        #expect(try snapshot() == before)

        // With no row at the key, that same row is the folder's.
        #expect(try file().execute("DELETE FROM folder_views WHERE made_for = \(old.inode)") == SQLITE_OK)
        store.discardCache()
        #expect(store.overrides(for: new).textSize == 15)
        #expect(try rows() == [Row(path: key("t/Photos"), settings: text15, madeFor: Int64(new.inode))])
    }

    /// The mark rule holds for a row found under another spelling too. Not in section 7.
    @Test func legacyRowMarkedForAnotherFolderIsLeftAndItsOwnIsMoved() throws {
        try scratch.makeFolder("t/Photos")
        try scratch.makeFolder("t/Music")
        let photos = try listed("t/Photos", foundAs: "t/photos")
        let music = try listed("t/Music", foundAs: "t/music")
        let store = try openStore()
        try insert("t/photos", text15, madeFor: Int64(music.inode))
        try insert("t/music", thumbnails, madeFor: Int64(music.inode))
        let before = try snapshot()
        #expect(store.overrides(for: photos).isEmpty)
        #expect(try snapshot() == before)
        #expect(store.overrides(for: music).layout == .thumbnails)
        #expect(
            try rows() == [
                Row(path: key("t/Music"), settings: thumbnails, madeFor: Int64(music.inode)),
                Row(path: key("t/photos"), settings: text15, madeFor: Int64(music.inode)),
            ])
    }

    /// A window still showing a folder that was replaced, or is away, reads through an identity
    /// that proves nothing about what the stored path leads to now. Not in section 7.
    @Test func legacyRowIsNotGivenThroughAnIdentityWhoseFolderIsNotThere() throws {
        try scratch.makeFolder("t/Photos")
        let old = try listed("t/Photos", foundAs: "t/photos")
        let store = try openStore()
        try insert("t/photos", text15, madeFor: nil)
        let before = try snapshot()
        // Away: nothing at either path.
        try FileManager.default.removeItem(at: scratch.url("t/Photos"))
        #expect(store.overrides(for: old).isEmpty)
        #expect(try snapshot() == before)
        // Replaced: both paths lead to the folder made since.
        try scratch.makeFolder("t/Photos")
        var new = try listed("t/Photos")
        try #require(new.inode != old.inode)
        new.foundPath = key("t/photos")
        store.discardCache()
        #expect(store.overrides(for: old).isEmpty)
        #expect(try snapshot() == before)
        // That folder, found there, is the first to open at the row's path: it takes it.
        #expect(store.overrides(for: new).textSize == 15)
        #expect(try rows() == [Row(path: key("t/Photos"), settings: text15, madeFor: Int64(new.inode))])
    }

    /// Network shares and every identity built without looking: nothing is looked for under
    /// another spelling, as before. Not in section 7.
    @Test func identityBuiltWithoutLookingMakesNoLegacyLookup() throws {
        try scratch.makeFolder("t/Photos")
        try makeFolderSpelled("t/Pe\u{301}")
        var photos = try unlisted("t/Photos")
        photos.foundPath = key("t/photos")
        let store = try openStore()
        try insert("t/photos", text15, madeFor: nil)
        try insert("t/P\u{E9}", text15, madeFor: nil)
        let before = try snapshot()
        #expect(store.overrides(for: photos).isEmpty)
        #expect(store.overrides(for: try unlisted("t/Pe\u{301}")).isEmpty)
        #expect(try snapshot() == before)
    }

    /// The volume's root has the empty key and no other spelling. Not in section 7.
    @Test func volumeRootMakesNoLegacyLookup() throws {
        try scratch.makeFolder("t/X")
        let x = try listed("t/X")
        // The scratch folder t/X as a volume's root, and a path that leads to it.
        let root = FolderIdentity(
            key: FolderKey(volume: "ROOT", path: ""), url: x.url, inode: x.inode, volumeRootPath: x.path,
            supportsPersistentIDs: false, keyedByListing: true, foundPath: ".")
        #expect(FolderAncestry.stamp(at: root.absolutePath(forRelative: "."))?.inode == x.inode)
        let store = try openStore()
        #expect(
            try file().execute(
                "INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES ('ROOT', NULL, '.', '\(text15)', 1)")
                == SQLITE_OK)
        #expect(store.overrides(for: root).isEmpty)
        #expect(try file().table("SELECT path, made_for FROM folder_views WHERE volume = 'ROOT'") == [[".", "NULL"]])
    }

    /// During a batch the row is given and left where it is (the main thread never waits for
    /// the batch's lock): the next read after it moves it. Not in section 7.
    @Test func legacyRowReadDuringABatchIsMovedAfterIt() async throws {
        try scratch.makeFolder("t/Photos")
        let photos = try listed("t/Photos", foundAs: "t/photos")
        let store = try openStore()
        try insert("t/photos", text15, madeFor: nil)
        let clock = ContinuousClock()
        try await duringABatch(store) {
            let start = clock.now
            #expect(store.overrides(for: photos).textSize == 15)
            #expect(clock.now - start < .seconds(1))
            let meanwhile = try rows()
            #expect(meanwhile == [Row(path: key("t/photos"), settings: text15, madeFor: nil)])
        }
        #expect(store.overrides(for: photos).textSize == 15)
        #expect(try rows() == [Row(path: key("t/Photos"), settings: text15, madeFor: Int64(photos.inode))])
    }

    // MARK: Statements and schema

    @Test func legacyLookupsUseThePathIndex() throws {
        let store = try openStore()
        defer { store.close() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = FolderSettingsStore.legacyRowQuery
        #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &statement, nil) == SQLITE_OK, "\(sql)")
        var plan: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            plan.append(String(cString: sqlite3_column_text(statement, 3)))
        }
        sqlite3_finalize(statement)
        // One lookup on the index of the rows keyed by path, at most twice per folder without a
        // row: a row version 1 wrote with an inode is not looked for under another spelling.
        #expect(plan == ["SEARCH folder_views USING INDEX folder_views_path_only (volume=? AND path=?)"], "\(plan)")
    }

    @Test func goneAndMoveStatementsUseThePathIndex() throws {
        let store = try openStore()
        defer { store.close() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        let statements = [
            (FolderSettingsStore.goneOwnRowStatement, "folder_views_path_only (volume=? AND path=?)"),
            (FolderSettingsStore.goneRowsBelowStatement, "folder_views_path_only (volume=? AND path>? AND path<?)"),
            (FolderSettingsStore.movedOwnRowQuery, "folder_views_path_only (volume=? AND path=?)"),
            (FolderSettingsStore.movedRowsBelowQuery, "folder_views_path_only (volume=? AND path>? AND path<?)"),
        ]
        for (sql, lookup) in statements {
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &statement, nil) == SQLITE_OK, "\(sql)")
            var plan: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                plan.append(String(cString: sqlite3_column_text(statement, 3)))
            }
            sqlite3_finalize(statement)
            // One lookup on the index of the rows keyed by path. Never the volume's every row
            // (`folder_views_place (volume=?)`: 11 to 12 ms per moved or deleted folder with
            // 200,000 rows on the volume, on the main thread).
            #expect(plan == ["SEARCH folder_views USING INDEX " + lookup], "\(sql): \(plan)")
            #expect(!plan.contains { $0.contains("folder_views_place") || $0.hasPrefix("SCAN") }, "\(sql): \(plan)")
        }
    }

    /// A row version 1 wrote with an inode, on a volume keyed by path: found by path whatever
    /// that inode, as before. Made path-only at that read, it is marked for the folder that
    /// read it, if that folder is a listed one and stands there.
    @Test func versionOneRowIsMarkedWhenMadePathOnly() throws {
        for name in ["Card", "Gone", "Blind"] { try scratch.makeFolder(name) }
        let card = try listed("Card")
        let gone = try listed("Gone")
        let blind = try unlisted("Blind")
        do {
            let file = try file()
            let sql = """
                CREATE TABLE folder_settings(volume TEXT NOT NULL, path TEXT NOT NULL, settings TEXT NOT NULL,
                    inode INTEGER, updated REAL NOT NULL, PRIMARY KEY (volume, path)) WITHOUT ROWID;
                INSERT INTO folder_settings VALUES ('\(volume)', '\(key("Card"))', '\(thumbnails)', 3, 1);
                INSERT INTO folder_settings VALUES ('\(volume)', '\(key("Gone"))', '\(thumbnails)', 4, 1);
                INSERT INTO folder_settings VALUES ('\(volume)', '\(key("Blind"))', '\(thumbnails)', 5, 1);
                PRAGMA user_version = 1;
                """
            #expect(file.execute(sql) == SQLITE_OK)
        }
        try FileManager.default.removeItem(at: scratch.url("Gone"))

        let store = try openStore()
        #expect(try rows().map(\.inode) == [5, 3, 4])  // as version 1 wrote them
        for folder in [card, gone, blind] { #expect(store.overrides(for: folder).layout == .thumbnails) }
        #expect(
            try rows() == [
                Row(path: key("Blind"), settings: thumbnails, madeFor: nil),
                Row(path: key("Card"), settings: thumbnails, madeFor: Int64(card.inode)),
                Row(path: key("Gone"), settings: thumbnails, madeFor: nil),
            ])
    }

    @Test func migrationToVersion5AddsMadeFor() throws {
        try scratch.makeFolder("A")
        let folder = try scratch.identity("A")
        // A version-4 file, as the build before this change left it.
        do {
            let file = try file()
            let sql = """
                PRAGMA journal_mode=WAL;
                CREATE TABLE folder_views(id INTEGER PRIMARY KEY, volume TEXT NOT NULL, inode INTEGER, path TEXT NOT NULL,
                    settings TEXT NOT NULL, updated REAL NOT NULL, parent INTEGER, name TEXT);
                CREATE UNIQUE INDEX folder_views_folder ON folder_views(volume, inode) WHERE inode IS NOT NULL;
                CREATE UNIQUE INDEX folder_views_path_only ON folder_views(volume, path) WHERE inode IS NULL;
                CREATE INDEX folder_views_path ON folder_views(volume, path);
                CREATE INDEX folder_views_place ON folder_views(volume, parent, name);
                CREATE TABLE view_defaults(scope TEXT PRIMARY KEY CHECK (scope IN ('list', 'thumbnails')),
                    settings TEXT NOT NULL, updated REAL NOT NULL) WITHOUT ROWID;
                INSERT INTO folder_views(volume, inode, path, settings, updated, name) VALUES
                    ('\(folder.key.volume)', \(Int64(bitPattern: folder.inode)), '\(folder.key.path)', '\(thumbnails)', 1, 'A');
                INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES
                    ('FAT-UUID', NULL, 'DCIM/100CANON', '\(text15)', 2);
                INSERT INTO view_defaults VALUES ('list', '{"textSize":12}', 1);
                PRAGMA user_version = 4;
                """
            #expect(file.execute(sql) == SQLITE_OK)
        }
        let before = try file().table("SELECT id, volume, inode, path, settings, updated, parent, name FROM folder_views ORDER BY id")

        let store = try openStore()
        let file = try file()
        #expect(try file.strings("PRAGMA user_version") == ["5"])
        #expect(
            try file.table("SELECT name, type, \"notnull\", dflt_value FROM pragma_table_info('folder_views') WHERE cid = 8")
                == [["made_for", "INTEGER", "0", "NULL"]])
        // Every row from before is kept as it was, without a mark; no index is added.
        #expect(try file.table("SELECT id, volume, inode, path, settings, updated, parent, name FROM folder_views ORDER BY id") == before)
        #expect(try file.strings("SELECT made_for FROM folder_views ORDER BY id") == ["NULL", "NULL"])
        #expect(
            try file.strings("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'folder_views' ORDER BY name")
                == ["folder_views_folder", "folder_views_path", "folder_views_path_only", "folder_views_place"])
        #expect(store.settings(for: folder).layout == .thumbnails)
        #expect(store.appDefaults.list.textSize == 12)
        let dcim = FolderIdentity(
            key: FolderKey(volume: "FAT-UUID", path: "DCIM/100CANON"),
            url: URL(fileURLWithPath: "/Volumes/CARD/DCIM/100CANON", isDirectory: true), inode: 9,
            volumeRootPath: "/Volumes/CARD", supportsPersistentIDs: false)
        #expect(store.overrides(for: dcim).textSize == 15)
        store.close()

        // A new file gets the column the same way, and so does a store kept in memory.
        let elsewhere = try Scratch()
        try FolderSettingsStore(databaseURL: elsewhere.databaseURL).close()
        let fresh = try File(elsewhere.databaseURL)
        #expect(try fresh.strings("PRAGMA user_version") == ["5"])
        #expect(try fresh.strings("SELECT name FROM pragma_table_info('folder_views') WHERE cid = 8") == ["made_for"])
        try scratch.makeFolder("t/X")
        let memory = try FolderSettingsStore(databaseURL: nil)
        memory.update(try listed("t/X")) { $0.textSize = 15 }
        #expect(memory.overrides(for: try replaced("t/X")).isEmpty)
    }

    /// The build before this change, run on a file this one has migrated: it does not migrate
    /// (5 is not below 4), and every statement it has names its columns, so each still runs.
    /// It gives rows by path, as it always did. Its upsert keeps the mark it finds, its insert
    /// leaves none, its move (delete, insert) drops it.
    @Test func version4StatementsStillRunOnAVersion5File() throws {
        try scratch.makeFolder("t/X")
        try scratch.makeFolder("t/A")
        let x = try listed("t/X")
        let a = try scratch.identity("t/A")
        do {
            let store = try openStore()
            store.update(x) { $0.textSize = 15 }
            store.update(a) { $0.textSize = 15 }
            store.close()
        }
        let file = try file()
        let v = volume
        let xKey = key("t/X")
        func ok(_ sql: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(file.execute(sql) == SQLITE_OK, "\(sql)", sourceLocation: sourceLocation)
        }
        // `pathOnlyRow` and its bookkeeping.
        #expect(
            try file.table(
                """
                SELECT id, settings, inode IS NULL FROM folder_views WHERE volume = '\(v)' AND path = '\(xKey)'
                ORDER BY inode IS NULL DESC, updated DESC LIMIT 1
                """) == [["1", text15, "1"]])
        ok("UPDATE folder_views SET inode = NULL, parent = NULL WHERE id = 1")
        // `set`, keyed by path: the upsert on a row, then on none; the removal.
        let upsert = """
            INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES ('\(v)', NULL, '%@', '\(thumbnails)', 9)
            ON CONFLICT(volume, path) WHERE inode IS NULL
            DO UPDATE SET settings = excluded.settings, updated = excluded.updated
            """
        ok(upsert.replacingOccurrences(of: "%@", with: xKey))
        ok(upsert.replacingOccurrences(of: "%@", with: key("t/New")))
        #expect(
            try rows().filter { $0.inode == nil } == [
                Row(path: key("t/New"), settings: thumbnails, madeFor: nil),
                Row(path: xKey, settings: thumbnails, madeFor: Int64(x.inode)),
            ])
        ok("DELETE FROM folder_views WHERE volume = '\(v)' AND path = '\(key("t/New"))' AND inode IS NULL")
        // `set`, keyed by inode.
        ok(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name)
            VALUES ('\(v)', \(Int64(bitPattern: a.inode)), '\(a.key.path)', '\(thumbnails)', 9, 7, 'A')
            ON CONFLICT(volume, inode) WHERE inode IS NOT NULL
            DO UPDATE SET path = excluded.path, settings = excluded.settings, updated = excluded.updated,
                parent = excluded.parent, name = excluded.name
            """)
        // `movePathKeyedRows`: read, delete by id, insert at the new path.
        let moved = try file.table(
            """
            SELECT id, path, settings, updated FROM folder_views WHERE volume = '\(v)' AND inode IS NULL
              AND (path = '\(xKey)' OR (path >= '\(xKey)' || '/' AND path < '\(xKey)' || '0'))
            """)
        #expect(moved == [["1", xKey, thumbnails, "9.0"]])
        ok("DELETE FROM folder_views WHERE id = 1")
        ok(upsert.replacingOccurrences(of: "%@", with: key("t/Y")))
        #expect(try rows().filter { $0.inode == nil } == [Row(path: key("t/Y"), settings: thumbnails, madeFor: nil)])
        // Apply to Subfolders and its undo: the insert, the lookups by path.
        ok(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, parent, name)
            VALUES ('\(v)', NULL, '\(key("t/Y/s"))', '\(thumbnails)', 9, NULL, NULL)
            """)
        #expect(
            try file.table(
                """
                SELECT id, inode, path, settings, updated, parent, name FROM folder_views
                WHERE volume = '\(v)' AND path = '\(key("t/Y/s"))' AND inode IS NULL
                """
            ).count == 1)
        ok(
            """
            UPDATE folder_views SET settings = '\(text15)' WHERE volume = '\(v)' AND path = '\(key("t/Y/s"))'
            AND inode IS NULL AND settings = '\(thumbnails)'
            """)
        ok("DELETE FROM folder_views WHERE volume = '\(v)' AND path = '\(key("t/Y/s"))' AND inode IS NULL AND settings = '\(text15)'")
        #expect(try file.strings("PRAGMA user_version") == ["5"])

        // This build, on the file the older one wrote to: the moved row is by path once more.
        try scratch.move("t/X", to: "t/Y")
        let store = try openStore()
        #expect(store.overrides(for: try listed("t/Y")).layout == .thumbnails)
        #expect(store.overrides(for: a).layout == .thumbnails)
        #expect(try rows().filter { $0.inode == nil } == [Row(path: key("t/Y"), settings: thumbnails, madeFor: Int64(x.inode))])
    }
}
