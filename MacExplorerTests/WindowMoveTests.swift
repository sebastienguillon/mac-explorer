import Foundation
import Testing

@testable import MacExplorer

/// Rule W1: a window that tells a folder's move on a FAT or exFAT volume takes the rows at the
/// key it left only when they are that folder's. A row there marked for another folder stays:
/// that folder came to the key since (the feed brought its row, or a window saw it come), and
/// the window's move is late. Such a row was refused to the folder that left anyway (B2), so
/// keeping it gives no folder another folder's settings. Rows below the old key move as before.
@Suite("A window's move leaves another folder's row")
@MainActor
struct WindowMoveTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// The folder at `relative` as found on a listed volume (rows keyed by path, marked).
    private func listed(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    /// A place on the same volume, whether a folder stands there or not, known as a listed one.
    private func place(_ relative: String, inode: UInt64) throws -> FolderIdentity {
        let root = try scratch.identity("")
        return FolderIdentity(
            key: FolderKey(volume: root.key.volume, path: root.key.path + "/" + relative),
            url: scratch.url(relative), inode: inode, volumeRootPath: root.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }

    /// The folder at `relative` as an identity built without looking knows it: given by path.
    private func unlisted(_ relative: String) throws -> FolderIdentity {
        let root = try scratch.identity("")
        return FolderIdentity(
            key: FolderKey(volume: root.key.volume, path: root.key.path + "/" + relative),
            url: scratch.url(relative), inode: 0, volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false)
    }

    /// What a window's last look told: not listed alike (rule B15h).
    private func departure(_ folder: FolderIdentity, inode: UInt64, looked: Bool) -> FolderSettingsStore.Departure {
        FolderSettingsStore.Departure(
            key: folder.key, inode: inode, mount: folder.volumeRootPath, seenThereAt: Date().timeIntervalSince1970 - 5,
            look: looked ? FolderSpelling.Look(listedAlike: false, at: Date().timeIntervalSince1970 - 5) : nil)
    }

    /// S1 told in pieces: Photos went to tmp, Archive to Photos, and the windows told both.
    /// Then a window tells, late, Photos to tmp again: Archive's row, now at r/Photos, stays
    /// there, and old Photos keeps its rows at r/tmp. Told through `seen` (Archive stands at
    /// r/Photos), and through the identity alone (Archive moved on, nothing stands there).
    @Test(arguments: [true, false])
    func windowMoveLeavesAnotherFoldersRowAtTheOldKey(throughSeen: Bool) throws {
        try scratch.makeFolder("r/Photos/2024")
        try scratch.makeFolder("r/Archive")
        let store = try FolderSettingsStore(databaseURL: nil)
        let photos = try listed("r/Photos")
        let archive = try listed("r/Archive")
        store.update(photos) { $0.textSize = 15 }
        store.update(try listed("r/Photos/2024")) { $0.textSize = 11 }
        store.update(archive) { $0.textSize = 14 }
        try scratch.move("r/Photos", to: "r/tmp")
        try scratch.move("r/Archive", to: "r/Photos")
        let tmp = try listed("r/tmp")
        store.foldersMoved([(photos, tmp)], seen: [departure(photos, inode: photos.inode, looked: true)])
        store.foldersMoved(
            [(archive, try listed("r/Photos"))], seen: [departure(archive, inode: archive.inode, looked: true)])
        if !throughSeen { try scratch.move("r/Photos", to: "r/Elsewhere") }
        // The late move.
        store.foldersMoved(
            [(photos, tmp)], seen: throughSeen ? [departure(photos, inode: photos.inode, looked: true)] : nil)
        store.discardCache()
        #expect(store.overrides(for: tmp).textSize == 15)
        #expect(store.overrides(for: try listed("r/tmp/2024")).textSize == 11)
        #expect(store.overrides(for: try unlisted("r/Photos")).textSize == 14)
        if throughSeen { #expect(store.overrides(for: try listed("r/Photos")).textSize == 14) }
    }

    /// The folder's own row (its mark), and the rows below it, go with it.
    @Test(arguments: [true, false])
    func windowMoveTakesItsOwnRowAndRowsBelow(throughSeen: Bool) throws {
        try scratch.makeFolder("r/Photos/2024")
        let store = try FolderSettingsStore(databaseURL: nil)
        let photos = try listed("r/Photos")
        let sub = try listed("r/Photos/2024")
        store.update(photos) { $0.textSize = 15 }
        store.update(sub) { $0.textSize = 11 }
        try scratch.move("r/Photos", to: "r/Pictures")
        let pictures = try listed("r/Pictures")
        if throughSeen {
            store.foldersMoved([(photos, pictures)], seen: [departure(photos, inode: photos.inode, looked: true)])
        } else {
            store.foldersMoved([(photos, pictures)])
        }
        store.discardCache()
        #expect(store.overrides(for: pictures).textSize == 15)
        #expect(store.overrides(for: try listed("r/Pictures/2024")).textSize == 11)
        #expect(store.overrides(for: try place("r/Photos", inode: 0)).isEmpty)
    }
}
