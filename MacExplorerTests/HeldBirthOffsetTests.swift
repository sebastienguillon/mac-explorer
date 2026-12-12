import AppKit
import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// Follow re-check 3, code F6 (the re-checker's gap test, mutation P09): the folder a window holds
/// keeps the offset its birth was read in (the offset of now). A row whose birth was read an hour
/// away in another offset goes with the folder when the window sees it renamed (W1 compares the
/// row's birth with the held folder's). Caught wherever the Mac's offset is not 0 (here: CET).
@Suite("A window's held folder and a birth read in another offset")
@MainActor
struct HeldBirthOffsetTests {
    let scratch: Scratch
    let mount: String

    init() throws {
        scratch = try Scratch()
        mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
    }

    private func path(_ relative: String) -> String { mount + "/" + relative }

    private func sql(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    @Test func aRowWhoseBirthWasReadInAnotherOffsetGoesWithTheFolderAWindowSeesRenamed() async throws {
        try #require(FolderIdentity.utcOffsetNow() != 0)
        try #require(mkdir(path("t"), 0o755) == 0)
        try #require(mkdir(path("t/A"), 0o755) == 0)
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let a = try #require(FolderIdentity.resolve(URL(fileURLWithPath: path("t/A"), isDirectory: true), keyedByPath: true))
        let birth = try #require(a.birth)
        try sql(
            """
            INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth, made_for_offset)
            VALUES ('\(a.key.volume)', NULL, '\(a.key.path)', '{"textSize":15}', 1, \(Int64(bitPattern: a.inode)),
                \(birth + 3600), \(FolderIdentity.utcOffsetNow() - 3600))
            """)
        store.discardCache()
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.findsFoldersKeyedByPathForTesting = true
        defer { controller.close() }
        #expect(controller.navigate(to: URL(fileURLWithPath: path("t/A"), isDirectory: true)))
        #expect(await eventually { !controller.isBusy && controller.isWatchingFolder && controller.folder?.keyedByListing == true })
        #expect(controller.fileArea.settings.textSize == 15)
        try FileManager.default.moveItem(atPath: path("t/A"), toPath: path("t/A2"))
        controller.folderMayHaveChangedForTesting()
        #expect(await eventually { controller.folder?.path.hasSuffix("/t/A2") == true && !controller.isBusy })
        store.discardCache()
        let a2 = try #require(FolderIdentity.resolve(URL(fileURLWithPath: path("t/A2"), isDirectory: true), keyedByPath: true))
        #expect(store.overrides(for: a2).textSize == 15, "the row stayed at t/A")
        #expect(controller.fileArea.settings.textSize == 15)
    }
}
