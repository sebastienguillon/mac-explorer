import AppKit
import Darwin
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import MacExplorer

extension FolderSpellingTests {
    /// Rule B15 (addendum, section 5): a pair listed alike broken by a move or a deletion a
    /// window sees. While two folders are listed alike, B14 refuses a row without a mark at
    /// their key to both. When a window sees one of them renamed, moved, deleted or put in a
    /// Trash, the other is listed alone from then on. The rename also took the row, and the rows
    /// without a mark below it, to the moved folder's new place, where it is listed alone and
    /// was given them; after a deletion the folder left at the key was given them [verify F1 on
    /// a real exFAT image, review F1, break F1, review F5]. Nothing tells whose such a row is.
    /// So the store lists the key's parent once, after the event: when another folder entry
    /// still carries the name, every row without a mark at and below the key gets the mark
    /// "owner unknown" (made_for -1) and stays, refused to every folder.
    ///
    /// The scratch folder stands for the mount point of a listed volume. Its volume (APFS) lists
    /// every name once, so the second entry is modelled through
    /// `FolderSpelling.setListingForTesting`; the scratch volume never gives an inode twice.
    /// Windows are offscreen and take every folder as on a FAT or exFAT volume
    /// (`findsFoldersKeyedByPathForTesting`). Inside `FolderSpellingTests`, to run in turn with
    /// the other tests that set a listing model.
    @Suite("A pair listed alike broken by a move or a deletion a window sees")
    @MainActor
    struct BrokenPairTests {
        let scratch: Scratch
        /// The scratch folder, as `realpath` spells it: the mount point of the store's tests.
        let mount: String
        let volume = "LISTED"
        /// The scratch folder's key and volume as a window in the path-keyed mode finds them.
        let rootKey: String
        let windowVolume: String

        init() throws {
            scratch = try Scratch()
            mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
            let root = try #require(FolderIdentity.resolve(scratch.root, keyedByPath: true))
            rootKey = root.key.path
            windowVolume = root.key.volume
        }

        // MARK: Helpers

        private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

        private func path(_ relative: String) -> String { mount + "/" + relative }

        private func url(_ relative: String) -> URL { URL(fileURLWithPath: path(relative), isDirectory: true) }

        /// The key a window finds `relative` under.
        private func key(_ relative: String) -> String { rootKey + "/" + relative }

        /// Makes the folder with exactly these bytes as its name.
        private func make(_ relatives: String...) throws {
            for relative in relatives {
                try #require(mkdir(path(relative), 0o755) == 0, "mkdir \(relative): errno \(errno)")
            }
        }

        /// The folder at `relative` made a minute ago, as one made in an earlier mount session.
        private func backdate(_ relative: String) throws {
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: path(relative))
        }

        /// The inode of the folder at `relative`, a real one (at most `UInt32.max`) as every
        /// folder's is on FAT and exFAT.
        private func inode(_ relative: String) throws -> UInt64 {
            var info = stat()
            try #require(lstat(relative.isEmpty ? mount : path(relative), &info) == 0, "lstat \(relative): errno \(errno)")
            try #require(FolderIdentity.isRealInode(UInt64(info.st_ino)), "the scratch volume's inodes are above UInt32.max")
            return UInt64(info.st_ino)
        }

