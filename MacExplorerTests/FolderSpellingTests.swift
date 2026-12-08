import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// On FAT and exFAT, `realpath` and `F_GETPATH` spell a folder as the first lookup of the mount
/// session spelled it, in any case and normalisation, often a lookup made by another process: a
/// key built from them changed from one session to the next, and the folder's choices were not
/// found again [measured: known/names, `casekey.sh`, `applynfc4.sh`]. The parent's listing
/// spells a folder one way in every session, so a key takes each name from there, the entry
/// chosen by inode (`FolderSpelling.keyPath`).
///
/// The scratch folder stands for a mount point. Its volume (APFS) ignores case and normalisation
/// as FAT does, and lists a name with the bytes it was made with. What FAT and exFAT list
/// otherwise (decomposed names, twin entries, names the listing cannot open) is modelled through
/// `setListingForTesting`. Names are compared as bytes: Swift takes a composed and a decomposed
/// string for equal.
///
/// The table, the pass count and the listing model are shared by the whole process. Every test
/// here runs on the main actor without suspending, so no window of another suite can read a
/// kqueue note (which empties the table) in the middle of one.
@Suite("A folder's key is spelled as its parent lists it", .serialized)
@MainActor
final class FolderSpellingTests {
    typealias Listed = (inode: UInt64, isDirectory: Bool, name: [UInt8])

    /// A key, as bytes, and the listing passes it took.
    nonisolated struct Spelled: Equatable, CustomStringConvertible {
        var key: [UInt8]
        var passes: Int

        init(_ key: String, passes: Int) {
            self.init(key: Array(key.utf8), passes: passes)
        }

        init(key: [UInt8], passes: Int) {
            self.key = key
            self.passes = passes
        }

        var description: String {
            let text = key.map { (0x20..<0x7F).contains($0) ? String(UnicodeScalar($0)) : String(format: "\\x%02X", $0) }
            return "\"\(text.joined())\" in \(passes) passes"
        }
    }

    let scratch: Scratch
    /// The scratch folder, as `realpath` spells it.
    let mount: String

    init() throws {
        scratch = try Scratch()
        mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        FolderSpelling.setListingForTesting(nil)
        FolderSpelling.forgetAll()
    }

    deinit {
        FolderSpelling.setListingForTesting(nil)
        FolderSpelling.forgetAll()
    }

    // MARK: Helpers

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    /// The key of `relative` below `mount` (the scratch folder when nil), and the passes it took.
    private func spell(_ relative: String, below mount: String? = nil) -> Spelled {
        let before = FolderSpelling.passCountForTesting
        let key = FolderSpelling.keyPath(ofRelative: relative, belowMount: mount ?? self.mount)
        return Spelled(key: bytes(key), passes: FolderSpelling.passCountForTesting - before)
    }

    private func key(_ relative: String) -> [UInt8] { spell(relative).key }

    /// Makes the folder with exactly these bytes as its name (Foundation would decompose them).
    private func make(_ relative: String) throws {
        try #require(mkdir(mount + "/" + relative, 0o755) == 0, "mkdir \(relative): errno \(errno)")
    }

    private func inode(_ relative: String) throws -> UInt64 {
        try Self.inode(at: relative.isEmpty ? mount : mount + "/" + relative)
    }

    private nonisolated static func inode(at path: String) throws -> UInt64 {
        var info = stat()
        try #require(lstat(path, &info) == 0, "lstat \(path): errno \(errno)")
        return UInt64(info.st_ino)
    }

    /// From now on the folders named (below the scratch folder, "" for itself) are listed as
    /// given; the others as they are. A folder is known by its inode: a pass names its parent in
    /// the spelling it was given.
    private func list(_ listings: [String: [Listed]]) throws {
        var byInode: [UInt64: [Listed]] = [:]
        for (relative, entries) in listings {
            byInode[try inode(relative)] = entries
        }
        Self.list(byInode)
    }

    private nonisolated static func list(_ byInode: [UInt64: [Listed]]) {
        FolderSpelling.setListingForTesting { directory in
            var info = stat()
            return lstat(directory, &info) == 0 ? byInode[UInt64(info.st_ino)] : nil
        }
    }

