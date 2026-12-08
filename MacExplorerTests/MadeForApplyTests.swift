import Darwin
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import MacExplorer

/// Apply to Subfolders on a volume whose rows are keyed by path and whose folders are found by
/// their parents' listings (FAT, exFAT). The scan records each subfolder's inode, and spells its
/// key as the source's key and the listed names. The rows Apply writes carry that inode as their
/// mark (`made_for`), like the rows the user chose (`MadeForTests`): each is given to that folder
/// only. A row at a subfolder's path marked for another folder is not that subfolder's: a fresh
/// Apply removes it (kept for undo) and writes the subfolder a row of its own; a redo, which
/// looks at no folder, leaves it and skips the subfolder.
///
/// The folders are real scratch folders, known as a window on such a volume would know them:
/// keyed by path, `keyedByListing` true. The scratch volume is APFS, which never gives an inode
/// twice: a folder removed and made again is another folder.
@Suite("Apply to Subfolders marks its rows")
@MainActor
struct MadeForApplyTests {
    let scratch: Scratch
    let home: String
    /// The scratch folder's volume key and stored path.
    let volume: String
    let rootKey: String

    init() throws {
        scratch = try Scratch()
        home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
        let root = try #require(FolderIdentity.resolve(scratch.root))
        volume = root.key.volume
        rootKey = root.key.path
    }

    /// A settings file, so the batch runs on its own connection off the main thread.
    private func openStore() throws -> FolderSettingsStore {
        try FolderSettingsStore(databaseURL: scratch.databaseURL)
    }

    /// The stored path of `relative`.
    private func key(_ relative: String) -> String { rootKey + "/" + relative }

    /// The folder at `relative` as found on a listed volume: a row's mark is compared with its
    /// inode, which must be a real one (at most `UInt32.max`), as every folder's is on FAT and
    /// exFAT. On an APFS volume whose inodes have passed that, no mark could be seen.
    private func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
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

    /// Another folder made where `relative` stood: removed and made again.
    private func replaced(_ relative: String) throws -> FolderIdentity {
        let old = try listed(relative)
        try FileManager.default.removeItem(at: scratch.url(relative))
        try scratch.makeFolder(relative)
        let new = try listed(relative)
        try #require(new.inode != old.inode)
        return new
    }

