import AppKit
import Darwin
import Foundation
import Testing
import os

@testable import MacExplorer

/// Rule (a) of the follow round's fix pass, at the window: on FAT and exFAT an inode alone never
/// proves a folder. A folder removed and made again while a window shows it gets the deleted
/// folder's inode back on FAT, with another birth. The window kept its identity (same key, same
/// inode), so its later choices were written for the folder that is gone: the store, comparing
/// births, refused them to the folder made again, which lost them [found by the opt-in
/// `folderRemovedAndMadeAgainWhileShownKeepsItsChoicesOnARealVolume`, FAT32 and FAT16, when the
/// two births fell in different 2 s steps].
///
/// The scratch volume gives the folder made again another inode: FAT's reuse is modelled through
/// `FolderIdentity.inodesForTesting` and the births through `birthsForTesting`, by path.
@Suite("A folder made again while a window shows it")
@MainActor
struct RemadeWhileShownTests {
    let scratch: Scratch
    let mount: String

    init() throws {
        scratch = try Scratch()
        mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
    }

    private func path(_ relative: String) -> String { mount + "/" + relative }

    private func model(_ relative: String, inode: UInt64?, birth: Double?) {
        let path = path(relative)
        FolderIdentity.inodesForTesting.withLock { $0[path] = inode }
        FolderIdentity.birthsForTesting.withLock { $0[path] = birth }
    }

    /// FAT gives X made again X's inode (modelled: the scratch volume gives it another one); its
    /// birth is 7 s later (no whole number of quarter hours). With the same birth (0) it is taken
    /// for the same folder, as before.
    @Test(arguments: [7.0, 0.0])
    func choiceMadeAfterTheFolderWasMadeAgainIsKeptWithIt(later: Double) async throws {
        try #require(mkdir(path("t"), 0o755) == 0)
        try #require(mkdir(path("t/X"), 0o755) == 0)
        var info = stat()
        try #require(lstat(path("t/X"), &info) == 0)
        let inode = UInt64(info.st_ino)
        // Made again now: born after the window last saw the deleted folder there (rule B9's
        // bound, follow re-check R2). The deleted one `later` seconds before.
        let born = (Date().timeIntervalSince1970 + 1 - later).rounded()
        model("t/X", inode: nil, birth: born)
        defer { model("t/X", inode: nil, birth: nil) }
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { store.close() }
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        controller.findsFoldersKeyedByPathForTesting = true
        defer { controller.close() }
        #expect(controller.navigate(to: URL(fileURLWithPath: path("t/X"), isDirectory: true)))
        #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
        try #require(controller.folder?.inode == inode)
        controller.userChanged { $0.textSize = 15 }

        try #require(rmdir(path("t/X")) == 0)
        try #require(mkdir(path("t/X"), 0o755) == 0)
        model("t/X", inode: inode, birth: born + later)
        controller.folderMayHaveChangedForTesting()
        #expect(
            await eventually {
                controller.folder?.birth == born + later && !controller.isBusy && controller.isWatchingFolder
            }, "\(String(describing: controller.folder?.birth))")
        #expect(controller.fileArea.settings.textSize == 15)

        controller.userChanged { $0.iconSize = 32 }
        let found = try #require(FolderIdentity.resolve(URL(fileURLWithPath: path("t/X"), isDirectory: true), keyedByPath: true))
        #expect(found.birth == born + later)
        let own = store.overrides(for: found)
        #expect(own.textSize == 15)
        #expect(own.iconSize == 32)
        let relaunched = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        defer { relaunched.close() }
        #expect(relaunched.overrides(for: found).iconSize == 32)
    }
}