    // MARK: The listed name

    @Test func listedNameIsUsedWhateverSpellingIsGiven() throws {
        try make("Photos")
        try make("Photos/Winter")
        // The volume's own listing: the names as they were made.
        for given in ["photos/winter", "PHOTOS/WINTER", "Photos/Winter", "pHOTOS/wINTER"] {
            #expect(key(given) == bytes("Photos/Winter"), "given \(given)")
        }

        // A listing that spells them otherwise has the last word, whatever is given.
        FolderSpelling.forgetAll()
        try list([
            "": [(try inode("Photos"), true, bytes("PHOTOS"))],
            "Photos": [(try inode("Photos/Winter"), true, bytes("winter"))],
        ])
        for given in ["photos/winter", "PHOTOS/WINTER", "Photos/Winter", "PHOTOS/winter"] {
            #expect(key(given) == bytes("PHOTOS/winter"), "given \(given)")
        }
    }

    @Test func composedAndDecomposedGiveTheListedBytes() throws {
        let composed = "P\u{E9}/\u{C9}t\u{E9}"
        let decomposed = "Pe\u{301}/E\u{301}te\u{301}"
        try #require(bytes(composed) != bytes(decomposed))
        try make("P\u{E9}")
        try make(composed)

        // This volume lists the bytes the folders were made with: composed.
        #expect(key(decomposed) == bytes(composed))
        #expect(key(composed) == bytes(composed))

        // FAT and exFAT list a name decomposed, whatever it was made with.
        FolderSpelling.forgetAll()
        try list([
            "": [(try inode("P\u{E9}"), true, bytes("Pe\u{301}"))],
            "P\u{E9}": [(try inode(composed), true, bytes("E\u{301}te\u{301}"))],
        ])
        #expect(key(composed) == bytes(decomposed))
        #expect(key(decomposed) == bytes(decomposed))
        #expect(key("p\u{C9}/\u{E9}T\u{C9}") == bytes(decomposed))
    }

    @Test func listedNameOf300BytesIsKept() throws {
        let composed = String(repeating: "\u{E9}", count: 100)
        let decomposed = String(repeating: "e\u{301}", count: 100)
        try #require(bytes(composed).count == 200 && bytes(decomposed).count == 300)
        try make(composed)
        try list(["": [(try inode(composed), true, bytes(decomposed))]])

        #expect(key(composed) == bytes(decomposed))
        #expect(key(decomposed) == bytes(decomposed))
    }

    // MARK: The table

    @Test func secondCallMakesNoPass() throws {
        try make("Photos")
        try make("Photos/Winter")
        // One pass for each folder never seen, then none: the names are remembered.
        #expect(spell("photos/winter") == Spelled("Photos/Winter", passes: 2))
        #expect(spell("photos/winter") == Spelled("Photos/Winter", passes: 0))

        // A name given as it is listed is remembered too.
        FolderSpelling.forgetAll()
        #expect(spell("Photos/Winter") == Spelled("Photos/Winter", passes: 2))
        #expect(spell("Photos/Winter") == Spelled("Photos/Winter", passes: 0))
    }

    @Test func anotherSpellingGivenMakesOnePass() throws {
        try make("Photos")
        #expect(spell("photos") == Spelled("Photos", passes: 1))
        // The kernel spells the folder otherwise now: what was remembered was for another spelling.
        #expect(spell("PHOTOS") == Spelled("Photos", passes: 1))
        #expect(spell("PHOTOS") == Spelled("Photos", passes: 0))
        #expect(spell("photos") == Spelled("Photos", passes: 1))
    }

    @Test func forgetAllEmptiesTheTable() throws {
        try make("Photos")
        #expect(spell("photos") == Spelled("Photos", passes: 1))
        #expect(spell("photos") == Spelled("Photos", passes: 0))
        FolderSpelling.forgetAll()
        #expect(spell("photos") == Spelled("Photos", passes: 1))
    }

