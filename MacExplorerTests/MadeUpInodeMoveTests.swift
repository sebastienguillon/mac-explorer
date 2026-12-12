import Foundation
import Testing

@testable import MacExplorer

/// Code check F2 (follow round): rule W1 when the window that tells the move holds the folder with an
/// inode that identifies nothing: an exFAT folder opened while it was empty gets a made-up inode
/// (counted down from 2^64 - 1), and keeps it in the window (`Held.inode`, read once at open)
/// after files are put in it and it gets a cluster. Its row may be marked with the real inode
/// since (B4 at a read by another window, or Apply from its parent).
@Suite("W1 with a departure whose inode identifies nothing")
@MainActor
struct MadeUpInodeMoveTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode))
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    private func departure(_ folder: FolderIdentity, inode: UInt64) -> FolderSettingsStore.Departure {
        FolderSettingsStore.Departure(
            key: folder.key, inode: inode, mount: folder.volumeRootPath, seenThereAt: Date().timeIntervalSince1970 - 5,
            look: FolderSpelling.Look(listedAlike: false, at: Date().timeIntervalSince1970 - 5))
    }

    /// One window held X since it was empty (made-up inode); X's row is marked with its real
    /// inode. The window sees X renamed Y: X's own row must go to Y (no feed runs here).
    @Test(arguments: [false, true])
    func renameToldWithAMadeUpInodeTakesTheFoldersOwnRow(secondWindow: Bool) throws {
        try scratch.makeFolder("r/X/sub")
        let store = try FolderSettingsStore(databaseURL: nil)
        let x = try listed("r/X")
        store.update(x) { $0.textSize = 15 }
        store.update(try listed("r/X/sub")) { $0.textSize = 11 }
        try scratch.move("r/X", to: "r/Y")
        let y = try listed("r/Y")
        let madeUp = UInt64.max - 4
        // A second window that opened X after it was filled tells the real inode, first.
        let seen = secondWindow ? [departure(x, inode: x.inode), departure(x, inode: madeUp)] : [departure(x, inode: madeUp)]
        store.foldersMoved([(x, y)], seen: seen)
        store.discardCache()
        let shown = store.overrides(for: y).textSize
        #expect(shown == 15, "Y shows \(String(describing: shown))")
        #expect(store.overrides(for: try listed("r/Y/sub")).textSize == 11)
    }
}
