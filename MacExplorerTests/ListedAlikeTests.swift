import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

extension FolderSpellingTests {
    /// Folders listed alike (rule B14). On exFAT two folders of one parent can be listed with
    /// identical bytes: "\u{3AC}x", then, in another mount session, "\u{1F71}x". In the session
    /// the second is made in, every spelling reaches the second; in later sessions every
    /// spelling reaches the first. So the two have one key, each in its own sessions. A row
    /// with a mark is kept from the other one by its mark. A row without a mark (from before
    /// schema 5, or cleared when its folder was seen gone) was given to whichever was opened
    /// first: the newer folder showed the older one's choices [measured: known/impl/wp7,
    /// `mxspike-wp7-twins.sh old`]. Such a folder is never given a row without a mark: it shows
    /// the defaults, and a choice made in it replaces the row.
    ///
    /// The scratch folder stands for the mount point of a listed volume: a folder's key is its
    /// path below it. Its volume (APFS) lists every name once, so two entries with one name are
    /// modelled through `FolderSpelling.setListingForTesting`.
    ///
    /// Inside `FolderSpellingTests`, to run in turn with the other tests that set a listing
    /// model (see `ListedIdentityTests`). A test here sets one without suspending and lets go
    /// of it itself.
    @Suite("Folders listed alike")
    @MainActor
    struct ListedAlikeTests {
        let scratch: Scratch
        /// The scratch folder, as `realpath` spells it: the mount point.
        let mount: String
        let volume = "LISTED"

        init() throws {
            scratch = try Scratch()
            mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        }

        // MARK: Helpers

        private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

        /// Makes the folder with exactly these bytes as its name (Foundation would decompose them).
        private func make(_ relative: String) throws {
            try #require(mkdir(mount + "/" + relative, 0o755) == 0, "mkdir \(relative): errno \(errno)")
        }

        private func make(_ relatives: [String]) throws {
            for relative in relatives { try make(relative) }
        }

        /// The inode of the folder at `relative` ("" for the mount point), a real one (at most
        /// `UInt32.max`) as every folder's is on FAT and exFAT.
        private func inode(_ relative: String) throws -> UInt64 {
            var info = stat()
            let path = relative.isEmpty ? mount : mount + "/" + relative
            try #require(lstat(path, &info) == 0, "lstat \(relative): errno \(errno)")
            try #require(FolderIdentity.isRealInode(UInt64(info.st_ino)), "the scratch volume's inodes are above UInt32.max")
            return UInt64(info.st_ino)
        }

        /// The folder at `relative` as its parent lists it beside a twin: two folder entries
        /// with the same bytes for a name, the folder's own and another folder's.
        private func twins(_ relative: String) throws -> [Listed] {
            let name = bytes(FolderPath.lastComponent(of: relative))
            let own = try inode(relative)
            return [(own, true, name), (own + 1_000_000, true, name)]
        }

        /// Runs `body` on a volume that lists the folders named (below the mount point, "" for
        /// itself) as given and every other folder as it is, then lets go of the model.
        private func listing(_ listings: [String: [Listed]], during body: () throws -> Void) throws {
            var byInode: [UInt64: [Listed]] = [:]
            for (relative, entries) in listings { byInode[try inode(relative)] = entries }
            Self.list(byInode)
            defer { FolderSpelling.setListingForTesting(nil) }
            try body()
        }

        private nonisolated static func list(_ byInode: [UInt64: [Listed]]) {
            FolderSpelling.setListingForTesting { directory in
                var info = stat()
                return lstat(directory, &info) == 0 ? byInode[UInt64(info.st_ino)] : nil
            }
        }

        private func alike(_ relative: String) -> Bool {
            FolderSpelling.isListedAlike(relative: relative, belowMount: mount)
        }

        /// Listing passes: those made to spell a key, and those made to tell whether a folder
        /// is listed alike.
        nonisolated struct Passes: Equatable, CustomStringConvertible {
            var spelling = 0
            var alike = 0

            static let none = Passes()

            var description: String { "\(spelling) to spell, \(alike) to tell folders listed alike" }
        }

        private func passes(during body: () throws -> Void) rethrows -> Passes {
            let spelling = FolderSpelling.passCountForTesting
            let alike = FolderSpelling.alikePassCountForTesting
            try body()
            return Passes(
                spelling: FolderSpelling.passCountForTesting - spelling,
                alike: FolderSpelling.alikePassCountForTesting - alike)
        }

        /// The passes it takes to tell whether `relative` is listed alike.
        private func passesToAsk(_ relative: String) -> Passes {
            passes { _ = alike(relative) }
        }

        /// The passes it takes to spell the key of `relative`.
        private func passesToSpell(_ relative: String) -> Passes {
            passes { _ = FolderSpelling.keyPath(ofRelative: relative, belowMount: mount) }
        }

        /// What `folder` reads from `store`, and the listing passes the read took.
        private func read(_ store: FolderSettingsStore, _ folder: FolderIdentity) -> (overrides: FolderViewOverrides, passes: Passes) {
            var overrides = FolderViewOverrides()
            let counted = passes { overrides = store.overrides(for: folder) }
            return (overrides, counted)
        }