    /// A folder respelled by another process into the very spelling given keeps its old key
    /// until the table is emptied (design, section 9): the note of the rename empties it.
    @Test func respellingIsSeenOnceTheTableIsEmptied() throws {
        try make("photos")
        #expect(spell("PHOTOS") == Spelled("photos", passes: 1))
        try #require(rename(mount + "/photos", mount + "/Photos") == 0)
        #expect(spell("PHOTOS") == Spelled("photos", passes: 0))
        FolderSpelling.forgetAll()
        #expect(spell("PHOTOS") == Spelled("Photos", passes: 1))
    }

    /// What is remembered is for one folder: another one made at its place is listed anew.
    @Test func folderMadeAgainIsListedAnew() throws {
        try make("Photos")
        #expect(spell("photos") == Spelled("Photos", passes: 1))
        try #require(rmdir(mount + "/Photos") == 0)
        try make("PHOTOS")
        #expect(spell("photos") == Spelled("PHOTOS", passes: 1))
    }

    @Test func passBegunBeforeForgetAllStoresNothing() throws {
        try make("Photos")
        let photos = try inode("Photos")
        let root = try inode("")
        // A note is read (the table is emptied) while the first pass is under way.
        let interrupted = Locked(false)
        FolderSpelling.setListingForTesting { directory in
            guard (try? Self.inode(at: directory)) == root else { return nil }
            let first = interrupted.withLock { was in
                defer { was = true }
                return !was
            }
            if first { FolderSpelling.forgetAll() }
            return [(photos, true, Array("Photos".utf8))]
        }
        // The answer is given, and not kept: it was read before whatever the note told of.
        #expect(spell("photos") == Spelled("Photos", passes: 1))
        #expect(spell("photos") == Spelled("Photos", passes: 1))
        #expect(spell("photos") == Spelled("Photos", passes: 0))
    }

    @Test func tableIsEmptiedAt4096() throws {
        let limit = 4096
        var inodes: [UInt64] = []
        for index in 0...limit {
            try make("d\(index)")
            inodes.append(try inode("d\(index)"))
        }
        // Each folder listed alone, in upper case: a pass reads one entry, not 4,097.
        let listed = Locked<[Listed]>([])
        let root = try inode("")
        FolderSpelling.setListingForTesting { directory in
            (try? Self.inode(at: directory)) == root ? listed.value : nil
        }
        func passes(_ index: Int) -> Int {
            listed.withLock { $0 = [(inodes[index], true, Array("D\(index)".utf8))] }
            let spelled = spell("d\(index)")
            #expect(spelled.key == bytes("D\(index)"))
            return spelled.passes
        }

        #expect((0..<limit).reduce(0) { $0 + passes($1) } == limit)
        // 4,096 names are remembered.
        #expect(passes(0) == 0)
        #expect(passes(limit - 1) == 0)
        // One more: the table is emptied first, and holds that one.
        #expect(passes(limit) == 1)
        #expect(passes(limit) == 0)
        #expect(passes(0) == 1)
        #expect(passes(limit - 1) == 1)
        #expect(passes(limit) == 0)
    }