    private func scan(_ source: FolderIdentity) throws -> SubfolderScan {
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
        return try #require(
            SubfolderScanner.scan(
                source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
    }

    /// Apply as the window does it: the source's own record, read now, to the subfolders found now.
    private func apply(_ store: FolderSettingsStore, from source: FolderIdentity) async throws -> ApplyRecord {
        try await store.applyViewOptions(store.overrides(for: source), to: try scan(source).targets, on: source)
    }

    // MARK: The file, read without the store

    private struct Row: Hashable {
        /// Relative to the scratch folder.
        var path: String
        var settings: String
        /// The mark (`made_for`).
        var madeFor: Int64?
        /// Nil for a row keyed by path.
        var inode: Int64? = nil
    }

    private func row(_ relative: String, _ settings: String, for folder: FolderIdentity?) -> Row {
        Row(path: relative, settings: settings, madeFor: folder.map { Int64($0.inode) })
    }

    private func withFile<T>(_ body: (OpaquePointer?) throws -> T) throws -> T {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        return try body(db)
    }

    /// Every `folder_views` row, by path.
    private func rows() throws -> [Row] {
        try withFile { db in
            var statement: OpaquePointer?
            let sql = "SELECT path, settings, made_for, inode FROM folder_views ORDER BY path"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw CocoaError(.fileReadUnknown)
            }
            defer { sqlite3_finalize(statement) }
            var rows: [Row] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                func text(_ column: Int32) -> String { String(cString: sqlite3_column_text(statement, column)) }
                func number(_ column: Int32) -> Int64? {
                    sqlite3_column_type(statement, column) == SQLITE_NULL
                        ? nil : sqlite3_column_int64(statement, column)
                }
                rows.append(
                    Row(
                        path: String(text(0).dropFirst(rootKey.count + 1)), settings: text(1), madeFor: number(2),
                        inode: number(3)))
            }
            return rows
        }
    }

    /// A row written behind the store's back: by path, with the mark given (nil: a row from
    /// before schema 5, or one whose folder was seen deleted).
    private func insert(_ relative: String, _ settings: String, madeFor: Int64?) throws {
        let code = try withFile { db in
            sqlite3_exec(
                db,
                """
                INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
                VALUES ('\(volume)', NULL, '\(key(relative))', '\(settings)', 1, \(madeFor.map(String.init) ?? "NULL"))
                """, nil, nil, nil)
        }
        #expect(code == SQLITE_OK)
    }

    private let thumbnails = #"{"layout":"thumbnails"}"#
    private let text15 = #"{"textSize":15}"#
    private let width640 = #"{"windowWidth":640}"#
    private let thumbnails640 = #"{"layout":"thumbnails","windowWidth":640}"#
    private let text15Width640 = #"{"textSize":15,"windowWidth":640}"#

    private var thumbnailsOnly: FolderViewOverrides {
        var record = FolderViewOverrides()
        record.layout = .thumbnails
        return record
    }

    // MARK: The scan

    /// On FAT and exFAT the kernel calls a folder what the first lookup of the mount session
    /// called it, while its key is spelled as its parent's listing spells it (`FolderSpelling`).
    /// The scan starts from the source's key and adds the names its own listings give, so every
    /// target's path is the key a window gives that folder. It never asks the kernel for a
    /// path. Each target carries the inode read from the open folder: the mark of its row.
    @Test func scannerRecordsInodesAndUsesTheSourceKeyOnListedVolumes() throws {
        let base = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("src")))
        // Composed names, as Windows, Linux or Python write them.
        for relative in ["P\u{E9}", "P\u{E9}/a", "P\u{E9}/a/b", "P\u{E9}/\u{C9}t\u{E9}"] {
            #expect(Darwin.mkdir(base + "/" + relative, 0o755) == 0)
        }
        let found = try scratch.identity("src/P\u{E9}")
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        // The key as a FAT listing spells this folder (decomposed), which is not what the kernel
        // answers for it here (composed, as it was made).
        let sourceKey = key("src/Pe\u{301}")
        #expect(!sourceKey.utf8.elementsEqual(found.key.path.utf8))
        let source = FolderIdentity(
            key: FolderKey(volume: found.key.volume, path: sourceKey), url: found.url, inode: found.inode,
            volumeRootPath: found.volumeRootPath, supportsPersistentIDs: false, keyedByListing: true)

        let targets = try scan(source).targets
        let expected = ["a", "a/b", "\u{C9}t\u{E9}"]
        #expect(Set(targets.map { Array($0.path.utf8) }) == Set(expected.map { Array((sourceKey + "/" + $0).utf8) }))
        #expect(targets.count == expected.count)
        for target in targets {
            let below = String(decoding: target.path.utf8.dropFirst(sourceKey.utf8.count), as: UTF8.self)
            var info = stat()
            #expect(lstat(found.path + below, &info) == 0, "\(target.path)")
            // The folder's own inode, the one a window finds it by; nothing else is kept of it.
            #expect(target.madeFor == UInt64(info.st_ino), "\(target.path)")
            #expect(target.inode == nil && target.parentInode == nil)
            #expect(Array(target.name.utf8) == Array(FolderPath.lastComponent(of: below).utf8))
        }
    }

    /// Off listed volumes nothing is recorded to compare: rows keyed by inode need no mark, and
    /// an identity built without looking (a network share) proves nothing about its folders.
    @Test func scannerRecordsNoMarkOffListedVolumes() throws {
        try scratch.makeFolder("src/a/b")
        let found = try scratch.identity("src")
        let byPath = try scan(try unlisted("src")).targets
        #expect(byPath.count == 2)
        #expect(byPath.allSatisfy { $0.madeFor == nil && $0.inode == nil })
        // Where inodes last, the row is keyed by the inode itself.
        let byInode = try scan(
            FolderIdentity(
                key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
                supportsPersistentIDs: true, keyedByListing: true)
        ).targets
        #expect(byInode.count == 2)
        #expect(byInode.allSatisfy { $0.madeFor == nil && $0.inode != nil })
    }

    /// A target's mark, as `FolderIdentity.madeFor`: nil off listed volumes, 0 for an inode that
    /// identifies nothing (an exFAT folder without a cluster), else the inode.
    @Test func scannerMarkIsNilZeroOrTheInode() {
        #expect(SubfolderScanner.mark(ofInode: 77, listed: false) == nil)
        #expect(SubfolderScanner.mark(ofInode: 0, listed: false) == nil)
        #expect(SubfolderScanner.mark(ofInode: 1, listed: true) == 1)
        #expect(SubfolderScanner.mark(ofInode: 77, listed: true) == 77)
        #expect(SubfolderScanner.mark(ofInode: UInt64(UInt32.max), listed: true) == UInt64(UInt32.max))
        #expect(SubfolderScanner.mark(ofInode: 0, listed: true) == 0)
        #expect(SubfolderScanner.mark(ofInode: UInt64(UInt32.max) + 1, listed: true) == 0)
        #expect(SubfolderScanner.mark(ofInode: UInt64.max, listed: true) == 0)
    }

    /// The scan tells a subfolder listed alike by the listing it reads: a name carried by two
    /// of its folder entries (the scratch volume never lists one twice; a real exFAT volume
    /// does, in `RealVolumeTests`). Byte for byte, as FAT and exFAT list names: Strings call a
    /// composed and a decomposed name equal, and those are two names.
    @Test func scannerTellsNamesListedTwiceByTheirBytes() {
        var names = SubfolderScanner.ListedNames()
        for name in ["a", "b", "a", "P\u{E9}", "Pe\u{301}", "X", "x"] { names.add(name) }
        #expect(names.isListedTwice("a"))
        #expect(!names.isListedTwice("b"))
        #expect(!names.isListedTwice("P\u{E9}") && !names.isListedTwice("Pe\u{301}"))
        #expect(!names.isListedTwice("X") && !names.isListedTwice("x"))
        #expect(!names.isListedTwice("never listed"))
        names.add("Pe\u{301}")
        #expect(names.isListedTwice("Pe\u{301}") && !names.isListedTwice("P\u{E9}"))
    }

    // MARK: A fresh Apply

    /// A row Apply inserts is made for the subfolder the scan found. A row without a mark at a
    /// subfolder's path (from before schema 5) is that subfolder's by path, as before: it takes
    /// Apply's options, keeps its window size, and is the subfolder's own from then on.
    @Test func pathKeyedApplyMarksInsertedAndUnmarkedRows() async throws {
        for name in ["a", "b", "c"] { try scratch.makeFolder("Card/P/" + name) }
        let store = try openStore()
        let p = try listed("Card/P")
        let (a, b, c) = try (listed("Card/P/a"), listed("Card/P/b"), listed("Card/P/c"))
        store.update(p) { $0.layout = .thumbnails }
        try insert("Card/P/b", width640, madeFor: nil)
        store.update(c) { $0.textSize = 11 }  // a row of its own, marked

        let record = try await apply(store, from: p)
        #expect(record.inserted.count == 1 && record.replaced.count == 2)
        #expect(record.deleted.isEmpty && record.settled == 0)
        // Read from the file before any folder is read through the store: a read marks too.
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", thumbnails, for: a),
                row("Card/P/b", thumbnails640, for: b), row("Card/P/c", thumbnails, for: c),
            ])
        for folder in [a, b, c] { #expect(store.overrides(for: folder).layout == .thumbnails) }

        // A folder made where a target stood is another folder: Apply gave it nothing.
        let newA = try replaced("Card/P/a")
        #expect(store.overrides(for: newA).isEmpty)
        store.close()
        #expect(try openStore().overrides(for: newA).isEmpty)
    }

    /// A row at a subfolder's path made for another folder (the subfolder replaced it while no
    /// window looked) is not the subfolder's: Apply gives the subfolder a row of its own, exactly
    /// the source's options, and nothing of the other folder's. The other row is kept for undo,
    /// which brings it back as it was, mark included.
    @Test func pathKeyedApplySettlesARowMarkedForAnotherInode() async throws {
        try scratch.makeFolder("Card/P/a")
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let old = try listed("Card/P/a")
        store.update(old) {
            $0.textSize = 15
            $0.windowWidth = 640
        }
        let new = try replaced("Card/P/a")
        #expect(store.overrides(for: new).isEmpty)  // refused the old folder's row
        let before = try rows()
        #expect(before.map(\.madeFor) == [Int64(p.inode), Int64(old.inode)])

        let record = try await apply(store, from: p)
        #expect(record.settled == 1)
        #expect(record.deleted.map(\.path) == [key("Card/P/a")])
        #expect(record.deleted.map(\.madeFor) == [old.inode])
        #expect(record.inserted.count == 1 && record.replaced.isEmpty)
        #expect(try rows() == [row("Card/P", thumbnails, for: p), row("Card/P/a", thumbnails, for: new)])
        #expect(store.overrides(for: new) == thumbnailsOnly)

        try await store.revert(record)
        #expect(try rows() == before)
        #expect(store.overrides(for: new).isEmpty)

        // A redo finds that row there again and cannot tell why: it leaves it, and the new
        // folder keeps the defaults.
        let redone = try await store.reapply(record)
        #expect(redone.inserted.isEmpty && redone.deleted.isEmpty && redone.settled == 0)
        #expect(try rows() == before)
        #expect(store.overrides(for: new).isEmpty)
    }

    /// A source without view options resets its subfolders. The other folder's row goes then
    /// too, as a vanished folder's row does where inodes last: nothing left at a subfolder's
    /// path can come back over what Apply gave. Undo brings it back.
    @Test func pathKeyedApplyWithoutChoicesSettlesARowMarkedForAnotherInode() async throws {
        try scratch.makeFolder("Card/P/a")
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.windowWidth = 640 }  // no view options
        let old = try listed("Card/P/a")
        store.update(old) { $0.textSize = 15 }
        let new = try replaced("Card/P/a")
        let before = try rows()
        #expect(before == [row("Card/P", width640, for: p), row("Card/P/a", text15, for: old)])

        let record = try await apply(store, from: p)
        #expect(record.settled == 1 && record.deleted.count == 1)
        #expect(record.inserted.isEmpty && record.replaced.isEmpty)
        #expect(try rows() == [row("Card/P", width640, for: p)])
        #expect(store.overrides(for: new).isEmpty)

        try await store.revert(record)
        #expect(try rows() == before)
        #expect(store.overrides(for: new).isEmpty)
    }

    /// A subfolder whose inode identifies nothing (an exFAT folder without a cluster) is never
    /// the folder a marked row was made for: the same settlement. Its own row gets no mark, and
    /// a row without a mark is its own by path.
    @Test func pathKeyedApplySettlesAMarkedRowForATargetWithoutARealInode() async throws {
        try scratch.makeFolder("Card/P/a")
        try scratch.makeFolder("Card/P/b")
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let a = try listed("Card/P/a")
        store.update(a) {
            $0.textSize = 15
            $0.windowWidth = 640
        }
        try insert("Card/P/b", width640, madeFor: nil)
        let before = try rows()
        #expect(before.map(\.madeFor) == [Int64(p.inode), Int64(a.inode), nil])

        // As the scan gives them for such folders.
        let targets = ["a", "b"].map {
            SubfolderTarget(path: key("Card/P/" + $0), inode: nil, parentInode: nil, name: $0, madeFor: 0)
        }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets, on: p)
        #expect(record.settled == 1)
        #expect(record.deleted.map(\.madeFor) == [a.inode])
        #expect(record.inserted.count == 1 && record.replaced.count == 1)
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", thumbnails, for: nil),
                row("Card/P/b", thumbnails640, for: nil),
            ])

        try await store.revert(record)
        #expect(try rows() == before)
    }

    /// A subfolder listed alike (its parent's listing gives its name, or a name above it, to
    /// two folders: rule B14) can share its key with the other folder, each in its own mount
    /// sessions. A row without a mark at its path is then not shown to be its own. Apply gives
    /// the subfolder a row of its own, exactly the source's options, with nothing of that row:
    /// merged into it, as for any other row without a mark, what the row held beyond the view
    /// options (a window size) stayed with the wrong folder. The row is kept for undo with the
    /// mark "owner unknown" (rule B15j): undo brings it back refused to all, as it was while the
    /// subfolder was listed alike, so a pair broken meanwhile cannot hand it to the folder left.
    @Test func pathKeyedApplySettlesARowWithoutAMarkOfATargetListedAlike() async throws {
        for name in ["a", "b"] { try scratch.makeFolder("Card/P/" + name) }
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let (a, b) = try (listed("Card/P/a"), listed("Card/P/b"))
        try insert("Card/P/a", text15Width640, madeFor: nil)
        try insert("Card/P/b", width640, madeFor: nil)
        let before = try rows()

        // As the scan gives them where the listing of P names a twice.
        let targets = try scan(p).targets.map { found in
            var target = found
            target.listedAlike = found.name == "a"
            return target
        }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets, on: p)
        #expect(record.settled == 1)
        #expect(record.deleted.map(\.path) == [key("Card/P/a")])
        #expect(record.deleted.map(\.madeFor) == [UInt64.max])
        #expect(record.inserted.count == 1 && record.replaced.count == 1)
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", thumbnails, for: a),
                row("Card/P/b", thumbnails640, for: b),
            ])
        #expect(store.overrides(for: a) == thumbnailsOnly)

        try await store.revert(record)
        // b's row keeps the mark Apply gave it: it was b's by path, and the scan found b there.
        var settled = before[1]
        settled.madeFor = -1
        #expect(try rows() == [before[0], settled, row("Card/P/b", width640, for: b)])
        #expect(store.overrides(for: a).isEmpty)
    }

    /// A listing the scan could not read to its end (the volume failed part way through the
    /// directory) could hide the second entry of any name it gave: every subfolder it gave counts
    /// as listed alike, and is counted unreadable once. A fresh Apply then gives a subfolder that
    /// has a row without a mark a row of its own, with nothing of that row, as for a name the
    /// listing gives twice; undo brings the row back with the mark "owner unknown" (rule B15j).
    /// The volume's failure is a test's (`BulkDirectoryReader.listingEndsForTesting`): P's
    /// listing gives its two folders, then ends with EIO.
    ///
    /// A guard [verify F3]: it passes on the code as it is, and fails with the listing's error
    /// left out of what makes a subfolder listed alike.
    @Test func listingThatEndsInAnErrorMakesItsSubfoldersListedAlike() async throws {
        for name in ["a", "b"] { try scratch.makeFolder("Card/P/" + name) }
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let (a, b) = try (listed("Card/P/a"), listed("Card/P/b"))
        try insert("Card/P/a", text15Width640, madeFor: nil)
        let before = try rows()

        var info = stat()
        try #require(lstat(p.path, &info) == 0)
        let directory = BulkDirectoryReader.ListedDirectory(device: info.st_dev, inode: UInt64(info.st_ino))
        BulkDirectoryReader.listingEndsForTesting.withLock { $0[directory] = (after: 2, error: EIO) }
        defer { _ = BulkDirectoryReader.listingEndsForTesting.withLock { $0.removeValue(forKey: directory) } }
        let scan = try scan(p)
        #expect(scan.unreadable == 1)
        #expect(Set(scan.targets.map(\.name)) == ["a", "b"])
        #expect(scan.targets.allSatisfy { $0.listedAlike })

        let record = try await store.applyViewOptions(store.overrides(for: p), to: scan.targets, on: p)
        #expect(record.settled == 1)
        #expect(record.deleted.map(\.path) == [key("Card/P/a")])
        #expect(record.inserted.count == 2)
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", thumbnails, for: a), row("Card/P/b", thumbnails, for: b),
            ])
        try await store.revert(record)
        var settled = before[1]
        settled.madeFor = -1
        #expect(try rows() == [before[0], settled])
    }

    /// A redo looks at no folder. At the path of a subfolder listed alike it leaves a row
    /// without a mark as it is and gives that subfolder nothing: the row may be the other
    /// folder's. Also where the subfolder was renamed since (the record follows it).
    @Test func pathKeyedRedoSkipsATargetListedAlikeAtARowWithoutAMark() async throws {
        for name in ["a", "b", "c"] { try scratch.makeFolder("Card/P/" + name) }
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let b = try listed("Card/P/b")
        // As the scan gives them where a and b are listed alike and c is not.
        let targets = try scan(p).targets.map { found in
            var target = found
            target.listedAlike = found.name != "c"
            return target
        }
        let record = try await store.applyViewOptions(store.overrides(for: p), to: targets, on: p)
        #expect(record.inserted.count == 3)
        try await store.revert(record)
        #expect(try rows() == [row("Card/P", thumbnails, for: p)])

        // Rows without a mark at the three paths since, and b renamed under a window.
        for name in ["a", "b", "c"] { try insert("Card/P/" + name, width640, madeFor: nil) }
        try scratch.move("Card/P/b", to: "Card/P/b2")
        store.foldersMoved([(b, try listed("Card/P/b2"))])
        let redone = try await store.reapply(record)
        #expect(redone.replaced.count == 1 && redone.inserted.isEmpty)
        #expect(redone.deleted.isEmpty && redone.settled == 0)
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", width640, for: nil),
                row("Card/P/b2", width640, for: nil), row("Card/P/c", thumbnails640, for: nil),
            ])
    }

    /// Rows Apply removes (a source without view options resets its subfolders) come back with
    /// their marks when it is undone, also where a subfolder was renamed since.
    @Test func pathKeyedUndoOfApplyPutsRemovedRowsBackWithTheirMarks() async throws {
        try scratch.makeFolder("Card/P/c")
        try scratch.makeFolder("Card/P/d")
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.windowWidth = 640 }  // no view options
        let (c, d) = try (listed("Card/P/c"), listed("Card/P/d"))
        store.update(c) { $0.textSize = 15 }
        store.update(d) { $0.textSize = 15 }

        let record = try await apply(store, from: p)
        #expect(record.deleted.count == 2 && record.settled == 0)
        #expect(record.deleted.compactMap(\.madeFor).sorted() == [c.inode, d.inode].sorted())
        #expect(try rows() == [row("Card/P", width640, for: p)])

        try scratch.move("Card/P/d", to: "Card/P/d2")
        let d2 = try listed("Card/P/d2")
        store.foldersMoved([(d, d2)])
        try await store.revert(record)
        #expect(
            try rows() == [
                row("Card/P", width640, for: p), row("Card/P/c", text15, for: c), row("Card/P/d2", text15, for: d2),
            ])
        #expect(store.overrides(for: c).textSize == 15)
        #expect(store.overrides(for: d2).textSize == 15)
    }

    // MARK: A redo

    /// A redo looks at no folder: it cannot tell whose row stands at a target's path now, except
    /// by the mark. A row marked for another folder belongs to a folder that replaced the target
    /// since: the redo leaves it, settings and mark, and gives that target nothing. A row with
    /// the target's own mark is the target's: it takes Apply's options again.
    @Test func pathKeyedRedoSkipsARowMarkedForAnotherInode() async throws {
        for name in ["a", "b", "c"] { try scratch.makeFolder("Card/P/" + name) }
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let (b, c) = try (listed("Card/P/b"), listed("Card/P/c"))
        let record = try await apply(store, from: p)
        try await store.revert(record)
        #expect(try rows() == [row("Card/P", thumbnails, for: p)])

        let newA = try replaced("Card/P/a")
        store.update(newA) { $0.textSize = 15 }  // its own choice
        store.update(c) { $0.textSize = 15 }  // a target's own choice since
        let redone = try await store.reapply(record)
        #expect(redone.inserted.count == 1 && redone.replaced.count == 1)
        #expect(redone.deleted.isEmpty && redone.settled == 0)
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", text15, for: newA),
                row("Card/P/b", thumbnails, for: b), row("Card/P/c", thumbnails, for: c),
            ])
        var own = FolderViewOverrides()
        own.textSize = 15
        #expect(store.overrides(for: newA) == own)

        // Nor does the undo of the redo touch it.
        try await store.revert(redone)
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", text15, for: newA), row("Card/P/c", text15, for: c),
            ])
    }

    /// The rows a redo writes are made for the folders the scan found, where they are now by
    /// the moves the windows told. No folder is looked at: a folder made since where a target
    /// stood finds a row made for another folder there, and shows the defaults.
    @Test func pathKeyedRedoWritesTheRecordedInodes() async throws {
        for name in ["a", "b", "c"] { try scratch.makeFolder("Card/P/" + name) }
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let (a, b, c) = try (listed("Card/P/a"), listed("Card/P/b"), listed("Card/P/c"))
        let record = try await apply(store, from: p)
        #expect(record.targets.compactMap(\.madeFor).sorted() == [a.inode, b.inode, c.inode].sorted())
        try await store.revert(record)
        #expect(try rows() == [row("Card/P", thumbnails, for: p)])

        try scratch.move("Card/P/b", to: "Card/P/b2")
        let b2 = try listed("Card/P/b2")
        store.foldersMoved([(b, b2)])
        let newC = try replaced("Card/P/c")
        let redone = try await store.reapply(record)
        #expect(redone.inserted.count == 3)
        #expect(
            try rows() == [
                row("Card/P", thumbnails, for: p), row("Card/P/a", thumbnails, for: a),
                row("Card/P/b2", thumbnails, for: b2), row("Card/P/c", thumbnails, for: c),
            ])
        #expect(b2.inode == b.inode)
        #expect(store.overrides(for: a).layout == .thumbnails)
        #expect(store.overrides(for: b2).layout == .thumbnails)
        #expect(store.overrides(for: newC).isEmpty)
    }

    /// A row without a mark at a target's path is given by path, as before, to the folder there:
    /// the redo gives it Apply's options. It does not make the row the recorded folder's own,
    /// which may no longer be the one standing there: the row stays without a mark.
    @Test func pathKeyedRedoLeavesAnUnmarkedRowUnmarked() async throws {
        try scratch.makeFolder("Card/P/a")
        let store = try openStore()
        let p = try listed("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        let record = try await apply(store, from: p)
        try await store.revert(record)
        try insert("Card/P/a", width640, madeFor: nil)

        let redone = try await store.reapply(record)
        #expect(redone.replaced.count == 1 && redone.inserted.isEmpty)
        #expect(try rows() == [row("Card/P", thumbnails, for: p), row("Card/P/a", thumbnails640, for: nil)])
    }

    // MARK: Off listed volumes

    /// Through an identity built without looking (a network share, the tests of earlier rounds)
    /// nothing is compared: a marked row is written to as in schema 4 and keeps its mark, and a
    /// new row has none. Redo and undo the same.
    @Test func applyThroughAnIdentityBuiltWithoutLookingKeepsMarksAndWritesNone() async throws {
        try scratch.makeFolder("Card/P/a")
        try scratch.makeFolder("Card/P/b")
        let store = try openStore()
        let p = try unlisted("Card/P")
        store.update(p) { $0.layout = .thumbnails }
        try insert("Card/P/a", width640, madeFor: 77)  // made for no folder that stands there

        let record = try await apply(store, from: p)
        #expect(record.inserted.count == 1 && record.replaced.count == 1)
        #expect(record.deleted.isEmpty && record.settled == 0)
        let applied = [
            Row(path: "Card/P", settings: thumbnails, madeFor: nil),
            Row(path: "Card/P/a", settings: thumbnails640, madeFor: 77),
            Row(path: "Card/P/b", settings: thumbnails, madeFor: nil),
        ]
        #expect(try rows() == applied)
        try await store.revert(record)
        #expect(try rows() == [applied[0], Row(path: "Card/P/a", settings: width640, madeFor: 77)])
        _ = try await store.reapply(record)
        #expect(try rows() == applied)
    }

    /// Where inodes last, a row is keyed by its folder's inode and never has a mark, whatever
    /// the targets carry.
    @Test func inodeKeyedApplyWritesNoMark() async throws {
        try scratch.makeFolder("A/x")
        try scratch.makeFolder("A/y")
        let store = try openStore()
        let a = try scratch.identity("A")
        store.update(a) { $0.windowWidth = 640 }
        store.update(try scratch.identity("A/x")) { $0.textSize = 15 }

        let removed = try await apply(store, from: a)  // no view options: x's row goes
        #expect(removed.deleted.count == 1)
        try await store.revert(removed)
        store.update(a) { $0.layout = .thumbnails }
        let targets = try scan(a).targets.map {
            SubfolderTarget(
                path: $0.path, inode: $0.inode, parentInode: $0.parentInode, name: $0.name, madeFor: $0.inode)
        }
        let record = try await store.applyViewOptions(store.overrides(for: a), to: targets, on: a)
        #expect(record.inserted.count == 1 && record.replaced.count == 1)
        let stored = try rows()
        #expect(stored.count == 3)
        #expect(stored.allSatisfy { $0.madeFor == nil && $0.inode != nil })
        try await store.revert(record)
        _ = try await store.reapply(record)
        #expect(try rows().allSatisfy { $0.madeFor == nil && $0.inode != nil })
    }
}