        /// The folder at `relative` as a window on a listed volume mounted at the scratch
        /// folder knows it: keyed by its path below the mount point, a row's mark compared with
        /// its inode. `inode`: one that identifies nothing, in place of the folder's own.
        /// `foundAs`: how `realpath` spells the folder now, when not as its key.
        private func listed(_ relative: String, inode: UInt64? = nil, foundAs found: String? = nil) throws -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: volume, path: relative),
                url: URL(fileURLWithPath: mount + "/" + relative, isDirectory: true), inode: try inode ?? self.inode(relative),
                volumeRootPath: mount, supportsPersistentIDs: false, keyedByListing: true, foundPath: found)
        }

        /// The same folder as an identity built without looking knows it (a network share, the
        /// tests of earlier rounds): given a row by path alone.
        private func unlisted(_ relative: String) throws -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: volume, path: relative),
                url: URL(fileURLWithPath: mount + "/" + relative, isDirectory: true), inode: try inode(relative),
                volumeRootPath: mount, supportsPersistentIDs: false)
        }

        private func openStore() throws -> FolderSettingsStore {
            try FolderSettingsStore(databaseURL: scratch.databaseURL)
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

        /// Raw SQLite on a connection of its own: every column of every row, as text ("NULL"
        /// for a null).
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

        /// Every `folder_views` row, by path.
        private func rows() throws -> [Row] {
            try table("SELECT path, settings, made_for, inode FROM folder_views ORDER BY path").map {
                Row(path: $0[0], settings: $0[1], madeFor: Int64($0[2]), inode: Int64($0[3]))
            }
        }

        /// Everything the file holds, paths byte for byte, to tell that nothing at all was written.
        private func snapshot() throws -> [[String]] {
            try table("SELECT hex(path), * FROM folder_views ORDER BY id")
        }

        /// A row written behind the store's back, keyed by path, with the mark given (nil: a
        /// row from before schema 5, or one whose folder was seen gone). `inode`: a row as
        /// version 1 wrote it on such a volume, with an inode that means nothing.
        private func insert(_ relative: String, _ settings: String, madeFor: Int64?, inode: Int64? = nil) throws {
            _ = try table(
                """
                INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
                VALUES ('\(volume)', \(inode.map(String.init) ?? "NULL"), '\(relative)', '\(settings)', 1,
                    \(madeFor.map(String.init) ?? "NULL"))
                """)
        }

        private let text15 = #"{"textSize":15}"#
        private let thumbnails = #"{"layout":"thumbnails"}"#
        private let width640 = #"{"windowWidth":640}"#
        private let text15Width640 = #"{"textSize":15,"windowWidth":640}"#

        private var thumbnailsOnly: FolderViewOverrides {
            var record = FolderViewOverrides()
            record.layout = .thumbnails
            return record
        }

        // MARK: The question

        @Test func nameListedOnTwoFolderEntriesIsListedAlike() throws {
            try make(["t", "t/X", "t/X/sub", "t/Y"])
            // The volume's own listing: every name once.
            #expect(!alike("t/X"))
            #expect(!alike("t/X/sub"))

            try listing(["t": try twins("t/X") + [(try inode("t/Y"), true, bytes("Y"))]]) {
                #expect(alike("t/X"))
                // Its neighbour's name is listed once: another name listed twice is not its own.
                #expect(!alike("t/Y"))
                #expect(!alike("t"))
            }
        }

        @Test func nameAboveListedTwiceIsListedAlike() throws {
            try make(["t", "t/X", "t/X/sub", "t/X/sub/deep", "u"])
            // Every folder below a name listed twice: its path leads through that name.
            try listing(["t": try twins("t/X")]) {
                #expect(alike("t/X/sub"))
                #expect(alike("t/X/sub/deep"))
                #expect(!alike("t"))
            }
            // The first name below the mount point too.
            try listing(["": try twins("t") + [(try inode("u"), true, bytes("u"))]]) {
                #expect(alike("t"))
                #expect(alike("t/X/sub/deep"))
                #expect(!alike("u"))
            }
        }

        /// Only folder entries count, "." and ".." left out, and names are compared byte for
        /// byte: a composed and a decomposed name are two names.
        @Test func secondEntryThatIsNoFolderOfThatNameIsNotListedAlike() throws {
            try make(["t", "t/X", "t/Pe\u{301}"])
            let x = try inode("t/X")
            let p = try inode("t/Pe\u{301}")
            // On FAT and exFAT a file and a folder of one parent can be listed alike as well.
            try listing(["t": [(x, true, bytes("X")), (x + 1, false, bytes("X"))]]) { #expect(!alike("t/X")) }
            try listing(["t": [(x, true, bytes("X")), (x, true, bytes(".")), (x + 1, true, bytes(".")), (x + 2, true, bytes(".."))]]) {
                #expect(!alike("t/X"))
            }
            try listing(["t": [(p, true, bytes("Pe\u{301}")), (p + 1, true, bytes("P\u{E9}"))]]) {
                #expect(!alike("t/Pe\u{301}"))
            }
            // Another case is another name too: nothing is folded.
            try listing(["t": [(x, true, bytes("X")), (x + 1, true, bytes("x"))]]) { #expect(!alike("t/X")) }
            // One folder listed under two names (a damaged volume): neither name is another folder's.
            try listing(["t": [(x, true, bytes("X")), (x, true, bytes("Y"))]]) { #expect(!alike("t/X")) }
        }

        /// A listing that cannot be read to its end could hide the second entry: the folder is
        /// taken as listed alike. A loss, never another folder's settings.
        @Test func parentThatCannotBeReadIsListedAlike() throws {
            try make(["Locked", "Locked/Child", "Locked/Child/sub"])
            // Searchable, not readable: the child is found, its parent cannot be listed.
            try #require(chmod(mount + "/Locked", 0o311) == 0)
            defer { chmod(mount + "/Locked", 0o755) }
            #expect(alike("Locked/Child"))
            #expect(alike("Locked/Child/sub"))
            #expect(!alike("Locked"))

            try #require(chmod(mount + "/Locked", 0o755) == 0)
            #expect(!alike("Locked/Child"))
        }

        /// A name that leads to no folder of the volume ends the walk: the answer is what the
        /// names above it gave. A folder that is away (in a Trash) is so given a row by path, as
        /// before.
        @Test func missingComponentAnswersWhatTheNamesAboveGave() throws {
            try make(["t", "t/X"])
            try Data().write(to: URL(fileURLWithPath: mount + "/t/File"))
            try #require(symlink(mount + "/t/X", mount + "/t/Link") == 0)
            let gone: [Listed] = [(77, true, bytes("GONE")), (78, true, bytes("GONE"))]
            let file: [Listed] = [(77, true, bytes("File")), (78, true, bytes("File"))]
            let link: [Listed] = [(77, true, bytes("Link")), (78, true, bytes("Link"))]
            // Whatever the listing says of the name: nothing is there to be listed alike.
            try listing(["t": gone + file + link]) {
                for relative in ["t/GONE", "t/GONE/deeper", "t/File", "t/File/x", "t/Link", "t/Link/x", "GONE/t"] {
                    #expect(!alike(relative), "\(relative)")
                }
                // The parent of a name that is not there is not read.
                #expect(passesToAsk("t/GONE/deeper") == Passes(alike: 1))
                #expect(passesToAsk("GONE/t") == .none)
            }
            // A name above it listed twice was told before the walk ended.
            try listing(["": try twins("t")]) {
                for relative in ["t/GONE", "t/GONE/deeper", "t/File/x", "t/Link"] { #expect(alike(relative), "\(relative)") }
            }
        }

        @Test func folderOnAnotherDeviceEndsTheWalk() throws {
            // Another volume is mounted there: its names are not this volume's to list.
            var above = stat()
            var mounted = stat()
            try #require(lstat("/System/Volumes", &above) == 0 && lstat("/System/Volumes/Preboot", &mounted) == 0)
            try #require(above.st_dev != mounted.st_dev)
            let preboot = UInt64(mounted.st_ino)
            Self.list([UInt64(above.st_ino): [(preboot, true, bytes("Preboot")), (preboot + 1, true, bytes("Preboot"))]])
            defer { FolderSpelling.setListingForTesting(nil) }
            var answer = true
            let counted = passes { answer = FolderSpelling.isListedAlike(relative: "Preboot/below", belowMount: "/System/Volumes") }
            #expect(!answer)
            #expect(counted == .none)
        }

        /// Nothing is remembered: each call reads the listings again, one pass per name. The
        /// names remembered for keys (`keyPath`) are neither used nor changed.
        @Test func everyCallListsAgainAndTheSpellingTableIsLeftAlone() throws {
            try make(["Photos", "Photos/Winter"])
            FolderSpelling.forgetAll()
            #expect(passesToAsk("photos/winter") == Passes(alike: 2))
            #expect(passesToAsk("photos/winter") == Passes(alike: 2))
            // The key's own passes are still to be made, and are then remembered as before.
            #expect(passesToSpell("photos/winter") == Passes(spelling: 2))
            #expect(passesToSpell("photos/winter") == .none)
            #expect(passesToAsk("photos/winter") == Passes(alike: 2))
            #expect(passesToSpell("photos/winter") == .none)
        }

        /// A folder whose inode identifies nothing (an exFAT folder without a cluster) cannot be
        /// told from the other entries of its parent's listing. Any name listed twice there may
        /// be its own.
        @Test func inodeThatIsNotRealIsListedAlikeWhereAnyNameIsListedTwice() throws {
            // The sealed system volume numbers its folders above 4,294,967,295.
            var usr = stat()
            var share = stat()
            try #require(lstat("/usr", &usr) == 0 && lstat("/usr/share", &share) == 0)
            try #require(!FolderIdentity.isRealInode(UInt64(share.st_ino)))
            func asked() -> Bool { FolderSpelling.isListedAlike(relative: "share", belowMount: "/usr") }
            defer { FolderSpelling.setListingForTesting(nil) }
            // As the volume lists it: every name once.
            #expect(!asked())
            Self.list([UInt64(usr.st_ino): [(5, true, bytes("a")), (6, true, bytes("a")), (7, true, bytes("share"))]])
            #expect(asked())
            Self.list([
                UInt64(usr.st_ino): [
                    (5, true, bytes("a")), (6, false, bytes("a")), (7, true, bytes(".")), (8, true, bytes(".")),
                    (9, true, bytes("share")),
                ]
            ])
            #expect(!asked())
        }

        /// The same for a folder its parent's listing does not name by its inode (the listing
        /// was read while the folder was renamed or moved, or the volume numbers its entries
        /// otherwise): its names cannot be picked out, so any name listed twice may be its own.
        @Test func folderItsParentDoesNotNameIsListedAlikeWhereAnyNameIsListedTwice() throws {
            try make(["t", "t/X"])
            let x = try inode("t/X")
            try listing(["t": [(x + 1, true, bytes("a")), (x + 2, true, bytes("a"))]]) { #expect(alike("t/X")) }
            try listing(["t": [(x + 1, true, bytes("X")), (x + 2, true, bytes("X"))]]) { #expect(alike("t/X")) }
            try listing(["t": [(x + 1, true, bytes("a")), (x + 2, false, bytes("a")), (x + 3, true, bytes("X"))]]) {
                #expect(!alike("t/X"))
            }
            try listing(["t": []]) { #expect(!alike("t/X")) }
            // Named by its inode: another name listed twice is not its own.
            try listing(["t": [(x, true, bytes("X")), (x + 1, true, bytes("a")), (x + 2, true, bytes("a"))]]) {
                #expect(!alike("t/X"))
            }
        }

        /// The volume's root has no name: never listed alike. A mount point that cannot be looked
        /// at (the volume going away between `resolve` and a read) tells nothing, as a parent
        /// that cannot be read: yes, as every other "cannot tell" [review F7]. Answered no, a row
        /// without a mark was given, for display, to a folder that may be listed alike.
        @Test func emptyPathAndMissingMount() throws {
            try make(["t"])
            try listing(["": try twins("t")]) {
                #expect(!alike(""))
                #expect(passesToAsk("") == .none)
                var answer = false
                let counted = passes { answer = FolderSpelling.isListedAlike(relative: "t", belowMount: mount + "/Missing") }
                #expect(answer)
                #expect(counted == .none)
                #expect(!FolderSpelling.isListedAlike(relative: "", belowMount: mount + "/Missing"))
                #expect(alike("t"))
            }
        }

        /// The startup disk's root is "/": a folder below it is "/private", never "//private".
        @Test func rootSlashJoinsWithoutDoubling() throws {
            let asked = Locked<[String]>([])
            FolderSpelling.setListingForTesting { directory in
                asked.withLock { $0.append(directory) }
                return nil
            }
            defer { FolderSpelling.setListingForTesting(nil) }
            #expect(!FolderSpelling.isListedAlike(relative: "private/tmp", belowMount: "/"))
            // Other tests' scans ask from their own threads meanwhile: these two are among the answers.
            #expect(Set(asked.value).isSuperset(of: ["/", "/private"]))
            #expect(!asked.value.contains { $0.hasPrefix("//") })
        }

        // MARK: The identity

        @Test func identityAsksForItsPathBelowTheMountPoint() throws {
            try make(["t", "t/X"])
            let x = try listed("t/X")
            let blind = try unlisted("t/X")
            let persistent = FolderIdentity(
                key: x.key, url: x.url, inode: x.inode, volumeRootPath: mount, supportsPersistentIDs: true, keyedByListing: true)
            let nothing = try listed("t/X", inode: 0)
            #expect(!x.isListedAlike)
            try listing(["t": try twins("t/X")]) {
                var answers: [Bool] = []
                var counted = passes { answers.append(x.isListedAlike) }
                #expect(answers == [true])
                #expect(counted == Passes(alike: 2))
                // An inode that identifies nothing: asked all the same (the walk looks for itself).
                #expect(nothing.isListedAlike)
                // Nothing is compared for these: never asked, never listed alike.
                counted = passes { answers = [blind.isListedAlike, persistent.isListedAlike] }
                #expect(answers == [false, false])
                #expect(counted == .none)
            }
        }

        // MARK: Reading (B14a)

        /// The measured fault: the newer of two folders listed alike was given the older one's
        /// row. Listed alike by its own name, or by a name above it.
        @Test(arguments: [false, true])
        func rowWithoutAMarkIsRefusedToAFolderListedAlike(above: Bool) throws {
            try make(["t", "t/X"])
            let x = try listed("t/X")
            let store = try openStore()
            try insert("t/X", text15, madeFor: nil)  // a row from before
            let before = try snapshot()
            let listings = try (above ? ["": twins("t")] : ["t": twins("t/X")])
            try listing(listings) {
                #expect(store.overrides(for: x).isEmpty)
                #expect(store.settings(for: x) == .defaults)
                #expect(store.overrides(for: x).isEmpty)  // the refusal, read again
                // Nothing was written: the row is not made this folder's own.
                let after = try snapshot()
                #expect(after == before)
            }
            store.close()
            try listing(listings) {
                let relaunched = try openStore()
                #expect(relaunched.overrides(for: x).isEmpty)
                #expect(try snapshot() == before)
                relaunched.close()
            }

            // Listed once (the other folder is gone): the row is the folder's by path, as
            // before, and becomes its own.
            let later = try openStore()
            #expect(later.overrides(for: x).textSize == 15)
            #expect(try rows() == [Row(path: "t/X", settings: text15, madeFor: Int64(x.inode))])
        }

        /// A folder whose inode identifies nothing is given only a row without a mark (B5): not
        /// even that one when it is listed alike.
        @Test func inodeThatIdentifiesNothingIsRefusedARowWithoutAMarkWhenListedAlike() throws {
            try make(["t", "t/X"])
            let x = try listed("t/X", inode: 0)
            let store = try openStore()
            try insert("t/X", text15, madeFor: nil)
            let before = try snapshot()
            try listing(["t": try twins("t/X")]) {
                #expect(store.overrides(for: x).isEmpty)
                let after = try snapshot()
                #expect(after == before)
            }
            store.discardCache()
            #expect(store.overrides(for: x).textSize == 15)
            #expect(try snapshot() == before)  // given by path, never marked
        }

        /// A row with a mark follows its mark, listed alike or not: that is what keeps two such
        /// folders apart once each has chosen. And the listings are read only when a row
        /// without a mark is about to be given through a folder found on a listed volume: every
        /// other read costs no pass.
        @Test func noListingPassUnlessARowWithoutAMarkIsAboutToBeGiven() throws {
            try make(["t", "t/X", "t/Y", "t/Z", "t/W"])
            let (x, y, z, w) = try (listed("t/X"), listed("t/Y"), listed("t/Z", foundAs: "t/z"), listed("t/W"))
            let store = try openStore()
            store.update(x) { $0.textSize = 15 }  // its own, marked
            try #require(y.inode != 77)
            try insert("t/Y", text15, madeFor: 77)  // another folder's
            try insert("t/W", text15, madeFor: nil)  // a row from before
            let before = try snapshot()

            let all = try twins("t/X") + twins("t/Y") + twins("t/Z") + twins("t/W")
            let blind = try unlisted("t/W")
            try listing(["t": all]) {
                store.discardCache()
                // Its own mark: given.
                var got = read(store, x)
                #expect(got.overrides.textSize == 15)
                #expect(got.passes == .none)
                // Another folder's mark: refused, as for any folder.
                got = read(store, y)
                #expect(got.overrides.isEmpty)
                #expect(got.passes == .none)
                // No row, at its key or under another spelling.
                got = read(store, z)
                #expect(got.overrides.isEmpty)
                #expect(got.passes == .none)
                // A row without a mark: one pass per name of the path, once.
                got = read(store, w)
                #expect(got.overrides.isEmpty)
                #expect(got.passes == Passes(alike: 2))
                got = read(store, w)
                #expect(got.overrides.isEmpty)
                #expect(got.passes == .none)
                // An identity built without looking is given the row by path alone.
                got = read(store, blind)
                #expect(got.overrides.textSize == 15)
                #expect(got.passes == .none)
                let after = try snapshot()
                #expect(after == before)
            }

            // Listed once: asked too (that is how it is known), then the row has a mark.
            store.discardCache()
            var got = read(store, w)
            #expect(got.overrides.textSize == 15)
            #expect(got.passes == Passes(alike: 2))
            store.discardCache()
            got = read(store, w)
            #expect(got.overrides.textSize == 15)
            #expect(got.passes == .none)
            #expect(try rows().map(\.madeFor) == [Int64(w.inode), Int64(x.inode), 77])
        }

        /// The folder is away (in a Trash, say): nothing at its path can be listed alike, and
        /// its row is given by path without becoming its own, as before (B4). Not when a name
        /// above it is listed twice.
        @Test func folderThatIsAwayIsStillGivenARowWithoutAMark() throws {
            try make(["t", "t/X"])
            let x = try listed("t/X")
            let store = try openStore()
            try insert("t/X", text15, madeFor: nil)
            let before = try snapshot()
            try #require(rmdir(mount + "/t/X") == 0)
            try listing(["t": [(x.inode, true, bytes("X")), (x.inode + 1, true, bytes("X"))]]) {
                #expect(store.overrides(for: x).textSize == 15)
            }
            store.discardCache()
            try listing(["": try twins("t")]) {
                #expect(store.overrides(for: x).isEmpty)
            }
            #expect(try snapshot() == before)
        }

        // MARK: Writing (B14a)

        @Test func choiceInAFolderListedAlikeReplacesRowAndMark() throws {
            try make(["t", "t/X"])
            let x = try listed("t/X")
            let store = try openStore()
            try insert("t/X", text15Width640, madeFor: nil)
            try listing(["t": try twins("t/X")]) {
                #expect(store.overrides(for: x).isEmpty)
                store.update(x) { $0.layout = .thumbnails }
                // Nothing of the row without a mark is left: not its options, not its window size.
                let replaced = try rows()
                #expect(replaced == [Row(path: "t/X", settings: thumbnails, madeFor: Int64(x.inode))])
                #expect(store.overrides(for: x) == thumbnailsOnly)
                // Its own now: given at every later read, and removed by its Restore to Defaults.
                store.discardCache()
                let got = read(store, x)
                #expect(got.overrides == thumbnailsOnly)
                #expect(got.passes == .none)
                store.set(FolderViewOverrides(), for: x)
                let restored = try rows()
                #expect(restored.isEmpty)
            }
        }

        @Test func restoreInAFolderListedAlikeLeavesARowWithoutAMark() throws {
            try make(["t", "t/X"])
            let x = try listed("t/X")
            let store = try openStore()
            try insert("t/X", text15, madeFor: nil)
            let before = try snapshot()
            try listing(["t": try twins("t/X")]) {
                // Asked without reading first: nothing told the store that the row was refused.
                store.set(FolderViewOverrides(), for: x)
                var after = try snapshot()
                #expect(after == before)
                #expect(store.overrides(for: x).isEmpty)
                store.set(FolderViewOverrides(), for: x)
                after = try snapshot()
                #expect(after == before)
            }
            // Listed once: the row without a mark is the folder's by path, and goes, as before.
            store.set(FolderViewOverrides(), for: x)
            #expect(try rows().isEmpty)
        }

        /// A row version 1 wrote with an inode, on a volume keyed by path: found by path
        /// whatever that inode, as before, so it is a row without a mark like any other.
        @Test func versionOneRowIsRefusedAndLeftAsItIs() throws {
            try make(["t", "t/X"])
            let x = try listed("t/X")
            let store = try openStore()
            try insert("t/X", thumbnails, madeFor: nil, inode: 3)
            let before = try snapshot()
            try listing(["t": try twins("t/X")]) {
                #expect(store.overrides(for: x).isEmpty)
                // Not made path-only, not marked: it is not this folder's to touch.
                let after = try snapshot()
                #expect(after == before)
                let left = try rows()
                #expect(left == [Row(path: "t/X", settings: thumbnails, madeFor: nil, inode: 3)])
            }
            store.discardCache()
            #expect(store.overrides(for: x).layout == .thumbnails)
            #expect(try rows() == [Row(path: "t/X", settings: thumbnails, madeFor: Int64(x.inode))])
        }

        /// The rows a build from before the listed spelling left under another spelling of the
        /// path (the kernel's, or the composed form): their paths lead to this folder now, in
        /// this mount session, and that proves nothing for a folder listed alike.
        @Test func legacyCandidatesAreNotGivenToAFolderListedAlike() throws {
            try make(["t", "t/Photos", "t/Pe\u{301}", "t/Music"])
            let photos = try listed("t/Photos", foundAs: "t/photos")
            let composed = try listed("t/Pe\u{301}")
            let music = try listed("t/Music", foundAs: "t/music")
            let store = try openStore()
            try insert("t/photos", text15, madeFor: nil)
            try insert("t/P\u{E9}", thumbnails, madeFor: nil)
            try insert("t/music", width640, madeFor: Int64(music.inode))
            let before = try snapshot()
            let all = try twins("t/Photos") + twins("t/Pe\u{301}") + twins("t/Music")
            try listing(["t": all]) {
                var got = read(store, photos)
                #expect(got.overrides.isEmpty)
                #expect(got.passes == Passes(alike: 2))
                #expect(store.overrides(for: composed).isEmpty)
                // Left where they are.
                let after = try snapshot()
                #expect(after == before)
                // A row with the folder's own mark is its own under any spelling: moved to its
                // key, and nothing is asked.
                got = read(store, music)
                #expect(got.overrides.windowWidth == 640)
                #expect(got.passes == .none)
                let moved = try rows()
                #expect(moved.contains(Row(path: "t/Music", settings: width640, madeFor: Int64(music.inode))))
            }

            // Listed once: each row leads to its folder, and is moved to its key and marked.
            store.discardCache()
            #expect(store.overrides(for: photos).textSize == 15)
            #expect(store.overrides(for: composed).layout == .thumbnails)
            #expect(
                try table("SELECT hex(path), made_for FROM folder_views ORDER BY path") == [
                    [hex("t/Music"), String(music.inode)], [hex("t/Pe\u{301}"), String(composed.inode)],
                    [hex("t/Photos"), String(photos.inode)],
                ])
        }

        private func hex(_ path: String) -> String { path.utf8.map { String(format: "%02X", $0) }.joined() }

        /// During a batch a read writes nothing, and gives a row all the same: not this one.
        @Test func rowWithoutAMarkIsRefusedDuringABatchToo() async throws {
            try make(["t", "t/X"])
            let x = try listed("t/X")
            let store = try openStore()
            try insert("t/X", text15, madeFor: nil)
            let before = try snapshot()
            let listings = ["t": try twins("t/X")]

            let paused = ProgressCounter()
            let resume = DispatchSemaphore(value: 0)
            store.batchHooks = SettingsBatchWriter.Hooks(beforeCommit: {
                paused.add(1)
                resume.wait()
            })
            let batch = Task { try await store.applyViewOptions(FolderViewOverrides(), to: [], on: x) }
            let deadline = Date().addingTimeInterval(10)
            while paused.value < 1, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let outcome = Result {
                #expect(paused.value == 1 && store.isWritingBatch)
                try listing(listings) { #expect(store.overrides(for: x).isEmpty) }
            }
            store.batchHooks = nil
            resume.signal()
            _ = try await batch.value
            await store.waitUntilBatchesEnd()
            try outcome.get()
            #expect(try snapshot() == before)
        }

        // MARK: Apply to Subfolders (B14c)

        private func scan(_ source: FolderIdentity) throws -> SubfolderScan {
            let home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
            let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: source.path, grantedRoots: [])
            return try #require(
                SubfolderScanner.scan(
                    source: source, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
        }

        /// Every folder below a source listed alike is listed alike: its path leads through
        /// the source's name. The source is asked about once, not once per subfolder.
        @Test func scanAsksOnceAndTellsEveryTargetWhenItsSourceIsListedAlike() throws {
            try make(["Card", "Card/P", "Card/P/a", "Card/P/a/b", "Card/P/c"])
            let p = try listed("Card/P")
            var found = try scan(p)
            #expect(found.targets.count == 3)
            #expect(found.targets.allSatisfy { !$0.listedAlike })

            try listing(["Card": try twins("Card/P")]) {
                let counted = try passes { found = try scan(p) }
                #expect(counted == Passes(alike: 2))
            }
            #expect(Set(found.targets.map(\.path)) == ["Card/P/a", "Card/P/a/b", "Card/P/c"])
            #expect(found.targets.allSatisfy { $0.listedAlike })

            // A source nothing is compared for is not asked about.
            try listing(["Card": try twins("Card/P")]) {
                let blind = try unlisted("Card/P")
                let counted = try passes { found = try scan(blind) }
                #expect(counted == .none)
            }
            #expect(found.targets.count == 3)
            #expect(found.targets.allSatisfy { !$0.listedAlike && $0.madeFor == nil })
        }

        /// A fresh Apply over folders listed alike: a row without a mark at a subfolder's path
        /// is not shown to be that subfolder's, so nothing of it is kept (Apply merged its
        /// options into such a row, and the row's window size stayed with the other folder).
        /// It is removed, kept for undo, and the subfolder gets a row of its own. Undo brings
        /// it back with the mark "owner unknown" (B15j): a pair broken meanwhile cannot hand it
        /// to the folder left. A redo, which looks at no folder, leaves it and skips the
        /// subfolder. Also for a subfolder below a name listed alike.
        @Test func applySettlesRowsWithoutAMarkBelowASourceListedAlike() async throws {
            try make(["Card", "Card/P", "Card/P/a", "Card/P/a/b", "Card/P/c"])
            let store = try openStore()
            let p = try listed("Card/P")
            let (a, b, c) = try (listed("Card/P/a"), listed("Card/P/a/b"), listed("Card/P/c"))
            store.update(p) { $0.layout = .thumbnails }
            store.update(c) { $0.textSize = 11 }  // a row of its own, marked
            try insert("Card/P/a", text15Width640, madeFor: nil)
            try insert("Card/P/a/b", width640, madeFor: nil)
            let before = try rows()

            var found = SubfolderScan()
            try listing(["Card": try twins("Card/P")]) { found = try scan(p) }
            let record = try await store.applyViewOptions(store.overrides(for: p), to: found.targets, on: p)
            #expect(record.settled == 2)
            #expect(Set(record.deleted.map(\.path)) == ["Card/P/a", "Card/P/a/b"])
            #expect(record.deleted.allSatisfy { $0.madeFor == UInt64.max })
            #expect(record.inserted.count == 2 && record.replaced.count == 1)
            let own = Row(path: "Card/P", settings: thumbnails, madeFor: Int64(p.inode))
            #expect(
                try rows() == [
                    own, Row(path: "Card/P/a", settings: thumbnails, madeFor: Int64(a.inode)),
                    Row(path: "Card/P/a/b", settings: thumbnails, madeFor: Int64(b.inode)),
                    Row(path: "Card/P/c", settings: thumbnails, madeFor: Int64(c.inode)),
                ])
            // Each reads its own row, listed alike or not: it has its mark.
            try listing(["Card": try twins("Card/P")]) {
                for folder in [a, b, c] { #expect(store.overrides(for: folder) == thumbnailsOnly) }
            }

            try await store.revert(record)
            let unknown = before.map { row in
                var row = row
                if row.madeFor == nil { row.madeFor = -1 }
                return row
            }
            #expect(try rows() == unknown)
            // Refused to all, as they were while the source was listed alike.
            for folder in [a, b] { #expect(store.overrides(for: folder).isEmpty) }

            let redone = try await store.reapply(record)
            #expect(redone.settled == 0 && redone.deleted.isEmpty && redone.inserted.isEmpty)
            #expect(redone.replaced.count == 1)
            #expect(
                try rows() == [
                    own, Row(path: "Card/P/a", settings: text15Width640, madeFor: -1),
                    Row(path: "Card/P/a/b", settings: width640, madeFor: -1),
                    Row(path: "Card/P/c", settings: thumbnails, madeFor: Int64(c.inode)),
                ])
        }

        // MARK: Apply's undo after a pair broke (B15j)

        /// From the re-check (re-code F3). A subfolder listed alike (a, listed twice in P) has a
        /// row without a mark at its path: a fresh Apply settles it (B14c), kept for undo. The
        /// subfolder is then renamed y under a window: the pair is broken, and Apply's row,
        /// marked for a, goes with it. Undo puts the settled row back where the record follows
        /// it (P/y), where y is listed alone. Without a mark, y was given a row nothing showed
        /// to be its own; kept as "owner unknown" (B15j), it is refused to all.
        @Test func undoOfApplyDoesNotHandARowOfABrokenPairToTheRenamedFolder() async throws {
            try make(["Card", "Card/P", "Card/P/a"])
            let store = try openStore()
            let p = try listed("Card/P")
            let a = try listed("Card/P/a")
            store.update(p) { $0.layout = .thumbnails }
            try insert("Card/P/a", text15, madeFor: nil)
            let targets = try scan(p).targets.map { found in
                var target = found
                target.listedAlike = found.name == "a"
                return target
            }
            let record = try await store.applyViewOptions(store.overrides(for: p), to: targets, on: p)
            #expect(record.settled == 1)
            #expect(record.deleted.map(\.madeFor) == [UInt64.max])

            try #require(rename(mount + "/Card/P/a", mount + "/Card/P/y") == 0)
            let y = try listed("Card/P/y")
            try listing(["Card/P": [(a.inode, true, bytes("y")), (a.inode + 1_000_000, true, bytes("a"))]]) {
                let now = Date().timeIntervalSince1970
                store.foldersMoved(
                    [(a, y)],
                    seen: [
                        FolderSettingsStore.Departure(key: a.key, inode: a.inode, mount: mount, seenThereAt: now - 30, toldAt: now)
                    ])
            }
            #expect(store.overrides(for: y) == thumbnailsOnly, "Apply's row went with the folder")

            try await store.revert(record)
            #expect(try rows().filter { $0.path == "Card/P/y" } == [Row(path: "Card/P/y", settings: text15, madeFor: -1)])
            let shown = store.overrides(for: y)
            #expect(shown.isEmpty, "the renamed folder shows a row Apply settled: \(shown)")
        }

        /// From the re-check (re-code F3). The same row settled by Apply, then the other folder
        /// listed alike deleted while a window shows it: the pair is broken, but the row is not
        /// there to be marked (Apply removed it). Undo puts it back at a, listed alone now.
        /// Without a mark, a was given it; kept as "owner unknown" (B15j), it is refused.
        @Test func undoOfApplyAfterTheTwinWasDeletedDoesNotHandItsRowToTheOneLeft() async throws {
            try make(["Card", "Card/P", "Card/P/a"])
            let store = try openStore()
            let p = try listed("Card/P")
            let a = try listed("Card/P/a")
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: a.path)
            store.update(p) { $0.layout = .thumbnails }
            try insert("Card/P/a", text15, madeFor: nil)
            let targets = try scan(p).targets.map { found in
                var target = found
                target.listedAlike = found.name == "a"
                return target
            }
            let record = try await store.applyViewOptions(store.overrides(for: p), to: targets, on: p)
            #expect(record.settled == 1)

            // A row below a, without a mark: the mark it gets tells that the pair was found broken.
            try insert("Card/P/a/probe", width640, madeFor: nil)
            try listing(["Card/P": [(a.inode, true, bytes("a"))]]) {
                let now = Date().timeIntervalSince1970
                store.foldersGone([
                    FolderSettingsStore.Departure(
                        key: a.key, inode: a.inode + 1_000_000, mount: mount, seenThereAt: now - 30, toldAt: now, deleted: true)
                ])
            }
            #expect(try rows().filter { $0.path == "Card/P/a/probe" }.map(\.madeFor) == [-1], "the pair was found broken")
            // a stands at its path: the row marked for it keeps its mark (B15i).
            #expect(try rows().filter { $0.path == "Card/P/a" }.map(\.madeFor) == [Int64(a.inode)])

            try await store.revert(record)
            #expect(try rows().filter { $0.path == "Card/P/a" } == [Row(path: "Card/P/a", settings: text15, madeFor: -1)])
            let shown = store.overrides(for: a)
            #expect(shown.isEmpty, "the folder left shows a row Apply settled: \(shown)")
        }
    }
}
