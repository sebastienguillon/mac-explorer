import AppKit
import Darwin
import Foundation
import SQLite3
import Testing
import os

@testable import MacExplorer

/// Rule B16 (addendum, section 5): a folder whose inode identifies nothing (an exFAT folder
/// without a cluster: `madeFor` 0), and what stands at its path. B6 took any folder at the path
/// for such a folder itself, so a write kept for it (an undo, a window size settling, a write
/// made again after a batch) replaced the marked row of a real folder that took its place, and
/// that folder then showed the other's choices [review F2].
/// - B16a: such an identity stands only where `lstat` also gives an inode that identifies
///   nothing. A folder with a real inode there is another one: nothing is written.
/// - B16b: a window whose folder's inode identified nothing takes the folder's new identity when
///   the inode becomes real (exFAT gives an empty folder a cluster with its first item), so a
///   choice made after that is written.
///
/// The scratch volume gives every folder a real inode: one that identifies nothing is modelled
/// through `FolderIdentity.inodesForTesting`, by path.
@Suite("A folder whose inode identifies nothing")
@MainActor
struct NoRealInodeTests {
    let scratch: Scratch
    /// The scratch folder, as `realpath` spells it: the mount point.
    let mount: String
    let volume = "LISTED"

    init() throws {
        scratch = try Scratch()
        mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
    }

    private func path(_ relative: String) -> String { mount + "/" + relative }

    private func make(_ relative: String) throws {
        try #require(mkdir(path(relative), 0o755) == 0, "mkdir \(relative): errno \(errno)")
    }

    private func inode(_ relative: String) throws -> UInt64 {
        var info = stat()
        try #require(lstat(path(relative), &info) == 0, "lstat \(relative): errno \(errno)")
        try #require(FolderIdentity.isRealInode(UInt64(info.st_ino)), "inodes above UInt32.max here")
        return UInt64(info.st_ino)
    }

    /// A folder found on a listed volume mounted at the scratch folder.
    private func listed(_ relative: String, inode: UInt64? = nil) throws -> FolderIdentity {
        FolderIdentity(
            key: FolderKey(volume: volume, path: relative),
            url: URL(fileURLWithPath: path(relative), isDirectory: true), inode: try inode ?? self.inode(relative),
            volumeRootPath: mount, supportsPersistentIDs: false, keyedByListing: true)
    }

    /// `lstat` and `stat` give the folder at `relative` an inode that identifies nothing (nil:
    /// its own again), as exFAT does a folder without a cluster.
    private func model(_ relative: String, inode: UInt64?) {
        let path = path(relative)
        FolderIdentity.inodesForTesting.withLock { $0[path] = inode }
    }

    private func table(_ sql: String) throws -> [[String]] {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw FolderSettingsStoreError.sqlite(code: sqlite3_errcode(db), message: String(cString: sqlite3_errmsg(db)))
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

    // MARK: B16a

    /// From the review of the round (review F2): E (an exFAT folder without a cluster: its inode
    /// identifies nothing) stood at P. A write kept for it (the undo of Restore to Defaults, a
    /// window size settling, a change made again after a batch) runs after F, another folder
    /// with a real inode, was made at P and chose. Taken for E itself, the write replaced F's
    /// row and cleared its mark; F, read next, was given E's settings.
    @Test func writeKeptForAFolderWithoutARealInodeReplacesAnotherFoldersRow() throws {
        try make("P")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let f = try listed("P")
        store.update(f) { $0.textSize = 15 }
        #expect(try table("SELECT made_for FROM folder_views") == [[String(f.inode)]])

        let e = try listed("P", inode: UInt64.max - 3)
        try #require(e.madeFor == 0)
        var kept = FolderViewOverrides()
        kept.sortKey = .size
        store.set(kept, for: e)

        store.discardCache()
        let shown = store.overrides(for: f)
        #expect(shown.textSize == 15, "F lost its own choice")
        #expect(shown.sortKey == nil, "F shows E's choice")
    }

    /// Such an identity stands where the inode there identifies nothing too, whatever it is (it
    /// changes at a rename and between two mounts); where a real inode stands, another folder
    /// does. An identity with a real inode stands only where that inode does.
    @Test func folderWithoutARealInodeStandsOnlyWhereNoneIs() throws {
        try make("X")
        defer { model("X", inode: nil) }
        let real = try listed("X")
        #expect(try listed("X", inode: 0).standing == .another)
        #expect(try listed("X", inode: UInt64.max - 3).standing == .another)
        #expect(real.standing == .itself)

        model("X", inode: UInt64.max - 8)
        #expect(try listed("X", inode: 0).standing == .itself)
        #expect(try listed("X", inode: UInt64.max - 3).standing == .itself)
        #expect(real.standing == .another)
        try FileManager.default.removeItem(atPath: path("X"))
        #expect(try listed("X", inode: real.inode).standing == .nothing)
    }

    // MARK: B16b

    /// A new empty folder on exFAT (no cluster: its inode identifies nothing), opened, sorted by
    /// size; a file put in it by another process gives it a cluster, and a real inode. The
    /// window takes the folder's new identity at its look, so a text size chosen in the same
    /// window afterwards is written. Both choices are found after a relaunch. Also with a second
    /// window opened on it in between.
    @Test(arguments: [false, true])
    func windowTakesTheFoldersNewIdentityWhenItsInodeBecomesReal(secondWindow: Bool) async throws {
        try make("t")
        try make("t/E")
        defer { model("t/E", inode: nil) }
        let madeUp = UInt64.max - 5
        model("t/E", inode: madeUp)
        let real = try inode("t/E")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.findsFoldersKeyedByPathForTesting = true
        defer { controller.close() }
        #expect(controller.navigate(to: URL(fileURLWithPath: path("t/E"), isDirectory: true)))
        #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
        try #require(controller.folder?.madeFor == 0)
        controller.userChanged { $0.sortKey = .size }

        try Data(count: 1).write(to: URL(fileURLWithPath: path("t/E/first")))
        model("t/E", inode: nil)
        var other: BrowserWindowController?
        if secondWindow {
            let second = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            second.findsFoldersKeyedByPathForTesting = true
            #expect(second.navigate(to: URL(fileURLWithPath: path("t/E"), isDirectory: true)))
            #expect(await eventually { !second.isBusy && second.isWatchingFolder })
            #expect(second.folder?.inode == real)
            #expect(second.fileArea.settings.sortKey == .size)
            other = second
        }
        defer { other?.close() }
        controller.folderMayHaveChangedForTesting()
        #expect(await eventually { controller.folder?.inode == real && !controller.isBusy && controller.isWatchingFolder })
        #expect(controller.folder?.madeFor == Int64(real))
        #expect(controller.fileArea.settings.sortKey == .size)
        controller.userChanged { $0.textSize = 15 }
        #expect(controller.fileArea.settings.textSize == 15)

        // Relaunched: a new store reads the file.
        let folder = try #require(controller.folder)
        let relaunched = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { relaunched.close() }
        let own = relaunched.overrides(for: try #require(FolderIdentity.resolve(folder.url, keyedByPath: true)))
        #expect(own.sortKey == .size)
        #expect(own.textSize == 15)
        #expect(try table("SELECT made_for FROM folder_views") == [[String(real)]])
    }
}
