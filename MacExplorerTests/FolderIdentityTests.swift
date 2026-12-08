import AppKit
import Darwin
import Foundation
import Testing

@testable import MacExplorer

extension FolderSpellingTests {
    /// A folder found on a FAT or exFAT volume (`FolderIdentity.resolve`): its key is spelled as
    /// the listings spell it (`FolderSpelling.keyPath`), so it is the same key in every mount
    /// session, whoever looked the folder up first and in whatever spelling. Its URL and path
    /// keep `realpath`'s spelling, the one file operations need, and that spelling's path below
    /// the volume's root is kept in `foundPath` when the key is spelled otherwise: a build from
    /// before keyed the folder by it.
    ///
    /// The test machine has no such volume: `resolve(_:keyedByPath:)` takes the scratch volume
    /// (APFS) as one, as a window does with `findsFoldersKeyedByPathForTesting`. Its root is "/",
    /// and `realpath` gives there the bytes its listings give, so a key spelled otherwise than
    /// the URL is modelled through `FolderSpelling.setListingForTesting`.
    ///
    /// Inside `FolderSpellingTests`, to run in turn with its tests (`.serialized` covers the
    /// suites inside a suite): the listing model and the pass count are the whole process's, and
    /// that suite lets go of the model when a test's object goes away, on whatever thread that
    /// happens. A test that sets a model does it without suspending and lets go of it itself.
    @Suite("A folder found on a listed volume")
    @MainActor
    struct ListedIdentityTests {
        let scratch: Scratch
        /// The scratch folder as `realpath` spells it, and its key on its volume taken as listed.
        let root: String
        let rootKey: String

        init() throws {
            scratch = try Scratch()
            root = try #require(FolderIdentity.canonicalPath(of: scratch.root))
            rootKey = try #require(FolderIdentity.resolve(scratch.root, keyedByPath: true)).key.path
        }

        // MARK: Helpers

        private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

        private func url(_ relative: String) -> URL {
            URL(fileURLWithPath: root + "/" + relative, isDirectory: true)
        }

        /// Makes the folder with exactly these bytes as its name (Foundation would decompose them).
        private func make(_ relative: String) throws {
            try #require(mkdir(root + "/" + relative, 0o755) == 0, "mkdir \(relative): errno \(errno)")
        }

        /// The folder's inode, a real one (at most `UInt32.max`) as every folder's is on FAT and
        /// exFAT: a folder with another inode is never looked for in a listing.
        private func inode(_ relative: String) throws -> UInt64 {
            var info = stat()
            try #require(lstat(root + "/" + relative, &info) == 0, "lstat \(relative): errno \(errno)")
            try #require(FolderIdentity.isRealInode(UInt64(info.st_ino)), "the scratch volume's inodes are above UInt32.max")
            return UInt64(info.st_ino)
        }

        /// Runs `body` on a volume that lists the folders named (below the scratch folder) as
        /// given and every other folder as it is, then lets go of the model.
        private func listing(_ listings: [String: [Listed]], during body: () throws -> Void) throws {
            var byInode: [UInt64: [Listed]] = [:]
            for (relative, entries) in listings { byInode[try inode(relative)] = entries }
            Self.list(byInode)
            FolderSpelling.forgetAll()
            defer {
                FolderSpelling.setListingForTesting(nil)
                FolderSpelling.forgetAll()
            }
            try body()
        }

        private nonisolated static func list(_ byInode: [UInt64: [Listed]]) {
            FolderSpelling.setListingForTesting { directory in
                var info = stat()
                return lstat(directory, &info) == 0 ? byInode[UInt64(info.st_ino)] : nil
            }
        }

        private func resolved(_ relative: String, keyedByPath forced: Bool = true) throws -> FolderIdentity {
            try #require(FolderIdentity.resolve(url(relative), keyedByPath: forced), "\(relative)")
        }

        // MARK: The key and the URL