        /// The folder at `relative` as a store on a listed volume mounted at the scratch folder
        /// knows it: keyed by its path below the mount point, a row's mark compared.
        private func listed(_ relative: String, inode: UInt64? = nil) throws -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: volume, path: relative), url: url(relative), inode: try inode ?? self.inode(relative),
                volumeRootPath: mount, supportsPersistentIDs: false, keyedByListing: true)
        }

        /// The same folder as an identity built without looking knows it: given a row by path.
        private func unlisted(_ relative: String) throws -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: volume, path: relative), url: url(relative), inode: try inode(relative),
                volumeRootPath: mount, supportsPersistentIDs: false)
        }

        /// The folder at `relative` as a window in the path-keyed mode finds it.
        private func found(_ relative: String) throws -> FolderIdentity {
            let folder = try #require(FolderIdentity.resolve(url(relative), keyedByPath: true), "\(relative)")
            try #require(FolderIdentity.isRealInode(folder.inode), "the scratch volume's inodes are above UInt32.max")
            return folder
        }

        /// The folder a window would find at `relative` with this inode: the other of two
        /// folders listed alike, which the scratch volume cannot hold beside the first.
        private func found(_ relative: String, inode: UInt64) throws -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: windowVolume, path: key(relative)), url: url(relative), inode: inode,
                volumeRootPath: "/", supportsPersistentIDs: false, keyedByListing: true)
        }

        /// A listing model a test can change while it runs (folders renamed under it).
        nonisolated final class Model: Sendable {
            let byInode = Mutex<[UInt64: [Listed]]>([:])
            func set(_ value: [UInt64: [Listed]]) { byInode.withLock { $0 = value } }
        }

        /// The volume lists the folders the model knows (by inode) as it says, and every other
        /// folder as it is.
        private nonisolated static func use(_ model: Model) {
            FolderSpelling.setListingForTesting { directory in
                var info = stat()
                guard lstat(directory, &info) == 0 else { return nil }
                return model.byInode.withLock { $0[UInt64(info.st_ino)] }
            }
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

        /// The path relative to the scratch folder for a row a window wrote, as stored otherwise.
        private func relative(_ stored: String) -> String {
            stored.hasPrefix(rootKey + "/") ? String(stored.dropFirst(rootKey.count + 1)) : stored
        }

        /// The mark of every row ("NULL" for none), by path.
        private func marks() throws -> [String: String] {
            Dictionary(uniqueKeysWithValues: try table("SELECT path, made_for FROM folder_views").map { (relative($0[0]), $0[1]) })
        }

        /// The settings of every row, by path.
        private func settings() throws -> [String: String] {
            Dictionary(uniqueKeysWithValues: try table("SELECT path, settings FROM folder_views").map { (relative($0[0]), $0[1]) })
        }

        /// A row written behind the store's back, keyed by path: `path` as stored, the mark given
        /// (nil: a row from before schema 5, or one whose folder was seen gone). With `inode`: a
        /// row version 1 wrote on a volume keyed by path (an inode that means nothing there).
        private func insert(
            _ path: String, on volume: String? = nil, _ settings: String, madeFor: Int64?, inode: Int64? = nil
        ) throws {
            _ = try table(
                """
                INSERT INTO folder_views(volume, inode, path, settings, updated, made_for)
                VALUES ('\(volume ?? self.volume)', \(inode.map(String.init) ?? "NULL"), '\(path)', '\(settings)', 1,
                        \(madeFor.map(String.init) ?? "NULL"))
                """)
        }

        private func openStore() throws -> FolderSettingsStore {
            try FolderSettingsStore(databaseURL: scratch.databaseURL)
        }

        /// An offscreen window on `relative`, its folders taken as on a FAT or exFAT volume.
        private func window(_ store: FolderSettingsStore, at relative: String) async throws -> BrowserWindowController {
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            controller.findsFoldersKeyedByPathForTesting = true
            #expect(controller.navigate(to: url(relative)))
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            #expect(controller.folder?.keyedByListing == true)
            return controller
        }

        /// The window shows the folder at `relative`, watched.
        private func shows(_ controller: BrowserWindowController, _ relative: String) async -> Bool {
            let expected = path(relative)
            return await eventually { controller.folder?.path == expected && controller.isWatchingFolder && !controller.isBusy }
        }

        /// The window looks at its folder, as its watcher reporting makes it: the listing passes
        /// the look made to tell whether a pair listed alike was broken.
        private func look(_ controller: BrowserWindowController) -> Int {
            let before = FolderSpelling.leftPassCountForTesting
            controller.folderMayHaveChangedForTesting()
            return FolderSpelling.leftPassCountForTesting - before
        }

        /// The listing passes made during `body` to tell whether a pair listed alike was broken.
        private func passes(during body: () throws -> Void) rethrows -> Int {
            let before = FolderSpelling.leftPassCountForTesting
            try body()
            return FolderSpelling.leftPassCountForTesting - before
        }

        private let text15 = #"{"textSize":15}"#
        private let bySize = #"{"sortKey":"size"}"#
        private let icons32 = #"{"iconSize":32}"#
        private let thumbnails = #"{"layout":"thumbnails"}"#

        // MARK: The checkers' tests

        /// From the verification of the round (verify F1): two folders listed alike ("x" twice
        /// in "tw"); a row without a mark at "tw/x", made by an older build for the first. The
        /// second is refused it (B14). The second is renamed "y" under its window, which tells
        /// the store the move: the row must not go with it, or the second shows the first one's
        /// choices at "y" (measured on a real exFAT image with the Release build:
        /// verify/tools/mxspike-twinmove.sh B).
        @Test func twinRenamedUnderItsWindowDoesNotTakeTheOtherTwinsRow() throws {
            try make("tw", "tw/x")
            let parent = try inode("tw")
            let second = try inode("tw/x")
            let first = second + 1_000_000
            let model = Model()
            model.set([parent: [(first, true, bytes("x")), (second, true, bytes("x"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            var choice = FolderViewOverrides()
            choice.textSize = 15
            store.set(choice, for: try unlisted("tw/x"))
            let before = try listed("tw/x")
            #expect(store.overrides(for: before).isEmpty)
            try #require(rename(path("tw/x"), path("tw/y")) == 0)
            model.set([parent: [(first, true, bytes("x")), (second, true, bytes("y"))]])
            store.foldersMoved([(before, try listed("tw/y"))])
            #expect(store.overrides(for: try listed("tw/y")).isEmpty, "the second folder shows the first one's choice")
        }

        /// From the review of the round (review F1): O and N are listed alike at t/X (exFAT, N's
        /// mount session: every spelling reaches N). The rows at t/X and t/X/sub have no mark (a
        /// build from before schema 5 wrote them, for O or for N: nothing tells). B14 refuses
        /// both to N and its subfolder. N is renamed Y: the store is told t/X -> t/Y. The rows
        /// must not go with it, where N is listed alone. They stay, marked "owner unknown" (the
        /// reviewer's test expected them to stay without a mark; B15a gives them the mark).
        @Test func folderListedAlikeRenamedTakesTheRowsItWasRefused() throws {
            try make("t", "t/X", "t/X/sub")
            let n = try inode("t/X")
            let t = try inode("t")
            let store = try openStore()
            defer { store.close() }
            try insert("t/X", text15, madeFor: nil)
            try insert("t/X/sub", bySize, madeFor: nil)
            let model = Model()
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }

            let before = try listed("t/X")
            let subBefore = try listed("t/X/sub")
            // B14 holds at t/X.
            #expect(store.overrides(for: before).isEmpty)
            #expect(store.overrides(for: subBefore).isEmpty)

            // N renamed Y; the other folder is still listed X.
            try #require(Darwin.rename(path("t/X"), path("t/Y")) == 0)
            model.set([t: [(n, true, bytes("Y")), (n + 1_000_000, true, bytes("X"))]])
            let after = try listed("t/Y")
            let subAfter = try listed("t/Y/sub")
            // What a window showing N tells the store.
            store.foldersMoved([(before, after)])

            let shown = store.overrides(for: after)
            let subShown = store.overrides(for: subAfter)
            #expect(shown.isEmpty, "N shows a row it was refused: textSize \(String(describing: shown.textSize))")
            #expect(subShown.isEmpty, "N/sub shows a row it was refused: \(subShown)")
            #expect(
                try table("SELECT path, made_for FROM folder_views ORDER BY path") == [["t/X", "-1"], ["t/X/sub", "-1"]],
                "rows after the move and the reads")
        }

        /// The same through an offscreen window in the path-keyed mode (the key spelled by the
        /// listings below "/"). From the review of the round (review F1).
        @Test func folderListedAlikeRenamedUnderItsWindowTakesTheRowItWasRefused() async throws {
            try make("t", "t/X")
            let n = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let found = try #require(FolderIdentity.resolve(URL(fileURLWithPath: path("t/X")), keyedByPath: true))
            try #require(found.madeFor == Int64(n))

            let store = try openStore()
            defer { store.close() }
            try insert(found.key.path, on: found.key.volume, text15, madeFor: nil)

            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            controller.findsFoldersKeyedByPathForTesting = true
            defer { controller.close() }
            #expect(controller.navigate(to: URL(fileURLWithPath: path("t/X"), isDirectory: true)))
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            #expect(store.overrides(for: try #require(controller.folder)).isEmpty, "refused at X")

            model.set([t: [(n, true, bytes("Y")), (n + 1_000_000, true, bytes("X"))]])
            try #require(Darwin.rename(path("t/X"), path("t/Y")) == 0)
            controller.folderMayHaveChangedForTesting()
            #expect(
                await eventually {
                    controller.folder?.path == path("t/Y") && controller.isWatchingFolder && !controller.isBusy
                })
            let shown = store.overrides(for: try #require(controller.folder))
            #expect(shown.isEmpty, "the window on N shows textSize \(String(describing: shown.textSize))")
            #expect(store.settings(for: try #require(controller.folder)).textSize != 15)
        }

        // MARK: Renamed (B15a, B15b)

        /// The second of two folders listed alike renamed under its window. The rows without a
        /// mark at and below its key stay there, owner unknown. A row below with a mark goes
        /// with the rename only when the folder at its new place has that inode. One listing
        /// pass for the move told; the window at the new place shows the defaults.
        @Test func secondOfTwoRenamedUnderItsWindowLeavesTheRowsOwnerUnknown() async throws {
            try make("t", "t/X", "t/X/sub", "t/X/own", "t/X/other")
            let n = try inode("t/X")
            let own = try inode("t/X/own")
            let elsewhere = Int64(try inode("t/X/other") + 2_000_000)
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            try insert(key("t/X/own"), on: windowVolume, icons32, madeFor: Int64(own))
            try insert(key("t/X/other"), on: windowVolume, thumbnails, madeFor: elsewhere)
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n + 1_000_000, true, bytes("X")), (n, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            model.set([t: [(n + 1_000_000, true, bytes("X")), (n, true, bytes("Y"))]])
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t/Y"))

            #expect(
                try marks() == ["t/X": "-1", "t/X/sub": "-1", "t/X/other": String(elsewhere), "t/Y/own": String(own)])
            #expect(try settings()["t/X"] == text15)
            #expect(try settings()["t/X/sub"] == bySize)
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(store.overrides(for: try found("t/Y")).isEmpty)
            #expect(store.overrides(for: try found("t/Y/sub")).isEmpty)
            #expect(store.overrides(for: try found("t/Y/own")).iconSize == 32)
        }

        /// The first of two folders listed alike renamed under its window (the session after
        /// the second was made: every spelling reaches the first). The folder left at the old
        /// name, now listed alone, is not given the rows; nor is the renamed one at its new
        /// place. Here the folder left is made after the rename (the scratch volume holds one
        /// folder per name), dated as made before the window opened.
        @Test func firstOfTwoRenamedUnderItsWindowLeavesNothingToTheOneLeft() async throws {
            try make("t", "t/X", "t/X/sub")
            let o = try inode("t/X")
            let t = try inode("t")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let model = Model()
            model.set([t: [(o, true, bytes("X")), (o + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            try make("t/X", "t/X/sub")
            try backdate("t/X")
            let left = try inode("t/X")
            model.set([t: [(o, true, bytes("Y")), (left, true, bytes("X"))]])
            #expect(look(controller) == 1)

            #expect(try marks() == ["t/X": "-1", "t/X/sub": "-1"])
            #expect(store.overrides(for: try found("t/X")).isEmpty, "the folder left at the old name")
            #expect(store.overrides(for: try found("t/X/sub")).isEmpty)
            #expect(store.overrides(for: try found("t/Y")).isEmpty, "the renamed folder at its new place")
            #expect(store.overrides(for: try found("t/Y/sub")).isEmpty)
            // The window shows the folder at its path now: the one left there, with the defaults.
            #expect(await shows(controller, "t/X"))
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
        }

        /// One of two folders listed alike renamed while a window shows its subfolder: the move
        /// of the folder above is told with the window's own. Rows below the key with a mark go
        /// with the rename when the folder at the new place has that inode (the shown subfolder,
        /// another subfolder); a row marked for a folder that is not there stays, and every row
        /// without a mark stays, owner unknown. One listing pass: the subfolder's own move is
        /// below the broken pair's key.
        @Test func oneOfTwoRenamedWhileAWindowShowsItsSubfolder() async throws {
            try make("t", "t/X", "t/X/sub", "t/X/sub/deep", "t/X/plain", "t/X/foreign", "t/X/loose")
            let n = try inode("t/X")
            let sub = try inode("t/X/sub")
            let plain = try inode("t/X/plain")
            let foreign = Int64(try inode("t/X/foreign") + 2_000_000)
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, icons32, madeFor: Int64(sub))
            try insert(key("t/X/sub/deep"), on: windowVolume, bySize, madeFor: nil)
            try insert(key("t/X/plain"), on: windowVolume, thumbnails, madeFor: Int64(plain))
            try insert(key("t/X/foreign"), on: windowVolume, thumbnails, madeFor: foreign)
            try insert(key("t/X/loose"), on: windowVolume, bySize, madeFor: nil)
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let controller = try await window(store, at: "t/X/sub")
            defer { controller.close() }
            #expect(controller.fileArea.settings.iconSize == 32)

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            model.set([t: [(n, true, bytes("Y")), (n + 1_000_000, true, bytes("X"))]])
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t/Y/sub"))

            #expect(
                try marks() == [
                    "t/X": "-1", "t/X/sub/deep": "-1", "t/X/foreign": String(foreign), "t/X/loose": "-1",
                    "t/Y/sub": String(sub), "t/Y/plain": String(plain),
                ])
            #expect(controller.fileArea.settings.iconSize == 32)
            #expect(store.overrides(for: try found("t/Y")).isEmpty)
            #expect(store.overrides(for: try found("t/Y/sub/deep")).isEmpty)
            #expect(store.overrides(for: try found("t/Y/loose")).isEmpty)
            #expect(store.overrides(for: try found("t/Y/plain")).layout == .thumbnails)
        }

        /// The parent of two folders listed alike renamed while a window shows one of them: the
        /// pair is not broken (nothing can be listed at the old parent), both stay listed alike
        /// at the new place, the rows move there without a mark, and B14 goes on refusing
        /// them. One listing pass per move told: the window's own folder and the parent.
        @Test func parentOfTwoRenamedKeepsThemListedAlike() async throws {
            try make("t", "t/P", "t/P/X", "t/P/X/sub")
            let p = try inode("t/P")
            let n = try inode("t/P/X")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/P"), on: windowVolume, thumbnails, madeFor: Int64(p))
            try insert(key("t/P/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/P/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let model = Model()
            model.set([p: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let controller = try await window(store, at: "t/P/X")
            defer { controller.close() }

            try #require(rename(path("t/P"), path("t/Q")) == 0)
            #expect(look(controller) == 2)
            #expect(await shows(controller, "t/Q/X"))

            #expect(try marks() == ["t/Q": String(p), "t/Q/X": "NULL", "t/Q/X/sub": "NULL"])
            #expect(try settings()["t/Q/X"] == text15)
            #expect(try found("t/Q/X").isListedAlike)
            #expect(store.overrides(for: try found("t/Q/X")).isEmpty)
            #expect(store.overrides(for: try found("t/Q/X/sub")).isEmpty)
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(store.overrides(for: try found("t/Q")).layout == .thumbnails)
        }

        // MARK: Deleted, or put in a Trash (B15c)

        /// One of two folders listed alike deleted while shown. B9 clears no mark at or below
        /// its key, and the rows without a mark there become owner unknown: the folder left at
        /// the key, now listed alone, is given none of them. So does the row marked for the
        /// deleted folder's subfolder (B15i): on FAT a folder made there later can have its inode.
        @Test func oneOfTwoDeletedWhileShownLeavesTheRowsToNeither() async throws {
            try make("t", "t/X", "t/X/sub", "t/X/mine")
            let n = try inode("t/X")
            let mine = try inode("t/X/mine")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            try insert(key("t/X/mine"), on: windowVolume, icons32, madeFor: Int64(mine))
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }

            try FileManager.default.removeItem(atPath: path("t/X"))
            model.set([t: [(n + 1_000_000, true, bytes("X"))]])
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t"))

            #expect(try marks() == ["t/X": "-1", "t/X/sub": "-1", "t/X/mine": "-1"])
            // The other one, made here standing for it (dated before the window opened).
            try make("t/X", "t/X/sub", "t/X/mine")
            try backdate("t/X")
            model.set([t: [(try inode("t/X"), true, bytes("X"))]])
            #expect(store.overrides(for: try found("t/X")).isEmpty)
            #expect(store.overrides(for: try found("t/X/sub")).isEmpty)
            #expect(store.overrides(for: try found("t/X/mine")).isEmpty)
            #expect(store.overrides(for: try found("t/X/mine", inode: mine)).isEmpty, "a folder made with the deleted one's inode")
            #expect(try marks() == ["t/X": "-1", "t/X/sub": "-1", "t/X/mine": "-1"])
        }

        /// A folder listed alike made about a second before a window opened on the first one, and
        /// the first then deleted while shown (sticks' `twinsgone.sh rm` on a real exFAT image).
        /// The second is born after the window first saw the first there, but it was listed
        /// beside it at the window's look: it is no folder made again, and is refused the first
        /// one's row. Taken for one, B9 cleared the mark and the second showed the first one's
        /// choice. The row marked for the first gets the mark "owner unknown" (B15i): on FAT a
        /// folder made there later can have the first one's inode. (Before B15n the second was
        /// born after the look here: on exFAT no folder listed alike can be made once the name
        /// was looked up in the mount session, measured.)
        @Test func folderListedAlikeMadeWhileTheFirstWasShownIsNotTakenForOneMadeAgain() async throws {
            try make("t", "t/X", "t/Z")
            try backdate("t")
            try backdate("t/X")
            let x = try inode("t/X")
            let z = try inode("t/Z")
            let t = try inode("t")
            // The second stands beside the first under its name (the scratch volume holds one
            // folder per name: here it is Z until the first is gone).
            let model = Model()
            model.set([t: [(x, true, bytes("X")), (z, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            #expect(controller.heldForTesting.shown?.look?.listedAlike == true)
            controller.userChanged { $0.textSize = 15 }
            #expect(try marks() == ["t/X": String(x)])
            try await Task.sleep(for: .milliseconds(1500))

            try FileManager.default.removeItem(atPath: path("t/X"))
            // The name reaches the second now.
            try #require(rename(path("t/Z"), path("t/X")) == 0)
            model.set([t: [(z, true, bytes("X"))]])
            #expect(look(controller) == 1)
            #expect(await eventually { controller.folder?.inode == z && controller.isWatchingFolder && !controller.isBusy })
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(try marks() == ["t/X": "-1"])
            #expect(store.overrides(for: try found("t/X")).isEmpty)
            #expect(store.overrides(for: try found("t/X", inode: x)).isEmpty, "a folder made with the first one's inode")
        }

        /// One of two folders listed alike moved to a Trash while shown: as deleted.
        @Test func oneOfTwoPutInATrashWhileShownLeavesTheRowsToNeither() async throws {
            try make("t", "t/.Trash", "t/X", "t/X/sub", "t/X/mine")
            let n = try inode("t/X")
            let trash = try inode("t/.Trash")
            let mine = try inode("t/X/mine")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            try insert(key("t/X/mine"), on: windowVolume, icons32, madeFor: Int64(mine))
            let t = try inode("t")
            let model = Model()
            model.set([t: [(trash, true, bytes(".Trash")), (n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }

            try #require(rename(path("t/X"), path("t/.Trash/X")) == 0)
            model.set([t: [(trash, true, bytes(".Trash")), (n + 1_000_000, true, bytes("X"))]])
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t"))
            #expect(try marks() == ["t/X": "-1", "t/X/sub": "-1", "t/X/mine": String(mine)])
            #expect(store.overrides(for: try found("t/X", inode: n + 1_000_000)).isEmpty)
        }

        // MARK: A folder above let go of (B15m)

        /// B15m (re3-sticks F1: real exFAT, 6 of 6, `lt2.sh s delete sub`). One of two folders
        /// listed alike deleted with its subfolder while a window shows the subfolder. The note
        /// that tells the folder above deleted can come after the subfolder's: the window read
        /// the subfolder's alone, found the other folder's subfolder at the path, and held the
        /// folders above it again. The folder above, no longer at its place, was let go of with
        /// its departure never told: the other folder and its subfolder were given the rows. The
        /// kqueue's word is the test's here (`deliveriesForTesting`): the note of the folder
        /// above read with the subfolder's, or not at all (`aboveToldLate`).
        @Test(arguments: [false, true])
        func oneOfTwoDeletedWhileItsSubfolderIsShownLeavesTheRowsToNeither(aboveToldLate: Bool) async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            let x = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(x, true, bytes("X")), (x + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X/sub")
            defer { controller.close() }
            // B14: refused below a name listed alike.
            #expect(controller.fileArea.settings.sortKey != .size)
            let held = controller.heldForTesting
            let sub = try #require(held.shown)
            let above = try #require(held.above.first)
            #expect(above.look?.listedAlike == true)

            try FileManager.default.removeItem(atPath: path("t/X"))
            // The other folder and its subfolder, which the path reaches now; made before the
            // window opened (dated so).
            try make("t/X", "t/X/sub")
            try backdate("t/X")
            try backdate("t/X/sub")
            let other = try inode("t/X")
            let otherSub = try inode("t/X/sub")
            model.set([t: [(other, true, bytes("X"))]])
            let told = [(sub.descriptor, UInt32(NOTE_DELETE))] + (aboveToldLate ? [] : [(above.descriptor, UInt32(NOTE_DELETE))])
            held.deliveriesForTesting = [told, []]
            controller.folderMayHaveChangedForTesting()
            held.deliveriesForTesting = nil
            #expect(await eventually { controller.folder?.inode == otherSub && controller.isWatchingFolder && !controller.isBusy })

            #expect(try marks() == ["t/X": "-1", "t/X/sub": "-1"])
            #expect(controller.fileArea.settings.sortKey != .size)
            #expect(store.overrides(for: try found("t/X")).isEmpty)
            #expect(store.overrides(for: try found("t/X/sub")).isEmpty)
            #expect(other != x)
        }

        /// B15m: one of two folders listed alike put in a Trash while a window shows its
        /// subfolder. Both are found in the Trash and told gone: the rows stay, owner unknown,
        /// and the other folder and its subfolder, which the path reaches now, are given none.
        @Test func oneOfTwoPutInATrashWhileItsSubfolderIsShownLeavesTheRowsToNeither() async throws {
            try make("t", "t/.Trash", "t/X", "t/X/sub")
            try backdate("t")
            let x = try inode("t/X")
            let t = try inode("t")
            let trash = try inode("t/.Trash")
            let model = Model()
            model.set([t: [(trash, true, bytes(".Trash")), (x, true, bytes("X")), (x + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X/sub")
            defer { controller.close() }

            try #require(rename(path("t/X"), path("t/.Trash/X")) == 0)
            try make("t/X", "t/X/sub")
            try backdate("t/X")
            try backdate("t/X/sub")
            let otherSub = try inode("t/X/sub")
            model.set([t: [(trash, true, bytes(".Trash")), (try inode("t/X"), true, bytes("X"))]])
            controller.folderMayHaveChangedForTesting()
            #expect(await eventually { controller.folder?.inode == otherSub && controller.isWatchingFolder && !controller.isBusy })

            #expect(try marks() == ["t/X": "-1", "t/X/sub": "-1"])
            #expect(controller.fileArea.settings.sortKey != .size)
            #expect(store.overrides(for: try found("t/X")).isEmpty)
            #expect(store.overrides(for: try found("t/X/sub")).isEmpty)
            #expect(store.overrides(for: try found("t/.Trash/X/sub")).isEmpty)
        }

        // MARK: A folder not listed alike: as before (B15d)

        /// A plain rename on a listed volume: the rows go with the folder, each with its mark or
        /// its lack of one, and the folder shows its choices at its new place. One listing pass
        /// for the move told, and none at the looks after it.
        @Test func plainRenameMovesTheRowsWithTheirMarksAndListsOnce() async throws {
            try make("t", "t/X", "t/X/sub", "t/X/old")
            try backdate("t")
            let x = try inode("t/X")
            let sub = try inode("t/X/sub")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/old"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }
            store.update(try found("t/X/sub")) { $0.iconSize = 32 }
            #expect(try marks() == ["t/X": String(x), "t/X/sub": String(sub), "t/X/old": "NULL"])

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t/Y"))
            #expect(look(controller) == 0)
            #expect(try marks() == ["t/Y": String(x), "t/Y/sub": String(sub), "t/Y/old": "NULL"])
            #expect(controller.fileArea.settings.textSize == 15)
            #expect(store.overrides(for: try found("t/Y/sub")).iconSize == 32)
            #expect(store.overrides(for: try found("t/Y/old")).sortKey == .size)
        }

        /// A plain deletion on a listed volume: B9 clears the marks at and below the folder's
        /// key, and a folder made there later takes the choices. One listing pass.
        @Test func plainDeletionClearsTheMarksAndListsOnce() async throws {
            try make("t", "t/X", "t/X/sub")
            let x = try inode("t/X")
            let sub = try inode("t/X/sub")
            let store = try openStore()
            defer { store.close() }
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }
            store.update(try found("t/X/sub")) { $0.iconSize = 32 }
            #expect(try marks() == ["t/X": String(x), "t/X/sub": String(sub)])

            try FileManager.default.removeItem(atPath: path("t/X"))
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t"))
            #expect(try marks() == ["t/X": "NULL", "t/X/sub": "NULL"])
            try make("t/X", "t/X/sub")
            #expect(store.overrides(for: try found("t/X")).textSize == 15)
            #expect(store.overrides(for: try found("t/X/sub")).iconSize == 32)
        }

        /// A window on a volume that keeps inodes (the scratch volume as it is): a rename and a
        /// deletion make no listing pass.
        @Test func volumeThatKeepsInodesListsNothing() async throws {
            try make("t", "t/X", "t/Z")
            let store = try openStore()
            defer { store.close() }
            let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
            defer { controller.close() }
            #expect(controller.navigate(to: url("t/X")))
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            #expect(controller.folder?.supportsPersistentIDs == true)
            controller.userChanged { $0.textSize = 15 }

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            #expect(look(controller) == 0)
            #expect(await shows(controller, "t/Y"))
            #expect(controller.fileArea.settings.textSize == 15)
            #expect(controller.navigate(to: url("t/Z")))
            #expect(await shows(controller, "t/Z"))
            try FileManager.default.removeItem(atPath: path("t/Z"))
            #expect(look(controller) == 0)
        }

        /// Moved away, and a folder made at once in its place, before the window looked (`mv X
        /// Y; mkdir X`): the folder at the old name was made since the window last saw its own
        /// folder there, so it is no folder listed alike with it. The rows go with the rename,
        /// as before. Same for a deletion and a folder made again (`rm -r X; mkdir X`): B9
        /// clears the marks and the folder made again takes the choices (`SeenGoneTests`).
        @Test func folderMadeInThePlaceOfOneThatLeftIsNoFolderListedAlike() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            let x = try inode("t/X")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            try make("t/X")
            #expect(look(controller) == 1)
            #expect(try marks() == ["t/Y": String(x), "t/Y/sub": "NULL"])
            #expect(store.overrides(for: try found("t/Y")).textSize == 15)
            #expect(store.overrides(for: try found("t/Y/sub")).sortKey == .size)
            #expect(store.overrides(for: try found("t/X")).isEmpty)
        }

        // MARK: During a batch

        /// Runs `body` while a batch (an Apply to Subfolders with nothing to write) holds the
        /// file's write lock, just before its commit, then lets it end and waits for it.
        private func duringABatch(_ store: FolderSettingsStore, _ body: () throws -> Void) async throws {
            let paused = ProgressCounter()
            let resume = DispatchSemaphore(value: 0)
            store.batchHooks = SettingsBatchWriter.Hooks(beforeCommit: {
                paused.add(1)
                resume.wait()
            })
            let folder = try unlisted("t")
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

        /// A move and a deletion told during a batch: the parent is listed when they are told,
        /// as it is then, and the rows are written after the batch. Listed after it, the parent
        /// may no longer show the pair.
        @Test func pairBrokenDuringABatchIsListedWhenToldAndWrittenAfter() async throws {
            try make("t", "t/X", "t/W")
            let n = try inode("t/X")
            let w = try inode("t/W")
            let t = try inode("t")
            let store = try openStore()
            defer { store.close() }
            try insert("t/X", text15, madeFor: nil)
            try insert("t/W", bySize, madeFor: nil)
            let model = Model()
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X")), (w, true, bytes("W")), (w + 1_000_000, true, bytes("W"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let before = try listed("t/X")
            let gone = try listed("t/W")
            try await duringABatch(store) {
                try #require(rename(path("t/X"), path("t/Y")) == 0)
                try FileManager.default.removeItem(atPath: path("t/W"))
                model.set([t: [(n, true, bytes("Y")), (n + 1_000_000, true, bytes("X")), (w + 1_000_000, true, bytes("W"))]])
                let counted = try passes {
                    store.foldersMoved([(before, try listed("t/Y"))])
                    store.foldersGone([FolderSettingsStore.Departure(key: gone.key, inode: w, mount: mount, seenThereAt: nil)])
                }
                #expect(counted == 2)
                // Whatever is listed after this is not asked.
                model.set([t: [(n, true, bytes("Y"))]])
                #expect(try marks() == ["t/X": "NULL", "t/W": "NULL"])
            }
            #expect(try marks() == ["t/X": "-1", "t/W": "-1"])
        }

        // MARK: The question (B15, B15e)

        private func left(
            _ relative: String, by inode: UInt64, seenSince: Double? = nil, told: Double? = nil, look: FolderSpelling.Look? = nil
        ) -> Bool {
            FolderSpelling.isNameLeftToAnother(
                relative: relative, belowMount: mount, leftBy: inode, seenThereAt: seenSince, toldAt: told, look: look)
        }

        /// Another folder entry carries the name the folder left, byte for byte: the pair is
        /// broken. Not when the entry is the folder itself, nor when no entry carries the name,
        /// nor when the one carrying it is no folder.
        @Test func nameCarriedByAnotherFolderEntryIsLeftToIt() throws {
            try make("t", "t/Y", "t/F")
            let t = try inode("t")
            let y = try inode("t/Y")
            let model = Model()
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }

            model.set([t: [(y, true, bytes("Y")), (y + 1_000_000, true, bytes("X"))]])
            #expect(left("t/X", by: y))
            // An inode that identifies nothing: any entry carrying the name is another one.
            #expect(left("t/X", by: UInt64.max - 3))
            #expect(left("t/X", by: 0))
            // The folder itself still listed under the name: a respelling, not a pair.
            model.set([t: [(y, true, bytes("X"))]])
            #expect(!left("t/X", by: y))
            // Not byte for byte: another folder.
            model.set([t: [(y + 1_000_000, true, bytes("x")), (y + 2_000_000, true, Array("X\u{301}".utf8))]])
            #expect(!left("t/X", by: y))
            // A file carrying the name.
            model.set([t: [(y + 1_000_000, false, bytes("X"))]])
            #expect(!left("t/X", by: y))
            model.set([t: [(y, true, bytes("Y"))]])
            #expect(!left("t/X", by: y))
            // One pass each time it is asked, nothing remembered.
            #expect(passes { _ = left("t/X", by: y) } == 1)
            #expect(passes { _ = left("t/X", by: y) } == 1)
        }

        /// B15e: the parent gone (moved or deleted itself), nothing can be listed there: not
        /// broken. Present but not readable to its end: broken, the safe side. Read from the
        /// volume itself when no model is set.
        @Test func parentGoneIsNotBrokenAndParentNotReadableIs() throws {
            try make("t", "t/X", "u")
            #expect(!left("gone/X", by: try inode("t/X")))
            #expect(!left("t/X/inner/deeper", by: 12))
            // The volume's own listing.
            #expect(left("t/X", by: try inode("t/X") + 1))
            #expect(!left("t/X", by: try inode("t/X")))
            #expect(!left("t/Y", by: try inode("t/X")))
            try #require(chmod(path("t"), 0) == 0)
            defer { chmod(path("t"), 0o755) }
            #expect(left("t/X", by: 12))
        }

        /// A folder made at the name since the window last saw the one that left is no folder
        /// listed alike with it (a folder made again, or made in the place of one renamed away):
        /// not broken. Dated before that, it is.
        @Test func folderMadeSinceTheOneThatLeftWasSeenThereIsNotLeftTo() throws {
            try make("t")
            let seen = Date().timeIntervalSince1970
            try make("t/X")
            let x = try inode("t/X")
            #expect(!left("t/X", by: x + 1, seenSince: seen))
            #expect(left("t/X", by: x + 1, seenSince: nil))
            try backdate("t/X")
            #expect(left("t/X", by: x + 1, seenSince: seen))
            // Two entries carry the name: one was made since, the other cannot be told apart.
            let t = try inode("t")
            try make("t/new")
            let model = Model()
            model.set([t: [(try inode("t/new"), true, bytes("new")), (x + 1_000_000, true, bytes("new"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            #expect(left("t/new", by: x + 2_000_000, seenSince: seen))
        }

        /// A folder at the name made after the window last saw the one that left there, but more
        /// than a second before the window read the note that told it left, was there before it
        /// left: the kqueue wakes the window at once. It is a folder listed alike made while the
        /// window showed the first (sticks' `twinsgone.sh`, where the second was made about a
        /// second before the window opened), not one made again.
        @Test func folderMadeWellBeforeTheDepartureWasToldIsLeftTo() throws {
            try make("t")
            let seen = Date().timeIntervalSince1970 - 60
            try make("t/X")
            let x = try inode("t/X")
            let now = Date().timeIntervalSince1970
            #expect(!left("t/X", by: x + 1, seenSince: seen, told: now + 0.5))
            #expect(left("t/X", by: x + 1, seenSince: seen, told: now + 5))
            // No note read: when it was last seen there bounds it alone.
            #expect(!left("t/X", by: x + 1, seenSince: seen, told: nil))
        }

        // MARK: Section 6: helpers

        /// The mark of every row ("NULL" for none), by the path's bytes in hexadecimal: Strings
        /// call a composed and a decomposed name equal.
        private func marksByBytes() throws -> [String: String] {
            Dictionary(uniqueKeysWithValues: try table("SELECT hex(path), ifnull(made_for, 'NULL') FROM folder_views").map { ($0[0], $0[1]) })
        }

        private func hex(_ path: String) -> String { path.utf8.map { String(format: "%02X", $0) }.joined() }

        /// "ά" as macOS makes it (composed, U+03AC): what `realpath` gives on the scratch volume,
        /// and what a build from before the listed spelling stored. The listing spells it
        /// decomposed (U+03B1 U+0301), as exFAT's listings do.
        private let composed = "\u{3AC}x"
        private let decomposed = "\u{3B1}\u{301}x"

        // MARK: The re-checkers' tests (section 6)

        /// From the re-check (re-sticks F1, re-code F1; `legacytwin.sh delete` on a real exFAT
        /// image). Two folders listed alike at t/ά; a build from before the listed spelling left
        /// rows without a mark under `realpath`'s composed spelling (no row at the key). The
        /// one shown is deleted while shown. The one left, listed alone now, must not be given
        /// the rows through A7's `legacyRow`: B15f marks every spelling of the key.
        @Test func legacyRowOfABrokenPairIsNotGivenToTheOneLeftAfterADeletion() async throws {
            try make("t", "t/\(composed)", "t/\(composed)/sub")
            try backdate("t")
            let n = try inode("t/\(composed)")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes(decomposed)), (n + 1_000_000, true, bytes(decomposed))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let before = try found("t/\(composed)")
            try #require(!before.key.path.utf8.elementsEqual(before.key.path.precomposedStringWithCanonicalMapping.utf8))
            let legacy = try #require(before.foundPath)
            try #require(legacy.utf8.elementsEqual((rootKey + "/t/" + composed).utf8))
            let store = try openStore()
            defer { store.close() }
            try insert(legacy, on: windowVolume, text15, madeFor: nil)
            try insert(legacy + "/sub", on: windowVolume, bySize, madeFor: nil)
            // B14: refused to the folder listed alike.
            #expect(store.overrides(for: before).isEmpty)
            let controller = try await window(store, at: "t/\(composed)")
            defer { controller.close() }
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)

            try FileManager.default.removeItem(atPath: path("t/\(composed)"))
            // The other folder listed alike, reached by every spelling now; made before the
            // window opened (dated so).
            try make("t/\(composed)", "t/\(composed)/sub")
            try backdate("t/\(composed)")
            let other = try inode("t/\(composed)")
            model.set([t: [(other, true, bytes(decomposed))]])
            #expect(look(controller) == 1)
            #expect(await eventually { controller.folder?.inode == other && !controller.isBusy })

            #expect(try marksByBytes() == [hex(legacy): "-1", hex(legacy + "/sub"): "-1"])
            let left = store.overrides(for: try found("t/\(composed)"))
            #expect(left.isEmpty, "the folder left shows the row of a broken pair: \(left)")
            let sub = store.overrides(for: try found("t/\(composed)/sub"))
            #expect(sub.isEmpty, "its subfolder shows a row of a broken pair: \(sub)")
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
        }

        /// The same after a rename of the shown one under its window (verify's twinmove B, with
        /// the row under the composed spelling; `legacytwin.sh rename`).
        @Test func legacyRowOfABrokenPairIsNotGivenToTheOneLeftAfterARename() async throws {
            try make("t", "t/\(composed)")
            try backdate("t")
            let n = try inode("t/\(composed)")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes(decomposed)), (n + 1_000_000, true, bytes(decomposed))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let legacy = try #require(try found("t/\(composed)").foundPath)
            let store = try openStore()
            defer { store.close() }
            try insert(legacy, on: windowVolume, text15, madeFor: nil)
            let controller = try await window(store, at: "t/\(composed)")
            defer { controller.close() }
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)

            try #require(rename(path("t/\(composed)"), path("t/y")) == 0)
            try make("t/\(composed)")
            try backdate("t/\(composed)")
            let other = try inode("t/\(composed)")
            model.set([t: [(n, true, bytes("y")), (other, true, bytes(decomposed))]])
            #expect(look(controller) == 1)
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            #expect(try marksByBytes() == [hex(legacy): "-1"])
            #expect(store.overrides(for: try found("t/y")).isEmpty)
            let left = store.overrides(for: try found("t/\(composed)"))
            #expect(left.isEmpty, "the folder left shows the row of a broken pair: \(left)")
        }

        /// From the re-check (re-code F2), B15g. A folder below a name listed alike (P, listed
        /// twice in t), moved out from under it while shown: t/P/K to t/Q/K. B14 refused it the
        /// row without a mark at t/P/K: that key is also the other P's K's, in the other P's
        /// mount sessions. No other K is listed in P, but the name above is listed alike: the
        /// row stays, owner unknown, and K is not given it at t/Q/K.
        @Test func folderListedAlikeAboveMovedOutTakesTheRowItWasRefused() async throws {
            try make("t", "t/P", "t/P/K", "t/Q")
            try backdate("t")
            try backdate("t/P/K")
            let p = try inode("t/P")
            let q = try inode("t/Q")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(p, true, bytes("P")), (p + 1_000_000, true, bytes("P")), (q, true, bytes("Q"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/P/K"), on: windowVolume, text15, madeFor: nil)
            #expect(store.overrides(for: try found("t/P/K")).isEmpty, "B14 at a name above")
            let controller = try await window(store, at: "t/P/K")
            defer { controller.close() }
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)

            try #require(rename(path("t/P/K"), path("t/Q/K")) == 0)
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t/Q/K"))
            #expect(try marks() == ["t/P/K": "-1"])
            let shown = store.overrides(for: try found("t/Q/K"))
            #expect(shown.isEmpty, "the folder moved out shows a row it was refused: \(shown)")
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
        }

        /// From the re-check (a mutation gap). The one other entry carrying the name dated in
        /// the future (a stick written by a device whose clock is ahead): it is no folder made
        /// since the departure, the pair is broken.
        @Test func folderListedAlikeDatedInTheFutureIsNotTakenForOneMadeAgain() throws {
            try make("t", "t/X")
            try backdate("t")
            let x = try inode("t/X")
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: path("t/X"))
            var info = stat()
            try #require(lstat(path("t/X"), &info) == 0)
            try #require(Double(info.st_birthtimespec.tv_sec) > Date().timeIntervalSince1970 + 3000, "birth time set in the future")
            let model = Model()
            model.set([try inode("t"): [(x, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert("t/X", text15, madeFor: nil)
            let now = Date().timeIntervalSince1970
            store.foldersGone([
                FolderSettingsStore.Departure(
                    key: FolderKey(volume: volume, path: "t/X"), inode: x + 1_000_000, mount: mount, seenThereAt: now - 30, toldAt: now)
            ])
            #expect(try marks() == ["t/X": "-1"])
            // B15n: with a look that saw the folder alone, the entry was there at that look under
            // another name, or was made after the folder left: no twin, whatever its birth time.
            try insert("t/X/sub", bySize, madeFor: nil)
            store.foldersGone([
                FolderSettingsStore.Departure(
                    key: FolderKey(volume: volume, path: "t/X"), inode: x + 1_000_000, mount: mount, seenThereAt: now - 30,
                    toldAt: now, look: FolderSpelling.Look(listedAlike: false, at: now - 30))
            ])
            #expect(try marks() == ["t/X": "-1", "t/X/sub": "NULL"])
        }

        /// From the re-check (a mutation gap). A folder listed alike made while the window showed
        /// the first, before a read that saw the first still there, less than `noteDelay` before
        /// the departure was told. That read looks again (a note read elsewhere emptied the names
        /// known) and sees the two listed alike: a twin, not a folder made again since the first
        /// left. The model lists the twin from the moment it is made: a volume mounted during
        /// the test (which empties the names too) changes nothing [re3-code F3].
        @Test func folderListedAlikeMadeBeforeTheLastReadIsNotTakenForOneMadeAgain() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            try backdate("t/X")
            let n = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            try await Task.sleep(for: .milliseconds(2500))
            // The other folder listed alike, made 0.5 s before the next read (the scratch volume
            // holds one folder per name: it stands at X once the first is gone).
            let twinBirth = Date().timeIntervalSince1970 - 0.5
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            FolderSpelling.forgetAll()
            // A read that tells nothing of X: X seen there now, listed alike.
            controller.folderMayHaveChangedForTesting()
            #expect(controller.heldForTesting.shown?.look?.listedAlike == true)
            try await Task.sleep(for: .milliseconds(100))
            // X deleted; the other folder is left.
            try FileManager.default.removeItem(atPath: path("t/X"))
            try make("t/X")
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: twinBirth)], ofItemAtPath: path("t/X"))
            let other = try inode("t/X")
            model.set([t: [(other, true, bytes("X"))]])
            #expect(look(controller) == 1)
            #expect(await eventually { controller.folder?.inode == other && !controller.isBusy })
            #expect(try marks() == ["t/X/sub": "-1"])
        }

        /// From the re-check (a mutation gap). The shown folder renamed under its window (X to
        /// Y) is held again at its new place, and a later read that tells nothing of it looks at
        /// it there again. A folder listed alike with Y, made before such a read, less than
        /// `noteDelay` before Y is deleted, is no folder made since: that read saw the two listed
        /// alike. The model lists the twin from the moment it is made, so the test holds whether
        /// or not a volume is mounted during its sleep (`mountedMeanwhile`, which empties the
        /// names known as `AppDelegate` does) [re3-code F3; check3's
        /// `seenThereAtLaterReadsWithTheTwinListed`].
        @Test(arguments: [false, true])
        func shownFolderFollowedIsSeenThereAtLaterReads(mountedMeanwhile: Bool) async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            try backdate("t/X")
            let x = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(x, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            try #require(rename(path("t/X"), path("t/Y")) == 0)
            model.set([t: [(x, true, bytes("Y"))]])
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t/Y"))
            #expect(try marks() == ["t/Y/sub": "NULL"])
            try await Task.sleep(for: .milliseconds(1250))
            if mountedMeanwhile { FolderSpelling.forgetAll() }
            try await Task.sleep(for: .milliseconds(1250))
            // The twin, made 0.5 s before the next read, listed beside Y from then on (it stands
            // at Y once Y is gone).
            let twinBirth = Date().timeIntervalSince1970 - 0.5
            model.set([t: [(x, true, bytes("Y")), (x + 1_000_000, true, bytes("Y"))]])
            FolderSpelling.forgetAll()
            // A read that tells nothing of Y: Y seen there now, listed alike.
            controller.folderMayHaveChangedForTesting()
            #expect(controller.heldForTesting.shown?.look?.listedAlike == true)
            try await Task.sleep(for: .milliseconds(100))
            try FileManager.default.removeItem(atPath: path("t/Y"))
            try make("t/Y")
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: twinBirth)], ofItemAtPath: path("t/Y"))
            let twin = try inode("t/Y")
            model.set([t: [(twin, true, bytes("Y"))]])
            #expect(look(controller) == 1)
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            #expect(try marks() == ["t/Y/sub": "-1"])
        }

        /// From the re-check (a mutation gap). A folder of a broken pair whose own row is moved
        /// by the store after the folder moved on (two renames told one after the other, the
        /// first applied once the folder is no longer at its first new place). The row marked
        /// for the folder goes with it by its mark alone (B15b).
        @Test func ownRowOfABrokenPairFollowsItsFolderThatMovedOn() throws {
            try make("t", "t/X")
            let n = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            var choice = FolderViewOverrides()
            choice.textSize = 15
            store.set(choice, for: try listed("t/X", inode: n))
            #expect(try marks() == ["t/X": String(n)])
            try #require(rename(path("t/X"), path("t/Y")) == 0)
            try #require(rename(path("t/Y"), path("t/Z")) == 0)
            model.set([t: [(n, true, bytes("Z")), (n + 1_000_000, true, bytes("X"))]])
            let now = Date().timeIntervalSince1970
            for (old, new) in [("t/X", "t/Y"), ("t/Y", "t/Z")] {
                store.foldersMoved(
                    [(try listed(old, inode: n), try listed(new, inode: n))],
                    seen: [
                        FolderSettingsStore.Departure(
                            key: FolderKey(volume: volume, path: old), inode: n, mount: mount, seenThereAt: now - 30, toldAt: now)
                    ])
            }
            #expect(try marks() == ["t/Z": String(n)])
            #expect(store.overrides(for: try listed("t/Z", inode: n)).textSize == 15)
        }

        /// From the re-check. A plain rename on a listed volume, a file made at once with the old
        /// name: a file is no folder listed alike (only folder entries count, read from the
        /// volume itself here). The rows go with the folder, the one without a mark too.
        @Test func fileMadeWithTheOldNameDoesNotBreakAPair() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            try backdate("t/X")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }
            try #require(rename(path("t/X"), path("t/Y")) == 0)
            try #require(FileManager.default.createFile(atPath: path("t/X"), contents: Data("x".utf8)))
            #expect(look(controller) == 1)
            #expect(await shows(controller, "t/Y"))
            #expect(store.overrides(for: try found("t/Y/sub")).sortKey == .size)
            #expect(!(try marks().values.contains("-1")))
            #expect(controller.fileArea.settings.textSize == 15)
        }

        // MARK: Every spelling of the key (B15f)

        /// B15f: a pair broken marks every row without a mark whose path is the key, or lies
        /// below it, names compared as FAT and exFAT compare them: canonically equivalent
        /// spellings and other cases, of the folder's name and of the names above it. Those
        /// are the rows an older build stored under `realpath`'s spelling, which A7 gives
        /// (`legacyRow`). A row with a mark, and a row of another name, are left. The same when
        /// the departure is a deletion and when it is a move.
        @Test(arguments: [false, true])
        func rowsUnderEverySpellingOfTheKeyAreMarked(moved: Bool) throws {
            try make("t")
            let t = try inode("t")
            let gone = t + 5_000_000
            let model = Model()
            model.set([t: [(gone + 1, true, bytes(decomposed))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            let key = "t/" + decomposed
            let marked = [
                key, key + "/sub", "t/\u{3AC}x", "t/\u{3AC}x/sub", "t/\u{1F71}x", "t/\u{386}X", "t/\u{386}X/Sub/deep",
                "T/\u{391}\u{301}x",
            ]
            let left = ["t/\u{3B1}x", "t/\u{3AC}xy", "u/\u{3AC}x", "t", "t/\u{3AC}x2/sub"]
            for path in marked + left { try insert(path, text15, madeFor: nil) }
            try insert("t/\u{3AC}x/own", bySize, madeFor: 77)

            let departure = FolderSettingsStore.Departure(
                key: FolderKey(volume: volume, path: key), inode: gone, mount: mount, seenThereAt: nil)
            if moved {
                store.foldersMoved([(try listed(key, inode: gone), try listed("t/y", inode: gone))], seen: [departure])
            } else {
                store.foldersGone([departure])
            }
            var expected = Dictionary(uniqueKeysWithValues: marked.map { (hex($0), "-1") })
            for path in left { expected[hex(path)] = "NULL" }
            expected[hex("t/\u{3AC}x/own")] = "77"
            #expect(try marksByBytes() == expected)
        }

        /// How B15f compares a path with a key: name by name, each equal byte for byte, or
        /// canonically equivalent, or in another case.
        @Test func pathsAreComparedNameByNameAsFATAndExFATDo() {
            let key = "t/" + decomposed
            for path in [key, "t/\u{3AC}x", "t/\u{3AC}X", "T/\u{386}x", "t/\u{1F71}x/a/b", key + "/sub", "T/\u{391}\u{301}X/Sub"] {
                #expect(FolderSettingsStore.isAtOrInside(path, sameNamesAs: key), "\(hex(path))")
            }
            for path in ["t", "", "t/\u{3B1}x", "t/\u{3AC}xy", "t/\u{3AC}", "u/\u{3AC}x", "t/x/\u{3AC}x", "tt/\u{3AC}x"] {
                #expect(!FolderSettingsStore.isAtOrInside(path, sameNamesAs: key), "\(hex(path))")
            }
            #expect(!FolderSettingsStore.isAtOrInside("t", sameNamesAs: ""))
        }

        // MARK: A name above listed alike (B15g)

        /// B15g: a folder that leaves a key below a name listed alike now leaves a key it shared
        /// with the other folder's subfolder, in the other's mount sessions: its rows without a
        /// mark are marked, though no other entry carries its own name. Below a name listed
        /// once, nothing is marked. One more pass for each name above the key, and only when
        /// no other entry carries the key's own name.
        @Test func departureBelowANameListedAlikeBreaksThePair() throws {
            try make("t", "t/P", "t/P/K", "t/R", "t/R/K")
            let t = try inode("t")
            let p = try inode("t/P")
            let r = try inode("t/R")
            let model = Model()
            model.set([t: [(p, true, bytes("P")), (p + 1_000_000, true, bytes("P")), (r, true, bytes("R"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert("t/P/K", text15, madeFor: nil)
            try insert("t/P/K/sub", bySize, madeFor: nil)
            try insert("t/R/K", text15, madeFor: nil)
            let alike = FolderSpelling.alikePassCountForTesting
            let counted = try passes {
                store.foldersGone(
                    try ["t/P/K", "t/R/K"].map {
                        FolderSettingsStore.Departure(
                            key: FolderKey(volume: volume, path: $0), inode: try inode($0), mount: mount, seenThereAt: nil)
                    })
            }
            #expect(counted == 2)
            #expect(FolderSpelling.alikePassCountForTesting - alike == 4)
            #expect(try marks() == ["t/P/K": "-1", "t/P/K/sub": "-1", "t/R/K": "NULL"])
        }

        // MARK: The trigger (B15h)

        /// B15h and B15n at the question. Listed alike at the window's last look: broken,
        /// whatever carries the name now, also a folder made since. Not listed alike then: the
        /// one other entry carrying the name was there under another name and came under this
        /// one by a rename since (a swap, a rotation whose notes were read late), or was made
        /// after the folder left. Not broken, whatever its birth time: on exFAT no second folder
        /// listed alike can be made once the name was looked up in the mount session, and on FAT
        /// such a second folder keeps its own key [measured: fix4, `mxspike-b15n.py`]. Two other
        /// entries: broken. Without a look, birth times decide, as in the first build.
        @Test func whatTheLastLookSawDecides() throws {
            try make("t")
            let now = Date().timeIntervalSince1970
            try make("t/X")
            let x = try inode("t/X")
            func alike(_ listed: Bool, at: Double) -> FolderSpelling.Look { FolderSpelling.Look(listedAlike: listed, at: at) }

            // Listed alike at the last look.
            #expect(left("t/X", by: x + 1, seenSince: now - 10, told: now, look: alike(true, at: now - 5)))
            #expect(!left("t/X", by: x + 1, seenSince: now - 10, told: now, look: nil), "the first build: made since")
            // Both left the key they shared.
            #expect(left("t/Q", by: x, seenSince: now - 10, told: now, look: alike(true, at: now - 5)))
            #expect(!left("t/Q", by: x, seenSince: now - 10, told: now, look: alike(false, at: now - 5)))

            // Not listed alike: born after the look's pass, well before the note was read, or
            // within `noteDelay` of it.
            #expect(!left("t/X", by: x + 1, seenSince: now - 10, told: now + 5, look: alike(false, at: now - 5)))
            #expect(!left("t/X", by: x + 1, seenSince: now - 10, told: now + 0.5, look: alike(false, at: now - 5)))
            #expect(left("t/X", by: x + 1, seenSince: now - 10, told: now + 5, look: nil), "the first build: a pair")

            // Born before the look's pass: there then, under another name.
            try backdate("t/X")
            #expect(!left("t/X", by: x + 1, seenSince: now - 10, told: now, look: alike(false, at: now - 30)))
            #expect(left("t/X", by: x + 1, seenSince: now - 10, told: now, look: nil), "the first build: a pair")
            // The same folder, the last look a long time before its birth: no twin either.
            #expect(!left("t/X", by: x + 1, seenSince: now - 100, told: now, look: alike(false, at: now - 100)))
            // Two other entries carry the name: broken, whatever the look.
            let model = Model()
            model.set([try inode("t"): [(x, true, bytes("X")), (x + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            #expect(left("t/X", by: x + 2_000_000, seenSince: now - 10, told: now, look: alike(false, at: now - 30)))
            FolderSpelling.setListingForTesting(nil)
            // Dated in the future: with a look, no twin; without one, it tells nothing: broken.
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: path("t/X"))
            #expect(!left("t/X", by: x + 1, seenSince: now - 10, told: now, look: alike(false, at: now - 30)))
            #expect(left("t/X", by: x + 1, seenSince: now - 10, told: now, look: nil))
        }

        /// B15h: two folders never listed alike swapped by another process (`mv X tmp; mv Y X;
        /// mv tmp Y`) while a window shows each, the notes read after the three renames. Each
        /// name is carried by the other folder now, but that folder was there at the windows'
        /// last look under the other name, and neither was listed alike then: no pair is
        /// broken, and every row goes with its folder, those without a mark too. Taken for two
        /// pairs, the swap left the rows without a mark at the old keys, owner unknown
        /// [re-sticks F2, `youngswap exfat two`].
        @Test func swapOfTwoFoldersNeverListedAlikeKeepsEveryRow() async throws {
            try make("t", "t/X", "t/X/u", "t/Y", "t/Y/u")
            for folder in ["t", "t/X", "t/Y"] { try backdate(folder) }
            let x = try inode("t/X")
            let y = try inode("t/Y")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/u"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/Y/u"), on: windowVolume, bySize, madeFor: nil)
            let first = try await window(store, at: "t/X")
            defer { first.close() }
            let second = try await window(store, at: "t/Y")
            defer { second.close() }
            first.userChanged { $0.iconSize = 32 }
            second.userChanged { $0.layout = .thumbnails }
            #expect(first.heldForTesting.shown?.look?.listedAlike == false)
            #expect(second.heldForTesting.shown?.look?.listedAlike == false)

            try #require(rename(path("t/X"), path("t/tmp")) == 0)
            try #require(rename(path("t/Y"), path("t/X")) == 0)
            try #require(rename(path("t/tmp"), path("t/Y")) == 0)
            #expect(look(first) == 2)
            #expect(await eventually { !first.isBusy && !second.isBusy && first.isWatchingFolder && second.isWatchingFolder })
            #expect(try marks() == ["t/Y": String(x), "t/Y/u": "NULL", "t/X": String(y), "t/X/u": "NULL"])
            #expect(try settings()["t/Y/u"] == text15)
            #expect(try settings()["t/X/u"] == bySize)
            #expect(store.overrides(for: try found("t/Y")).iconSize == 32)
            #expect(store.overrides(for: try found("t/Y/u")).textSize == 15)
            #expect(store.overrides(for: try found("t/X")).layout == .thumbnails)
            #expect(store.overrides(for: try found("t/X/u")).sortKey == .size)
        }

        /// B15h: a folder replaced by a newer copy the usual way (`mv Photos "Photos old"; mv
        /// "Photos new" Photos`) while a window shows its subfolder, the notes read after both
        /// renames. "Photos new" was there at the window's last look under its own name, and
        /// Photos was not listed alike then: no pair is broken, and the rows without a mark
        /// (an older build's) go with Photos to "Photos old" [re-sticks F2, `rotate.sh`].
        @Test func rotationWithTheNotesReadLateKeepsTheRowsWithoutAMark() async throws {
            let made = ["t", "t/Photos", "t/Photos/2024", "t/Photos new", "t/Photos new/2024"]
            for folder in made { try make(folder) }
            for folder in made { try backdate(folder) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/Photos"), on: windowVolume, bySize, madeFor: nil)
            try insert(key("t/Photos/2024"), on: windowVolume, text15, madeFor: nil)
            let shown = try inode("t/Photos/2024")
            let controller = try await window(store, at: "t/Photos/2024")
            defer { controller.close() }
            #expect(controller.fileArea.settings.textSize == 15)
            #expect(controller.heldForTesting.shown?.look?.listedAlike == false)
            #expect(controller.heldForTesting.above.first?.look?.listedAlike == false)

            try #require(rename(path("t/Photos"), path("t/Photos old")) == 0)
            try #require(rename(path("t/Photos new"), path("t/Photos")) == 0)
            #expect(look(controller) == 2)
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            // The shown folder's row became its own when the window read it (B9's rule: given,
            // and marked); Photos's row was not read.
            #expect(try marks() == ["t/Photos old": "NULL", "t/Photos old/2024": String(shown)])
            #expect(store.overrides(for: try found("t/Photos old")).sortKey == .size)
            #expect(store.overrides(for: try found("t/Photos old/2024")).textSize == 15)
            #expect(store.overrides(for: try found("t/Photos")).isEmpty)
            #expect(store.overrides(for: try found("t/Photos/2024")).isEmpty)
        }

        /// B15h: a twin listed beside the shown folder, seen by a look (a note read empties the
        /// names known, and the look lists again). The shown folder is then deleted, and the
        /// name is carried by a folder born after that look, which the first build took for one
        /// made again: B9 cleared the marks and it showed the first one's choice. Listed alike
        /// at the last look, the pair is broken whatever carries the name now, and the row
        /// marked for the deleted folder is refused to all (B15i).
        @Test func folderSeenListedAlikeAtTheLastLookIsBrokenWhateverIsMadeSince() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            try backdate("t/X")
            let x = try inode("t/X")
            let t = try inode("t")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let model = Model()
            model.set([t: [(x, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }
            #expect(controller.heldForTesting.shown?.look?.listedAlike == false)

            model.set([t: [(x, true, bytes("X")), (x + 1_000_000, true, bytes("X"))]])
            FolderSpelling.forgetAll()
            #expect(look(controller) == 0)
            #expect(controller.heldForTesting.shown?.look?.listedAlike == true)
            #expect(controller.fileArea.settings.textSize == 15)

            try FileManager.default.removeItem(atPath: path("t/X"))
            try make("t/X")
            let twin = try inode("t/X")
            model.set([t: [(twin, true, bytes("X"))]])
            #expect(look(controller) == 1)
            #expect(await eventually { controller.folder?.inode == twin && controller.isWatchingFolder && !controller.isBusy })
            #expect(try marks() == ["t/X": "-1", "t/X/sub": "-1"])
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
            #expect(store.overrides(for: try found("t/X")).isEmpty)
            #expect(store.overrides(for: try found("t/X", inode: x)).isEmpty, "a folder made with the deleted one's inode")
        }

        /// B15n (re3-sticks F3): a folder replaced by a newer copy made while it was shown
        /// (`mkdir Z` after the window's last look, then `mv X Y; mv Z X`), the notes read more
        /// than `noteDelay` after the copy was made. The copy was there at the look under
        /// another name: no twin, whatever its birth time. Every row goes with X to Y, the one
        /// without a mark too, and the copy at X is given none. Taken for a twin made while X was
        /// shown, the rename left X's rows without a mark at X, owner unknown.
        @Test func folderReplacedByANewerCopyWhileShownKeepsEveryChoice() async throws {
            try make("t", "t/X", "t/X/sub", "t/Z")
            try backdate("t")
            try backdate("t/X")
            let x = try inode("t/X")
            let z = try inode("t/Z")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }
            #expect(controller.heldForTesting.shown?.look?.listedAlike == false)
            // The copy, born after the window's last look.
            try FileManager.default.setAttributes([.creationDate: Date()], ofItemAtPath: path("t/Z"))
            try await Task.sleep(for: .milliseconds(1500))

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            try #require(rename(path("t/Z"), path("t/X")) == 0)
            #expect(look(controller) == 1)
            #expect(await eventually { controller.folder?.inode == z && controller.isWatchingFolder && !controller.isBusy })
            #expect(try marks() == ["t/Y": String(x), "t/Y/sub": "NULL"])
            #expect(store.overrides(for: try found("t/Y")).textSize == 15)
            #expect(store.overrides(for: try found("t/Y/sub")).sortKey == .size)
            #expect(store.overrides(for: try found("t/X")).isEmpty)
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
        }

        /// B15n (re3-sticks F3, `rot2.sh exfat new base sub 3 mkdir oneproc`): the same while a
        /// window shows the folder's subfolder (Photos/2024), the copy made with its own 2024
        /// after the window's look, both renames made at once more than `noteDelay` later. The
        /// rows without a mark (an older build's) go with Photos to "Photos old", the shown
        /// subfolder's with it; the copy, at Photos now, is given none. The window shows the
        /// folder at its folder's old path now, as on other volumes: the copy's 2024.
        @Test func folderReplacedByANewerCopyWhileItsSubfolderIsShownKeepsEveryChoice() async throws {
            for folder in ["t", "t/Photos", "t/Photos/2024"] { try make(folder) }
            for folder in ["t", "t/Photos", "t/Photos/2024"] { try backdate(folder) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/Photos"), on: windowVolume, bySize, madeFor: nil)
            try insert(key("t/Photos/2024"), on: windowVolume, text15, madeFor: nil)
            let shown = try inode("t/Photos/2024")
            let controller = try await window(store, at: "t/Photos/2024")
            defer { controller.close() }
            #expect(controller.fileArea.settings.textSize == 15)
            // The copy, made after the window's look.
            try make("t/Photos new", "t/Photos new/2024")
            let copy = try inode("t/Photos new/2024")
            try await Task.sleep(for: .milliseconds(1500))

            try #require(rename(path("t/Photos"), path("t/Photos old")) == 0)
            try #require(rename(path("t/Photos new"), path("t/Photos")) == 0)
            #expect(look(controller) == 2)
            #expect(await eventually { controller.folder?.inode == copy && controller.isWatchingFolder && !controller.isBusy })
            #expect(try marks() == ["t/Photos old": "NULL", "t/Photos old/2024": String(shown)])
            #expect(store.overrides(for: try found("t/Photos old")).sortKey == .size)
            #expect(store.overrides(for: try found("t/Photos old/2024")).textSize == 15)
            #expect(store.overrides(for: try found("t/Photos")).isEmpty)
            #expect(store.overrides(for: try found("t/Photos/2024")).isEmpty)
            #expect(controller.fileArea.settings.textSize == store.defaultSettings(for: .list).textSize)
        }

        /// B15h: `rm -r X; mkdir X` and then `mv X Y; mkdir X` while a window shows X, each read
        /// at once. Each folder at the name was made after the window's last look: made again,
        /// no twin. B9 gives the folder made again the choices, and the rename takes the rows
        /// with it.
        @Test func folderMadeAgainAfterTheLastLookIsNoTwin() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            try backdate("t/X")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            controller.userChanged { $0.textSize = 15 }
            #expect(controller.heldForTesting.shown?.look?.listedAlike == false)

            try FileManager.default.removeItem(atPath: path("t/X"))
            try make("t/X", "t/X/sub")
            let again = try inode("t/X")
            #expect(look(controller) == 1)
            #expect(await eventually { controller.folder?.inode == again && controller.isWatchingFolder && !controller.isBusy })
            // B9 cleared the marks; the window's read gave the folder made again its row, and
            // marked it.
            #expect(try marks() == ["t/X": String(again), "t/X/sub": "NULL"])
            #expect(controller.fileArea.settings.textSize == 15)
            #expect(store.overrides(for: try found("t/X/sub")).sortKey == .size)
            let againSub = try inode("t/X/sub")

            try #require(rename(path("t/X"), path("t/Y")) == 0)
            try make("t/X")
            #expect(look(controller) == 1)
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            #expect(try marks() == ["t/Y": String(again), "t/Y/sub": String(againSub)])
            #expect(store.overrides(for: try found("t/Y")).textSize == 15)
            #expect(store.overrides(for: try found("t/Y/sub")).sortKey == .size)
            #expect(store.overrides(for: try found("t/X")).isEmpty)
        }

        // MARK: Deleted, not put in a Trash (B15i)

        /// B15i: one of two folders listed alike deleted, as a window saw. The rows marked for
        /// it and for its subfolders get the mark "owner unknown": FAT gives a folder made later
        /// a freed cluster, so the inode of one of them, and it was given their choices
        /// [re-sticks F3, `fb15.sh fat32 first-deleted`]. A row marked for a folder that stands
        /// at its path (a subfolder of the folder left there) keeps its mark. Put in a Trash,
        /// the folder keeps its cluster: every mark is kept, for Put Back.
        @Test(arguments: [true, false])
        func rowsMarkedForTheDeletedOneOfTwoAreRefusedToAll(deleted: Bool) throws {
            try make("t", "t/X", "t/X/kept")
            let t = try inode("t")
            let left = try inode("t/X")
            let kept = try inode("t/X/kept")
            // The folder that left, and its subfolder: no longer on the volume.
            let gone = left + 1_000_000
            let sub = kept + 1_000_000
            let model = Model()
            model.set([t: [(left, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert("t/X", text15, madeFor: Int64(gone))
            try insert("t/X/sub", bySize, madeFor: Int64(sub))
            try insert("t/X/kept", icons32, madeFor: Int64(kept))
            try insert("t/X/loose", thumbnails, madeFor: nil)
            store.foldersGone([
                FolderSettingsStore.Departure(
                    key: FolderKey(volume: volume, path: "t/X"), inode: gone, mount: mount, seenThereAt: nil, deleted: deleted)
            ])
            #expect(
                try marks() == [
                    "t/X": deleted ? "-1" : String(gone), "t/X/sub": deleted ? "-1" : String(sub), "t/X/kept": String(kept),
                    "t/X/loose": "-1",
                ])
            // Folders made there with their inodes (FAT): refused after a deletion.
            #expect(store.overrides(for: try listed("t/X", inode: gone)).textSize == (deleted ? nil : 15))
            #expect(store.overrides(for: try listed("t/X/sub", inode: sub)).sortKey == (deleted ? nil : .size))
            #expect(store.overrides(for: try listed("t/X/kept")).iconSize == 32)
        }

        /// Re-check (R28): B15i with births. A row marked with the inode of a folder standing at
        /// its path, but for an earlier folder (another birth), is not that folder's: it gets the
        /// mark "owner unknown". The row of the folder standing there keeps its mark (control).
        @Test func rowOfAnEarlierFolderWithTheInodeOfOneStandingIsRefusedAfterADeletion() throws {
            try make("t", "t/X", "t/X/kept", "t/X/again")
            let t = try inode("t")
            let left = try inode("t/X")
            let kept = try inode("t/X/kept")
            let again = try inode("t/X/again")
            let gone = left + 1_000_000
            let model = Model()
            model.set([t: [(left, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert("t/X", text15, madeFor: Int64(gone))
            try insert("t/X/kept", icons32, madeFor: Int64(kept))
            try insert("t/X/again", bySize, madeFor: Int64(again))
            _ = try table("UPDATE folder_views SET made_for_birth = \(try birth("t/X/kept")) WHERE path = 't/X/kept'")
            _ = try table("UPDATE folder_views SET made_for_birth = \(try birth("t/X/again") - 2) WHERE path = 't/X/again'")
            store.foldersGone([
                FolderSettingsStore.Departure(
                    key: FolderKey(volume: volume, path: "t/X"), inode: gone, mount: mount, seenThereAt: nil, deleted: true)
            ])
            let found = try marks()
            #expect(found["t/X/kept"] == String(kept))
            #expect(found["t/X/again"] == "-1")
        }

        // MARK: Section 7 of the addendum (B15k, B15l; the checkers' tests)

        /// B15k (re3-code F2; check3's test). Window A shows t/X, not listed alike at its first
        /// look; a later look of A sees X listed alike (`Held.look` says so). Window B, on the
        /// same volume, then sees an unrelated rename: `followNow` holds A's folders
        /// again through A's `folder` (`holdAbove(s.old)`), whose looks are those of A's first
        /// show. A look on `Held` is never replaced by an older one: A's flag stays. X is then
        /// deleted while shown, and the other folder (an older one, renamed into the other
        /// spelling of X's name before the deletion) is left at the name. With the old flag it
        /// was taken for a folder renamed in since the look: B9 cleared X's mark and the other
        /// folder showed X's choice.
        @Test func lastLookThatSawAPairIsKeptWhenAnotherWindowSeesARename() async throws {
            try make("t", "t/X", "t/W", "t/E")
            for folder in ["t", "t/X", "t/W", "t/E"] { try backdate(folder) }
            let x = try inode("t/X")
            let e = try inode("t/E")
            let w = try inode("t/W")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(x, true, bytes("X")), (w, true, bytes("W")), (e, true, bytes("E"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            let a = try await window(store, at: "t/X")
            defer { a.close() }
            a.userChanged { $0.textSize = 15 }
            #expect(a.heldForTesting.shown?.look?.listedAlike == false)

            // E renamed into the other spelling of X's name: the two are listed alike. A look
            // of A sees it (a note read elsewhere emptied the names known).
            model.set([t: [(x, true, bytes("X")), (e, true, bytes("X")), (w, true, bytes("W"))]])
            FolderSpelling.forgetAll()
            #expect(look(a) == 0)
            #expect(a.heldForTesting.shown?.look?.listedAlike == true, "A's last look saw X listed alike")

            // Window B sees an unrelated rename on the same volume.
            let b = try await window(store, at: "t/W")
            defer { b.close() }
            try #require(rename(path("t/W"), path("t/V")) == 0)
            model.set([t: [(x, true, bytes("X")), (e, true, bytes("X")), (w, true, bytes("V"))]])
            _ = look(b)
            #expect(await shows(b, "t/V"))
            #expect(
                a.heldForTesting.shown?.look?.listedAlike == true,
                "A's flag after B's rename: \(String(describing: a.heldForTesting.shown?.look))")

            // X deleted while shown; E is the one left at the name.
            try FileManager.default.removeItem(atPath: path("t/X"))
            try #require(rename(path("t/E"), path("t/X")) == 0)
            model.set([t: [(e, true, bytes("X")), (w, true, bytes("V"))]])
            #expect(look(a) == 1)
            #expect(await eventually { a.folder?.inode == e && a.isWatchingFolder && !a.isBusy })
            let shown = store.overrides(for: try found("t/X"))
            #expect(shown.isEmpty, "the other folder of the pair shows X's choice: \(shown)")
            #expect(try marks() == ["t/X": "-1"])
        }

        /// B15l (re3-code F1, re3-sticks F2; check3's test). A row version 1 wrote on a volume
        /// keyed by path (an inode that means nothing there, no mark) at the key of two folders
        /// listed alike. B14a refuses it to both. When one of them is renamed or deleted under
        /// its window, the pair is broken: B15f marks every row without a mark at and below the
        /// key whatever its inode column, and `pathOnlyRow` honours the mark. Read only where
        /// the inode was NULL, the row stayed without a mark, and the folder left at the key,
        /// listed alone now, was given it (and marked it for itself).
        @Test(arguments: ["rename", "delete"])
        func versionOneRowOfABrokenPairGoesToNeither(how: String) async throws {
            try make("t", "t/X")
            try backdate("t")
            try backdate("t/X")
            let n = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(n, true, bytes("X")), (n + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, thumbnails, madeFor: nil, inode: 3)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            // B14a: refused to a folder listed alike.
            #expect(controller.fileArea.settings.layout != .thumbnails)
            #expect(controller.heldForTesting.shown?.look?.listedAlike == true)

            if how == "rename" {
                try #require(rename(path("t/X"), path("t/Y")) == 0)
            } else {
                try FileManager.default.removeItem(atPath: path("t/X"))
            }
            // The other folder, listed alone at X now (made before the window opened).
            try make("t/X")
            try backdate("t/X")
            let other = try inode("t/X")
            model.set([t: (how == "rename" ? [(n, true, bytes("Y"))] : []) + [(other, true, bytes("X"))]])
            #expect(look(controller) == 1)
            #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
            let left = store.overrides(for: try found("t/X"))
            #expect(left.isEmpty, "the folder left at the key shows the version-1 row of a broken pair: \(left)")
            #expect(try marks() == ["t/X": "-1"])
            #expect(try table("SELECT inode FROM folder_views") == [["3"]], "the row is left as it is but for its mark")
            if how == "rename" { #expect(store.overrides(for: try found("t/Y")).isEmpty) }
        }

        // MARK: Section 7: the time step and the reads (B15h without a look, F6)

        /// The birth time of the folder at `relative` (`lstat`), in seconds since 1970.
        private func birth(_ relative: String) throws -> Double {
            var info = stat()
            try #require(lstat(path(relative), &info) == 0, "lstat \(relative): errno \(errno)")
            return Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
        }

        /// B15h without a look (none told), on the scratch volume (APFS, step 0.02 s): the one
        /// other entry born within a step before the window last saw the folder there cannot
        /// be told born before it: made since, not broken. Born well before: a pair. Adapted
        /// from check3's `birthWithinAStepOfTheLookIsNotTakenForBornBeforeIt` (m10): B15n took
        /// away the bound at the look, and this one is the bound left.
        @Test func birthWithinAStepOfTheLastSightIsTakenForMadeSince() throws {
            try make("t", "t/X")
            try backdate("t/X")
            let x = try inode("t/X")
            let born = try birth("t/X")
            #expect(!left("t/X", by: x + 1, seenSince: born - 0.01), "born 10 ms after it was last seen there")
            #expect(!left("t/X", by: x + 1, seenSince: born + 0.01), "born 10 ms before, within the step")
            #expect(left("t/X", by: x + 1, seenSince: born + 0.5), "born well before: there then")
            // The note read bounds it too, `noteDelay` (1 s) before.
            #expect(!left("t/X", by: x + 1, seenSince: born - 30, told: born + 1.01))
            #expect(left("t/X", by: x + 1, seenSince: born - 30, told: born + 1.5))
        }

        /// The time step of a volume that cannot be asked (`statfs` fails) is the coarse one,
        /// FAT's 2 s: fewer folders are taken for ones made again, which can lose choices but
        /// never gives a folder another one's. The fine step was the fallback before (F5).
        @Test func birthTimeStepFallsBackToTheCoarseStepWhenTheVolumeCannotBeAsked() throws {
            #expect(FolderSpelling.birthTimeStepForTesting(of: mount + "/no such folder/inside") == 2)
            #expect(FolderSpelling.birthTimeStepForTesting(of: mount) == 0.02)
        }

        /// F6 (re3-code): B15f's and B15i's reads end only at SQLITE_DONE. A read stopped by an
        /// error (here SQLITE_INTERRUPT, from a progress handler on the store's own connection,
        /// once the read has run a while) was taken for the end of the rows: the rows read so
        /// far were marked "owner unknown" and the others stayed without one. Now the read
        /// throws and the whole change is rolled back; told again, the pair is broken in full.
        @Test(arguments: ["B15f", "B15i"])
        func readEndedByAnErrorMarksNothing(rule: String) throws {
            try make("t", "t/X")
            let t = try inode("t")
            let x = try inode("t/X")
            let model = Model()
            model.set([t: [(x, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            let count = 300
            for index in 0..<count {
                // B15i: rows marked for folders that are gone (inodes nothing has here).
                try insert(
                    String(format: "t/X/s%03d", index), bySize, madeFor: rule == "B15i" ? Int64(x) + 5_000_000 + Int64(index) : nil)
            }
            let departure = FolderSettingsStore.Departure(
                key: FolderKey(volume: volume, path: "t/X"), inode: x + 1_000_000, mount: mount, seenThereAt: nil,
                look: FolderSpelling.Look(listedAlike: true, at: Date().timeIntervalSince1970 - 10), deleted: true)
            let query = rule == "B15i" ? FolderSettingsStore.movedRowsBelowQuery : FolderSettingsStore.rowsWithoutAMarkQuery
            let interrupter = Interrupter(statement: query, after: 400)
            let connection = try #require(store.connectionForTesting)
            interrupter.install(on: connection)
            store.foldersGone([departure])
            interrupter.remove()
            #expect(interrupter.interrupted, "the read was not stopped")
            let marked = try marks().values.filter { $0 == "-1" }.count
            #expect(marked == 0, "\(marked) of \(count) rows marked by a read that ended with an error")

            store.foldersGone([departure])
            #expect(try marks().values.filter { $0 == "-1" }.count == count)
        }

        // MARK: Folders let go of (B15k, B15m)

        /// `FolderAncestry.latest`: a look no pass told (nil: an inode that
        /// identifies nothing, a parent that cannot be read, a folder its parent does not list)
        /// replaces the held one, as its comment says, so that birth times decide (the first
        /// build's rule) rather than a look taken elsewhere. An older look never replaces a newer
        /// one (B15k); a newer one does.
        @Test func aLookNoPassToldReplacesTheHeldOne() {
            let held = FolderSpelling.Look(listedAlike: false, at: 100)
            #expect(FolderAncestry.latest(held, nil) == nil, "a look no pass told leaves the held one in place")
            #expect(FolderAncestry.latest(held, FolderSpelling.Look(listedAlike: true, at: 50))?.listedAlike == false)
            #expect(FolderAncestry.latest(held, FolderSpelling.Look(listedAlike: true, at: 150))?.listedAlike == true)
            #expect(FolderAncestry.latest(nil, held)?.listedAlike == false)
        }

        /// B15m: "never dropped without its notes read". A window shows
        /// t/P/a; P is deleted with a and made again (`rm -r P; mkdir -p P/a`), no pair anywhere.
        /// The window reads a's note alone, finds the new a at the path and holds the folders
        /// above it: P is let go of, and its note is read then (`release` reads the kqueue
        /// first). P is seen deleted, so B9 runs for it: the new P is given P's choice, as a
        /// folder made again is. Let go of with its note unread, P was told "left" only, its row
        /// kept P's mark, and the new P was refused it.
        @Test func folderAboveDeletedWithItsNoteReadAsItIsLetGoOfIsSeenDeleted() async throws {
            try make("t", "t/P", "t/P/a")
            for folder in ["t", "t/P", "t/P/a"] { try backdate(folder) }
            let p = try inode("t/P")
            let a = try inode("t/P/a")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/P"), on: windowVolume, text15, madeFor: Int64(p))
            try insert(key("t/P/a"), on: windowVolume, bySize, madeFor: Int64(a))
            let controller = try await window(store, at: "t/P/a")
            defer { controller.close() }
            #expect(controller.fileArea.settings.sortKey == .size)
            let held = controller.heldForTesting
            let shown = try #require(held.shown)
            let above = try #require(held.above.first)
            #expect(above.inode == p)

            try FileManager.default.removeItem(atPath: path("t/P"))
            try make("t/P", "t/P/a")
            let newA = try inode("t/P/a")
            let newP = try inode("t/P")
            // a's note alone at the window's read (and nothing in the 2 ms after it); P's comes at
            // the next read, the one made as P is let go of. Once all are taken, reads take none.
            held.deliveriesForTesting = [[(shown.descriptor, UInt32(NOTE_DELETE))], [], [(above.descriptor, UInt32(NOTE_DELETE))], []]
            controller.folderMayHaveChangedForTesting()
            // Read in that call, all of them; the kqueue's own word after (left unread, it keeps
            // the window looking).
            let unread = held.deliveriesForTesting?.count
            held.deliveriesForTesting = nil
            #expect(unread == 0, "P's note was not read as P was let go of")
            #expect(await eventually { controller.folder?.inode == newA && controller.isWatchingFolder && !controller.isBusy })
            let after = try marks()
            #expect(after["t/P"] == "NULL" || after["t/P"] == String(newP), "\(after)")
            #expect(store.overrides(for: try found("t/P")).textSize == 15, "the folder made again at P is refused P's choice")
        }

        /// B15m with B15i: a folder let go of nowhere to be found is taken
        /// for deleted. One of two folders listed alike is deleted with its subfolder while a
        /// window shows the subfolder, and its note never comes. Its row is marked for it. Let go
        /// of with its leaving untold, it is told as having left and taken for deleted (nowhere
        /// its descriptor proves): its row, marked for a folder that does not stand at its path,
        /// gets "owner unknown". Told only "left", the row kept the deleted folder's mark, which
        /// FAT gives a folder made later with the freed cluster [re-sticks F3].
        @Test func oneOfTwoDeletedUntoldKeepsNoMarkForItsInode() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            let x = try inode("t/X")
            let sub0 = try inode("t/X/sub")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(x, true, bytes("X")), (x + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: Int64(x))
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: Int64(sub0))
            let controller = try await window(store, at: "t/X/sub")
            defer { controller.close() }
            let held = controller.heldForTesting
            let sub = try #require(held.shown)
            let above = try #require(held.above.first)
            #expect(above.look?.listedAlike == true)

            try FileManager.default.removeItem(atPath: path("t/X"))
            try make("t/X", "t/X/sub")
            try backdate("t/X")
            try backdate("t/X/sub")
            let other = try inode("t/X")
            let otherSub = try inode("t/X/sub")
            model.set([t: [(other, true, bytes("X"))]])
            // The subfolder's note alone; X's never.
            held.deliveriesForTesting = [[(sub.descriptor, UInt32(NOTE_DELETE))], []]
            controller.folderMayHaveChangedForTesting()
            held.deliveriesForTesting = nil
            #expect(await eventually { controller.folder?.inode == otherSub && controller.isWatchingFolder && !controller.isBusy })
            let after = try marks()
            #expect(after["t/X"] == "-1", "the row of the deleted folder keeps its mark: \(after)")
            #expect(store.overrides(for: try found("t/X")).isEmpty)
            #expect(store.overrides(for: try found("t/X", inode: x)).isEmpty, "a folder given X's freed cluster is given X's row")
        }

        /// B15m: the shown folder let go of is told. A window shows one of
        /// two folders listed alike; it is deleted (the other one is left at the path) and the
        /// user goes to the parent before the window has read its note. The folder is let go of as
        /// the parent is held: its note is read then, and its leaving told. The rows without a
        /// mark at and below its key get "owner unknown"; the other folder is given none of them.
        /// Let go of silently, it was never told, and the other folder, listed alone now, was given
        /// the deleted one's choices.
        @Test func shownFolderLetGoOfAsTheUserLeavesIsTold() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            let x = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(x, true, bytes("X")), (x + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            defer { controller.close() }
            let held = controller.heldForTesting
            let shown = try #require(held.shown)
            #expect(held.above.first?.inode == t)

            try FileManager.default.removeItem(atPath: path("t/X"))
            try make("t/X", "t/X/sub")
            try backdate("t/X")
            try backdate("t/X/sub")
            model.set([t: [(try inode("t/X"), true, bytes("X"))]])
            // X's note, read as X is let go of (and nothing in the 2 ms after it).
            held.deliveriesForTesting = [[(shown.descriptor, UInt32(NOTE_DELETE))], []]
            #expect(controller.navigate(to: url("t")))
            let unread = held.deliveriesForTesting?.count
            held.deliveriesForTesting = nil
            #expect(unread == 0, "X's note was not read as X was let go of")
            #expect(await shows(controller, "t"))
            let after = try marks()
            #expect(after["t/X"] == "-1" && after["t/X/sub"] == "-1", "\(after)")
            #expect(store.overrides(for: try found("t/X")).isEmpty, "the other folder is given the deleted one's choices")
            #expect(store.overrides(for: try found("t/X/sub")).isEmpty)
        }

        /// B15m: the folders let go of as a window closes are told. A
        /// window shows one of two folders listed alike; it is deleted (the other one is left at
        /// the path) and the window is closed before it has read the note. Its note is read as it
        /// is let go of, and its leaving told: the rows without a mark at and below its key get
        /// "owner unknown", and the other folder is given none of them in a later window.
        @Test func folderLetGoOfAsItsWindowClosesIsTold() async throws {
            try make("t", "t/X", "t/X/sub")
            try backdate("t")
            let x = try inode("t/X")
            let t = try inode("t")
            let model = Model()
            model.set([t: [(x, true, bytes("X")), (x + 1_000_000, true, bytes("X"))]])
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X")
            let held = controller.heldForTesting
            let shown = try #require(held.shown)

            try FileManager.default.removeItem(atPath: path("t/X"))
            try make("t/X", "t/X/sub")
            try backdate("t/X")
            try backdate("t/X/sub")
            model.set([t: [(try inode("t/X"), true, bytes("X"))]])
            held.deliveriesForTesting = [[(shown.descriptor, UInt32(NOTE_DELETE))], []]
            controller.close()
            let unread = held.deliveriesForTesting?.count
            held.deliveriesForTesting = nil
            #expect(unread == 0, "X's note was not read as the window closed")
            let after = try marks()
            #expect(after["t/X"] == "-1" && after["t/X/sub"] == "-1", "\(after)")
            #expect(store.overrides(for: try found("t/X")).isEmpty, "the other folder is given the deleted one's choices")
        }

        /// B15m: "told once, unless it is held at a place again". A window
        /// on t/X/sub sees X renamed Y: X's departure is told (its `Held` marked told) and the
        /// window holds it again at t/Y. Later Y is one of two folders listed alike, and it is
        /// deleted with its subfolder; Y's note never comes. Held again at a place, Y can be told
        /// again: let go of, its leaving is told, and the rows without a mark at and below t/Y
        /// get "owner unknown". Still marked told from the rename, it was let go of silently and
        /// the other folder was given Y's choices.
        @Test func folderToldMovedAndHeldAgainIsToldWhenItLeavesAgain() async throws {
            try make("t", "t/X", "t/X/sub")
            for folder in ["t", "t/X", "t/X/sub"] { try backdate(folder) }
            let t = try inode("t")
            let x = try inode("t/X")
            let model = Model()
            Self.use(model)
            defer { FolderSpelling.setListingForTesting(nil) }
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: nil)
            try insert(key("t/X/sub"), on: windowVolume, bySize, madeFor: nil)
            let controller = try await window(store, at: "t/X/sub")
            defer { controller.close() }
            let held = controller.heldForTesting

            #expect(rename(path("t/X"), path("t/Y")) == 0)
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, "t/Y/sub"))
            // The rows went with the rename (the subfolder's is marked for it, as the window was given it).
            #expect(try marks()["t/Y"] == "NULL")
            // Y is one of two folders listed alike now, as the window's next look finds.
            model.set([t: [(x, true, bytes("Y")), (x + 1_000_000, true, bytes("Y"))]])
            FolderSpelling.forgetAll()
            controller.folderMayHaveChangedForTesting()
            #expect(await shows(controller, "t/Y/sub"))
            let sub = try #require(held.shown)
            let above = try #require(held.above.first)
            #expect(above.inode == x)
            #expect(above.look?.listedAlike == true)

            try FileManager.default.removeItem(atPath: path("t/Y"))
            try make("t/Y", "t/Y/sub")
            try backdate("t/Y")
            try backdate("t/Y/sub")
            let otherSub = try inode("t/Y/sub")
            model.set([t: [(try inode("t/Y"), true, bytes("Y"))]])
            // The subfolder's note alone; Y's never.
            held.deliveriesForTesting = [[(sub.descriptor, UInt32(NOTE_DELETE))], []]
            controller.folderMayHaveChangedForTesting()
            held.deliveriesForTesting = nil
            #expect(await eventually { controller.folder?.inode == otherSub && controller.isWatchingFolder && !controller.isBusy })
            let after = try marks()
            #expect(after["t/Y"] == "-1" && after["t/Y/sub"] == "-1", "\(after)")
            #expect(store.overrides(for: try found("t/Y")).isEmpty, "the other folder is given Y's choices")
        }

        /// B15m with the second reading of a respelling. A window on
        /// t/X/sub; X is moved away and the subfolder put back into a new X (`mv X Z; mkdir X;
        /// mv Z/sub X/sub`), unseen. The user then goes to a folder of another volume (not keyed
        /// by listing): the old X is let go of there, not at its place, and the kqueue read for it
        /// tells NOTE_DELETE first and NOTE_RENAME in the second reading, as a respelling or a
        /// rename sometimes comes. Read once more, it is a move: X's row keeps its mark, and the
        /// new X is refused it. Read once, it was taken for a deletion seen (B9): the mark was
        /// cleared, and the new X was given the choices of the folder moved away.
        @Test func folderLetGoOfAsTheWindowLeavesTheVolumeIsReadTwiceForARespelling() async throws {
            try make("t", "t/X", "t/X/sub", "u")
            for folder in ["t", "t/X", "t/X/sub", "u"] { try backdate(folder) }
            let x = try inode("t/X")
            let store = try openStore()
            defer { store.close() }
            try insert(key("t/X"), on: windowVolume, text15, madeFor: Int64(x))
            let controller = try await window(store, at: "t/X/sub")
            defer { controller.close() }
            let held = controller.heldForTesting
            let above = try #require(held.above.first)
            #expect(above.inode == x)
            let descriptor = above.descriptor

            #expect(rename(path("t/X"), path("t/Z")) == 0)
            try make("t/X")
            #expect(rename(path("t/Z/sub"), path("t/X/sub")) == 0)
            let newX = try inode("t/X")
            controller.findsFoldersKeyedByPathForTesting = false
            held.deliveriesForTesting = [[(descriptor, UInt32(NOTE_DELETE))], [(descriptor, UInt32(NOTE_RENAME))]]
            #expect(controller.navigate(to: url("u")))
            let unread = held.deliveriesForTesting?.count
            held.deliveriesForTesting = nil
            #expect(unread == 0, "the second reading was not made")
            #expect(await shows(controller, "u"))
            #expect(try marks()["t/X"] == String(x), "X's mark was cleared as for a deletion")
            #expect(store.overrides(for: try found("t/X", inode: newX)).isEmpty, "the new X is given the moved folder's choices")
        }
    }
}

/// Stops one statement of a connection with SQLITE_INTERRUPT once SQLite's machine has run
/// `after` instructions in it (`sqlite3_progress_handler`): a read that ends with an error.
/// Other statements run on.
nonisolated final class Interrupter: @unchecked Sendable {
    let statement: String
    let after: Int
    private var connection: OpaquePointer?
    private var count = 0
    private(set) var interrupted = false

    init(statement: String, after: Int) {
        self.statement = statement
        self.after = after
    }

    /// Kept until `remove`: SQLite holds only a pointer to it.
    func install(on connection: OpaquePointer) {
        self.connection = connection
        sqlite3_progress_handler(
            connection, 1,
            { context in
                guard let context else { return 0 }
                return Unmanaged<Interrupter>.fromOpaque(context).takeUnretainedValue().tick()
            }, Unmanaged.passUnretained(self).toOpaque())
    }

    func remove() {
        if let connection { sqlite3_progress_handler(connection, 0, nil, nil) }
        connection = nil
    }

    private func tick() -> Int32 {
        guard let connection else { return 0 }
        var current = sqlite3_next_stmt(connection, nil)
        while let candidate = current {
            if sqlite3_stmt_busy(candidate) != 0, let text = sqlite3_sql(candidate), String(cString: text) == statement {
                count += 1
                guard count > after else { return 0 }
                interrupted = true
                return 1
            }
            current = sqlite3_next_stmt(connection, candidate)
        }
        return 0
    }
}