    @Test func callsFromManyThreadsGiveOneSpelling() throws {
        try make("Photos")
        try make("Photos/Winter")
        let mount = mount
        let wrong = Locked(0)
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            if index % 7 == 0 { FolderSpelling.forgetAll() }
            let given = index % 2 == 0 ? "photos/winter" : "PHOTOS/WINTER"
            let key = FolderSpelling.keyPath(ofRelative: given, belowMount: mount)
            if Array(key.utf8) != Array("Photos/Winter".utf8) { wrong.withLock { $0 += 1 } }
        }
        #expect(wrong.value == 0)
    }

    // MARK: A listing that does not name the folder once

    @Test func noEntryIsListedOnceMoreThenKeptAsGiven() throws {
        try make("Photos")
        try list(["": []])
        // Two passes at once (the folder may be in the middle of a rename), then the spelling given.
        #expect(spell("PHOTOS") == Spelled("PHOTOS", passes: 2))
        #expect(spell("PHOTOS") == Spelled("PHOTOS", passes: 0))
    }

    @Test func entryListedAtTheSecondPassIsUsed() throws {
        try make("Photos")
        let photos = try inode("Photos")
        let root = try inode("")
        let asked = Locked(0)
        FolderSpelling.setListingForTesting { directory in
            guard (try? Self.inode(at: directory)) == root else { return nil }
            let pass = asked.withLock { count in
                count += 1
                return count
            }
            return pass == 1 ? [] : [(photos, true, Array("Photos".utf8))]
        }
        #expect(spell("PHOTOS") == Spelled("Photos", passes: 2))
        #expect(spell("PHOTOS") == Spelled("Photos", passes: 0))
    }

    @Test func twoEntriesKeepTheGivenSpelling() throws {
        try make("Photos")
        // Both names open the folder: only their number says that neither can be trusted.
        try list(["": [(try inode("Photos"), true, bytes("Photos")), (try inode("Photos"), true, bytes("PHOTOS"))]])
        #expect(spell("photos") == Spelled("photos", passes: 2))
        #expect(spell("photos") == Spelled("photos", passes: 0))
    }

    @Test func fileEntryWithTheInodeIsIgnored() throws {
        try make("Photos")
        let photos = try inode("Photos")
        // On FAT and exFAT an empty file's inode is made up: it can be a folder's.
        try list(["": [(photos, false, bytes("PHOTOS")), (photos, true, bytes("Photos"))]])
        #expect(spell("photos") == Spelled("Photos", passes: 1))

        FolderSpelling.forgetAll()
        try list(["": [(photos, false, bytes("PHOTOS"))]])
        #expect(spell("photos") == Spelled("photos", passes: 2))
    }

    @Test func dotEntriesAreNeverMatched() throws {
        try make("Photos")
        let photos = try inode("Photos")
        try list(["": [(photos, true, bytes(".")), (photos, true, bytes("..")), (photos, true, bytes("Photos"))]])
        #expect(spell("photos") == Spelled("Photos", passes: 1))

        FolderSpelling.forgetAll()
        try list(["": [(photos, true, bytes(".")), (photos, true, bytes(".."))]])
        #expect(spell("photos") == Spelled("photos", passes: 2))
    }

    // MARK: A listed name that cannot be the key

    @Test func listedNameThatLeadsElsewhereIsRefused() throws {
        try make("Photos")
        try make("Other")
        try Data().write(to: URL(fileURLWithPath: mount + "/File"))
        let photos = try inode("Photos")
        // The listed name opens another folder (FAT twins), a file, or nothing (a name FAT lists
        // and cannot open): the folder keeps the spelling given, and that is remembered.
        for name in ["Other", "File", "Missing"] {
            FolderSpelling.forgetAll()
            try list(["": [(photos, true, bytes(name))]])
            #expect(spell("photos") == Spelled("photos", passes: 1), "listed \(name)")
            #expect(spell("photos") == Spelled("photos", passes: 0), "listed \(name)")
        }
    }

    @Test func listedNameThatIsNotUTF8IsRefused() throws {
        try make("Photos")
        try list(["": [(try inode("Photos"), true, [0x50, 0xFF, 0x6F])]])
        #expect(spell("photos") == Spelled("photos", passes: 1))
        #expect(spell("photos") == Spelled("photos", passes: 0))
    }

    /// A name with "/" or a zero byte in it names no entry of its parent, even when `lstat`
    /// (which reads it as a path, up to the zero) finds the folder through it.
    @Test func listedNameThatIsNoNameIsRefused() throws {
        try make("Photos")
        try make("Photos/Winter")
        let photos = try inode("Photos")
        for name in [bytes("Photos/."), bytes("Photos") + [0] + bytes("x"), []] {
            FolderSpelling.forgetAll()
            try list(["": [(photos, true, name)]])
            #expect(spell("photos/winter") == Spelled("photos/Winter", passes: 2), "listed \(name)")
        }
    }

    // MARK: Folders that are not looked for

    @Test func inodeThatIsNotRealMakesNoPass() throws {
        // The sealed system volume numbers its folders above 4,294,967,295, and ignores case.
        let share = try Self.inode(at: "/usr/SHARE")
        let man = try Self.inode(at: "/usr/SHARE/MAN")
        try #require(share > UInt64(UInt32.max) && man > UInt64(UInt32.max))
        // Even a listing that names them is not read.
        Self.list([
            try Self.inode(at: "/usr"): [(share, true, bytes("share"))],
            share: [(man, true, bytes("man"))],
        ])
        #expect(spell("SHARE/MAN", below: "/usr") == Spelled("SHARE/MAN", passes: 0))
    }

    @Test func folderOnAnotherDeviceLeavesTheRestAsGiven() throws {
        // Another volume is mounted there: its inodes are not those of the volume asked about.
        var above = stat()
        var mounted = stat()
        try #require(lstat("/System/Volumes", &above) == 0 && lstat("/System/Volumes/PREBOOT", &mounted) == 0)
        try #require(above.st_dev != mounted.st_dev && (1...UInt64(UInt32.max)).contains(UInt64(mounted.st_ino)))
        Self.list([UInt64(above.st_ino): [(UInt64(mounted.st_ino), true, bytes("Preboot"))]])
        #expect(spell("PREBOOT/below", below: "/System/Volumes") == Spelled("PREBOOT/below", passes: 0))
    }

    @Test func missingComponentLeavesTheRestAsGiven() throws {
        try make("Photos")
        try make("Photos/Winter")
        #expect(spell("photos/GONE/winter/x") == Spelled("Photos/GONE/winter/x", passes: 1))
        #expect(spell("GONE/photos") == Spelled("GONE/photos", passes: 0))
        #expect(spell("photos/winter/GONE") == Spelled("Photos/Winter/GONE", passes: 1))
    }

    @Test func componentThatIsNotAFolderLeavesTheRestAsGiven() throws {
        try make("Photos")
        try make("Photos/Winter")
        try Data().write(to: URL(fileURLWithPath: mount + "/Photos/File"))
        try #require(symlink(mount + "/Photos/Winter", mount + "/Photos/Link") == 0)
        #expect(spell("photos/FILE/x") == Spelled("Photos/FILE/x", passes: 1))
        // A link is not the folder it leads to: `realpath` has resolved every link before.
        #expect(spell("photos/LINK") == Spelled("Photos/LINK", passes: 0))
    }

    @Test func parentThatCannotBeOpenedStoresNothing() throws {
        try make("Locked")
        try make("Locked/Child")
        // Searchable, not readable: the child is found, its parent cannot be listed.
        try #require(chmod(mount + "/Locked", 0o311) == 0)
        defer { chmod(mount + "/Locked", 0o755) }
        #expect(spell("locked/CHILD") == Spelled("Locked/CHILD", passes: 2))

        // Nothing was remembered for the child: once its parent opens, it is listed.
        try #require(chmod(mount + "/Locked", 0o755) == 0)
        #expect(spell("locked/CHILD") == Spelled("Locked/Child", passes: 1))
    }

    // MARK: The path given

    @Test func emptyPathAndMissingMount() throws {
        try make("Photos")
        #expect(spell("") == Spelled("", passes: 0))
        #expect(spell("photos", below: mount + "/Missing") == Spelled("photos", passes: 0))
        #expect(spell("photos") == Spelled("Photos", passes: 1))
    }

    /// The startup disk's root is "/": a folder below it is "/private", never "//private". (The
    /// first name below "/" is not what this test is about: the listing of "/" does not give
    /// "private" the inode `lstat` gives.)
    @Test func rootSlashJoinsWithoutDoubling() throws {
        let asked = Locked<[String]>([])
        FolderSpelling.setListingForTesting { directory in
            asked.withLock { $0.append(directory) }
            return nil
        }
        let key = FolderSpelling.keyPath(ofRelative: "PRIVATE/TMP", belowMount: "/")
        #expect(Set(asked.value) == ["/", "/PRIVATE"])
        #expect(bytes(key).suffix(4) == bytes("/tmp"))
    }

    /// Slashes given in a row name no folder between them: they are kept, and cost nothing.
    @Test func emptyComponentsAreKeptAsGiven() throws {
        try make("Photos")
        try make("Photos/Winter")
        #expect(spell("photos//winter") == Spelled("Photos//Winter", passes: 2))
    }
}