        @Test func resolveKeyedByPathSpellsTheKeyAsListedAndKeepsTheURL() throws {
            // Made composed, as Windows, Linux and Python write names; FAT and exFAT list such a
            // name decomposed [measured: known/names].
            let composed = "t/P\u{E9}"
            let decomposed = "t/Pe\u{301}"
            try #require(bytes(composed) != bytes(decomposed))
            for folder in ["t", composed, composed + "/Winter"] { try make(folder) }
            let winter = try inode(composed + "/Winter")
            let plain = try #require(FolderIdentity.resolve(url(composed + "/Winter")))

            try listing(["t": [(try inode(composed), true, bytes("Pe\u{301}"))]]) {
                // Asked for in any spelling: the first lookup of a mount session is anyone's.
                for asked in [composed + "/Winter", decomposed + "/winter", "T/p\u{C9}/WINTER"] {
                    let found = try resolved(asked)
                    // The key: each name as its parent lists it.
                    #expect(bytes(found.key.path) == bytes(rootKey + "/" + decomposed + "/Winter"), "\(asked)")
                    // The URL and the path: as they were, `realpath`'s spelling as Foundation
                    // hands it to file operations.
                    #expect(bytes(found.path) == bytes(plain.path), "\(asked)")
                    #expect(found.url == plain.url)
                    #expect(found.url.hasDirectoryPath)
                    #expect(found.inode == winter)
                    #expect(found.key.volume == plain.key.volume)
                    #expect(found.volumeRootPath == plain.volumeRootPath)
                    #expect(found.mountVolume == nil)
                    // A folder of a listed volume: keyed by path, its rows marked with its inode.
                    #expect(found.keyedByListing)
                    #expect(!found.supportsPersistentIDs)
                    #expect(found.madeFor == Int64(winter))
                    #expect(found.standing == .itself)
                }
                // The scratch volume as it is (inodes last there): nothing is spelled again.
                for found in [plain, try resolved(composed + "/Winter", keyedByPath: false)] {
                    #expect(bytes(found.key.path) == bytes(String(root.dropFirst()) + "/" + composed + "/Winter"))
                    #expect(found == plain)
                    #expect(!found.keyedByListing)
                    #expect(found.supportsPersistentIDs)
                    #expect(found.madeFor == nil)
                }
            }
            // Listed as `realpath` spells them, the key is what it was before: the tests of the
            // earlier rounds name a window's folder by that key.
            #expect(bytes(rootKey) == bytes(String(root.dropFirst())))
            #expect(bytes(try resolved("T/p\u{C9}/WINTER").key.path) == bytes(plain.key.path))
        }

        @Test func foundPathIsRealpathsTailOnlyWhenItDiffers() throws {
            for folder in ["t", "t/Photos", "t/P\u{E9}"] { try make(folder) }
            // `realpath`'s spelling of the scratch folder below the volume's root, "/".
            let tail = String(root.dropFirst())

            // Listed as `realpath` spells it: nothing to keep.
            let same = try resolved("t/photos")
            #expect(same.keyedByListing)
            #expect(bytes(same.key.path) == bytes(tail + "/t/Photos"))
            #expect(same.foundPath == nil)

            try listing([
                "t": [(try inode("t/Photos"), true, bytes("PHOTOS")), (try inode("t/P\u{E9}"), true, bytes("Pe\u{301}"))]
            ]) {
                // Another case.
                let photos = try resolved("t/photos")
                #expect(bytes(photos.key.path) == bytes(rootKey + "/t/PHOTOS"))
                #expect(photos.foundPath.map(bytes) == bytes(tail + "/t/Photos"))
                // Another normalisation only: Strings call the two paths equal, their bytes differ.
                let pe = try resolved("t/P\u{E9}")
                #expect(bytes(pe.key.path) == bytes(rootKey + "/t/Pe\u{301}"))
                #expect(pe.foundPath.map(bytes) == bytes(tail + "/t/P\u{E9}"))
                // Off a listed volume the key is `realpath`'s own spelling.
                #expect(try resolved("t/photos", keyedByPath: false).foundPath == nil)
                #expect(try #require(FolderIdentity.resolve(url("t/P\u{E9}"))).foundPath == nil)
            }

            // The volume's root has the empty key, and nothing to spell.
            let volumeRoot = try #require(FolderIdentity.resolve(URL(fileURLWithPath: "/", isDirectory: true), keyedByPath: true))
            #expect(volumeRoot.key.path.isEmpty)
            #expect(volumeRoot.keyedByListing)
            #expect(volumeRoot.foundPath == nil)
        }

        // MARK: The callers

        /// A window told to take its folders as keyed by path finds them as on a listed volume:
        /// what it stores is its folder's own. Not in section 7 of the design.
        @Test func windowTakingItsFoldersAsKeyedByPathFindsThemListed() async throws {
            try make("X")
            let store = try FolderSettingsStore(databaseURL: nil)
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            controller.findsFoldersKeyedByPathForTesting = true
            #expect(controller.navigate(to: url("X")))
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            let shown = try #require(controller.folder)
            #expect(shown == (try resolved("X")))
            #expect(shown.keyedByListing)
            #expect(!shown.supportsPersistentIDs)
            #expect(shown.inode == (try inode("X")))
            controller.userChanged { $0.textSize = 15 }
            controller.close()
            #expect(store.overrides(for: try resolved("X")).textSize == 15)

            // Another folder made at its path is not shown the choice.
            try FileManager.default.removeItem(at: url("X"))
            try make("X")
            let other = try resolved("X")
            try #require(other.inode != shown.inode)
            #expect(store.overrides(for: other).isEmpty)

            // A window that takes its folders as the volume has them.
            let plain = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            defer { plain.close() }
            #expect(plain.navigate(to: url("X")))
            #expect(plain.folder == FolderIdentity.resolve(url("X")))
            #expect(plain.folder?.keyedByListing == false)
        }

        /// A volume mounted or unmounted empties the spelling table (the app's one observer):
        /// another volume can come to the same device number and mount point, with other names.
        /// Not in section 7 of the design.
        @Test func mountOrUnmountNoticeEmptiesTheSpellingTable() throws {
            try make("Photos")
            func passes() -> Int {
                let before = FolderSpelling.passCountForTesting
                _ = FolderSpelling.keyPath(ofRelative: "photos", belowMount: root)
                return FolderSpelling.passCountForTesting - before
            }
            FolderSpelling.forgetAll()
            #expect(passes() == 1)
            #expect(passes() == 0)
            for notice in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
                NSWorkspace.shared.notificationCenter.post(name: notice, object: NSWorkspace.shared)
                #expect(passes() == 1, "\(notice.rawValue)")
                #expect(passes() == 0, "\(notice.rawValue)")
            }
        }
    }
}

/// A path below its volume's root, as a key holds it (`FolderIdentity.relativePath(ofAbsolute:)`,
/// which `resolve` uses too): compared and cut by UTF-8 bytes. Compared by Characters, a first
/// name below the mount point that starts with a combining mark or a joiner made one Character
/// with the slash before it, so the folder was not below its own mount point: `resolve` keyed it
/// "path:/" with its whole path, off the listed rules, and a volume mounted later at that place
/// shared its rows [review F6].
@Suite("A path below its volume's root")
struct VolumeRelativePathTests {
    private func mounted(at root: String) -> FolderIdentity {
        FolderIdentity(
            key: FolderKey(volume: "V", path: ""), url: URL(fileURLWithPath: root, isDirectory: true), inode: 2,
            volumeRootPath: root, supportsPersistentIDs: false)
    }

    private func bytes(_ text: String?) -> [UInt8]? { text.map { Array($0.utf8) } }

    @Test func firstNameStartingWithAMarkOrAJoinerIsBelowTheMountPoint() {
        let stick = mounted(at: "/Volumes/STICK")
        for name in ["\u{301}x", "\u{200D}x", "\u{301}", "\u{200D}"] {
            #expect(bytes(stick.relativePath(ofAbsolute: "/Volumes/STICK/" + name)) == bytes(name), "\(bytes(name) ?? [])")
            #expect(
                bytes(stick.relativePath(ofAbsolute: "/Volumes/STICK/" + name + "/P\u{E9}")) == bytes(name + "/P\u{E9}"),
                "\(bytes(name) ?? [])")
        }
        // On the startup disk too.
        #expect(bytes(mounted(at: "/").relativePath(ofAbsolute: "/\u{301}x/a")) == bytes("\u{301}x/a"))
        // What was so before.
        #expect(stick.relativePath(ofAbsolute: "/Volumes/STICK") == "")
        #expect(bytes(stick.relativePath(ofAbsolute: "/Volumes/STICK/Pe\u{301}")) == bytes("Pe\u{301}"))
        #expect(stick.relativePath(ofAbsolute: "/Volumes/STICKER/a") == nil)
        #expect(stick.relativePath(ofAbsolute: "/Volumes") == nil)
        #expect(stick.relativePath(ofAbsolute: "/Volumes/OTHER/STICK/a") == nil)
        // Another mount point: "K" and a mark are one letter, not "K".
        #expect(stick.relativePath(ofAbsolute: "/Volumes/STICK\u{301}/a") == nil)
    }

    /// A mount point whose name is not ASCII can be spelled in two normalisations at once:
    /// with the mount point folder stored composed, `F_GETPATH` (a folder held above, the
    /// scan's path on a network share) spells it composed, while the volume's URL and
    /// `realpath` spell it decomposed [measured: fix2/b, `mxspike-mountname`, FAT32 and exFAT
    /// images]. It is one mount point (the startup disk ignores normalisation): the names below
    /// it are still found, cut by bytes, and kept byte for byte.
    @Test func mountPointSpelledInAnotherNormalisationIsTheSameOne() {
        let stick = mounted(at: "/Volumes/Cle\u{301}")
        #expect(bytes(stick.relativePath(ofAbsolute: "/Volumes/Cl\u{E9}/sub/P\u{E9}")) == bytes("sub/P\u{E9}"))
        #expect(bytes(stick.relativePath(ofAbsolute: "/Volumes/Cl\u{E9}/\u{301}x")) == bytes("\u{301}x"))
        #expect(stick.relativePath(ofAbsolute: "/Volumes/Cl\u{E9}") == "")
        #expect(stick.relativePath(ofAbsolute: "/Volumes/Cl\u{E9}s/a") == nil)
        #expect(stick.relativePath(ofAbsolute: "/Volumes/Cle/a") == nil)
    }
}
