import Darwin
import Foundation
import SQLite3
import Synchronization
import Testing

@testable import MacExplorer

/// Re-check of the follow round's fix pass: places of rule (a) and rule (b) no test pinned down.
@Suite("Births and the Trash rule at every place (follow re-check)")
@MainActor
struct BirthPlacesTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// The folder at `relative` as a window on a listed volume finds it, with its birth.
    private func found(_ rig: FeedRig, _ relative: String) throws -> FolderIdentity {
        var identity = try rig.listed(relative)
        identity.birth = try rig.stamp(relative).birth
        return identity
    }

    /// Collision rule 2 compares the mark only. FAT gave a deleted folder's inode to a new
    /// folder N; N was given a choice, then renamed (no window) to the deleted folder's name,
    /// where the deleted folder's row still stands with its mark and its own (earlier) birth.
    /// That row is not N's: N's own row should go to N's key, as a window's move does.
    @Test func renameOntoTheRowOfAnEarlierFolderWithItsInodeTakesTheFoldersOwnRow() async throws {
        try scratch.makeFolder("r/N")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let n = try rig.stamp("r/N")
        try rig.insert("r/N", textSize: 16, mark: Int64(n.inode), birth: n.birth)
        // The deleted folder's row: its inode, born one FAT tick earlier.
        try rig.insert("r/A", textSize: 11, mark: Int64(n.inode), birth: n.birth - 2)
        try rig.rename("r/N", "r/A")
        await rig.settle()
        rig.store.discardCache()
        let shown = rig.store.overrides(for: try found(rig, "r/A")).textSize
        let rows = try rig.rows().sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.textSize ?? 0)" }
        #expect(shown == 16, "N at r/A shows \(String(describing: shown)); rows \(rows)")
    }

    /// The same rename told by a window: the window's move takes N's row there (control).
    @Test func windowMoveOntoTheRowOfAnEarlierFolderWithItsInodeTakesTheFoldersOwnRow() throws {
        try scratch.makeFolder("r/N")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let rig = try FeedRigLite(scratch)
        let n = try rig.stamp("r/N")
        let old = try rig.found("r/N")
        try rig.insert(store, "r/N", textSize: 16, mark: Int64(n.inode), birth: n.birth)
        try rig.insert(store, "r/A", textSize: 11, mark: Int64(n.inode), birth: n.birth - 2)
        try scratch.move("r/N", to: "r/A")
        let new = try rig.found("r/A")
        store.foldersMoved([(old, new)], seen: nil)
        store.discardCache()
        #expect(store.overrides(for: new).textSize == 16)
    }

    /// Rule (a) in `legacyRow`: a row marked with this folder's inode under another spelling of
    /// its key, but made for an earlier folder (another birth), is not given. Its own row there
    /// (the same birth) is (control).
    @Test func aRowUnderAnotherSpellingMadeForAnEarlierFolderWithTheInodeIsRefused() throws {
        try scratch.makeFolder("t/Photos")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let rig = try FeedRigLite(scratch)
        var photos = try rig.found("t/Photos")
        photos.foundPath = try rig.key("t/photos")
        let stamp = try rig.stamp("t/Photos")
        try rig.insert(store, "t/photos", textSize: 15, mark: Int64(stamp.inode), birth: stamp.birth - 2)
        #expect(store.overrides(for: photos).textSize == nil)
        try rig.sql("UPDATE folder_views SET made_for_birth = \(stamp.birth) WHERE path = '\(try rig.key("t/photos"))'")
        store.discardCache()
        #expect(store.overrides(for: photos).textSize == 15)
    }

    /// Rule (a) in Restore to Defaults: the row at the folder's key marked with its inode for an
    /// earlier folder (another birth) is not this folder's to remove. Its own row is (control).
    @Test func restoreToDefaultsLeavesTheRowOfAnEarlierFolderWithTheInode() throws {
        try scratch.makeFolder("r/A")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let rig = try FeedRigLite(scratch)
        let a = try rig.found("r/A")
        let stamp = try rig.stamp("r/A")
        try rig.insert(store, "r/A", textSize: 12, mark: Int64(stamp.inode), birth: stamp.birth - 2)
        #expect(store.overrides(for: a).textSize == nil)
        store.set(FolderViewOverrides(), for: a)
        #expect(try rig.settings("r/A") == "{\"textSize\":12}")
        try rig.sql("UPDATE folder_views SET made_for_birth = \(stamp.birth) WHERE path = '\(try rig.key("r/A"))'")
        store.discardCache()
        #expect(store.overrides(for: a).textSize == 12)
        store.set(FolderViewOverrides(), for: a)
        #expect(try rig.settings("r/A") == nil)
    }

    /// Rule (a) in a choice made while the folder is away from its key (`set`, `.nothing`): the
    /// row there marked with its inode for an earlier folder (another birth) is not changed.
    /// Its own row there is (control).
    @Test func aChoiceMadeAwayLeavesTheRowOfAnEarlierFolderWithTheInode() throws {
        try scratch.makeFolder("r/A")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let rig = try FeedRigLite(scratch)
        let a = try rig.found("r/A")
        let stamp = try rig.stamp("r/A")
        try rig.insert(store, "r/A", textSize: 12, mark: Int64(stamp.inode), birth: stamp.birth - 2)
        try scratch.move("r/A", to: "r/B")
        var choice = FolderViewOverrides()
        choice.textSize = 16
        store.set(choice, for: a)
        #expect(try rig.settings("r/A") == "{\"textSize\":12}")
        try rig.sql("UPDATE folder_views SET made_for_birth = \(stamp.birth) WHERE path = '\(try rig.key("r/A"))'")
        store.discardCache()
        store.set(choice, for: a)
        #expect(try rig.settings("r/A") == "{\"textSize\":16}")
    }

    /// B18 (sticks F1), the other way: a folder kept for an undo, renamed where no window saw it,
    /// is followed past a folder made since at its old key with its inode (another birth).
    @Test func aKeptFolderIsFollowedPastAFolderMadeAtItsKeyWithItsInode() async throws {
        try scratch.makeFolder("r/Q")
        let probe = FakeFeedProbe()
        let rig = try await FeedRig(scratch, probe: probe, clock: FakeFeedClock())
        let real = try rig.stamp("r/Q")
        // The kept folder: the inode of the folder now at r/Q, born earlier.
        let kept = FolderIdentity(
            key: FolderKey(volume: rig.volume, path: try rig.key("r/Q")), url: scratch.url("r/Q"), inode: real.inode,
            volumeRootPath: rig.mount, supportsPersistentIDs: false, keyedByListing: true, foundBirth: .init(real.birth - 2))
        let mark = rig.store.pathKeyedMoveMark
        rig.source.rename(real.inode, try rig.key("r/Q"), try rig.key("r/Q2"))
        probe.set(try rig.key("r/Q2"), FeedStamp(inode: real.inode, birth: real.birth - 2))
        #expect(rig.store.folder(kept, followedSince: mark)?.key.path == (try rig.key("r/Q2")))
    }

    /// W1 with a made-up inode (code F2), with births: the window held X with no real inode and
    /// saw it renamed Y; the row at X is marked with X's inode for an earlier folder (another
    /// birth). It is not X's: it stays (`stands` compares the birth). X's own row goes (control).
    @Test(arguments: [false, true])
    func renameToldWithAMadeUpInodeLeavesTheRowOfAnEarlierFolder(own: Bool) throws {
        try scratch.makeFolder("r/X")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let rig = try FeedRigLite(scratch)
        let x = try rig.found("r/X")
        let stamp = try rig.stamp("r/X")
        try rig.insert(store, "r/X", textSize: 12, mark: Int64(stamp.inode), birth: own ? stamp.birth : stamp.birth - 2)
        try scratch.move("r/X", to: "r/Y")
        let y = try rig.found("r/Y")
        let departure = FolderSettingsStore.Departure(
            key: x.key, inode: UInt64.max - 4, mount: x.volumeRootPath, seenThereAt: Date().timeIntervalSince1970 - 5,
            look: FolderSpelling.Look(listedAlike: false, at: Date().timeIntervalSince1970 - 5))
        store.foldersMoved([(x, y)], seen: [departure])
        store.discardCache()
        #expect(try rig.settings(own ? "r/Y" : "r/X") == "{\"textSize\":12}")
        #expect(try rig.settings(own ? "r/X" : "r/Y") == nil)
    }

    /// Sticks F4 (R49): a plan armed by a window's move (displaced rows, no event) and stopped
    /// by an eject's approval runs once the hold is over and the volume is still mounted.
    @Test func aPlanArmedByAWindowMoveRunsAfterTheHoldWhenTheVolumeStays() async throws {
        try scratch.makeFolder("r/Photos")
        try scratch.makeFolder("r/Archive")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, rooted: true)
        func at(_ relative: String) throws -> FolderIdentity {
            let stamp = try rig.stamp(relative)
            return FolderIdentity(
                key: FolderKey(volume: rig.volume, path: try rig.key(relative)), url: scratch.url(relative),
                inode: stamp.inode, volumeRootPath: rig.mount, supportsPersistentIDs: false, keyedByListing: true,
                foundBirth: .init(stamp.birth))
        }
        let photos = try at("r/Photos")
        let archive = try rig.stamp("r/Archive")
        try rig.insert("r/Photos", textSize: 15, mark: Int64(photos.inode), birth: photos.birth)
        try rig.insert("r/Archive", textSize: 14, mark: Int64(archive.inode), birth: archive.birth)
        try rig.rename("r/Archive", "r/Elsewhere", told: false)
        try rig.rename("r/Photos", "r/Archive", told: false)
        let plans = rig.status?.plans ?? 0
        rig.store.foldersMoved([(photos, try at("r/Archive"))])
        try #require(rig.store.displacedRows(on: rig.volume).count == 1)
        try await Task.sleep(for: .milliseconds(100))
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(100))
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        let end = Date().addingTimeInterval(5)
        while (rig.status?.plans ?? 0) == plans, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect((rig.status?.plans ?? 0) > plans, "no plan ran after the hold")
        _ = await rig.feeds.settle(timeout: 5)
    }

    /// Sticks F4 (R48): at the hold's end a volume no longer mounted (its unmount went through,
    /// its notification not yet heard) is let go of: its stream stops and the plan put off does
    /// not run on it.
    @Test func aFeedWhoseVolumeWentDuringTheHoldIsLetGo() async throws {
        try scratch.makeFolder("r/P")
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(100))
        try rig.rename("r/P", "r/Q")
        clock.advance(by: 1)
        _ = await rig.feeds.settle(timeout: 5)
        // The stream stopped at the approval (follow re-check R3).
        try #require(rig.source.running.isEmpty)
        rig.mounts.setMounted(false)
        rig.mounts.set([])
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        let end = Date().addingTimeInterval(5)
        while !rig.feeds.statuses.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(rig.feeds.statuses.isEmpty, "the feed of a volume gone was kept")
        #expect(rig.source.starts.count == 1, "the stream of a volume gone was started again")
        _ = await rig.feeds.settle(timeout: 5)
        #expect(try rig.rows().keys.sorted() == ["r/P"], "a plan ran on a volume gone")
    }

    /// Sticks F5 (R43): a replay that ends during an eject's hold (the start's first plan and
    /// early marking) looks at nothing on the volume until the hold is over; then it runs.
    @Test func aReplayEndingDuringTheEjectHoldLooksAtNothingUntilItsEnd() async throws {
        try scratch.makeFolder("r/P")
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        let slow = SlowProbe(VolumeFeedProbe(mount: mount, device: info.st_dev), delay: 0)
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, probe: slow, clock: clock, start: false, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        rig.feeds.start()
        try await rig.waitForStream()
        rig.registry.cancelWalks(onVolumeAt: rig.mount, waitingUpTo: .milliseconds(10))
        // Past the registry's 5 s window, as in `noPlanLooksAtTheVolumeDuringTheEjectHold`.
        try await Task.sleep(for: .seconds(5.3))
        try rig.rename("r/P", "r/Q")
        let before = slow.looks.load(ordering: .relaxed)
        rig.source.historyDone()
        try await Task.sleep(for: .milliseconds(300))
        _ = await rig.feeds.settle(timeout: 5)
        #expect(slow.looks.load(ordering: .relaxed) == before, "the replay's plan looked at the volume during the hold")
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        clock.advance(by: ListedVolumeFeeds.ejectHold + 1)
        // The stream stopped at the approval, during its replay (follow re-check R3): it starts
        // again from the mount's history, which fseventsd replays whole.
        var end = Date().addingTimeInterval(5)
        while rig.source.running.count != 1, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(rig.source.starts.map(\.since) == [0, 0])
        rig.source.rename(p.inode, try rig.key("r/P"), try rig.key("r/Q"))
        rig.source.historyDone()
        end = Date().addingTimeInterval(5)
        while (try? rig.rows().keys.sorted()) != ["r/Q"], Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
        _ = await rig.feeds.settle(timeout: 5)
    }

    /// W1 when no window told what it saw (`seen` nil, R26): the departure built from the move
    /// carries the old identity's birth. A move told late for an earlier folder with the inode
    /// leaves the row of the folder made since at the old key.
    @Test func aLateMoveToldWithoutSeenLeavesTheRowOfTheFolderMadeWithItsInode() throws {
        try scratch.makeFolder("r/A")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let rig = try FeedRigLite(scratch)
        let a = try rig.found("r/A")
        store.update(a) { $0.textSize = 16 }
        let stamp = try rig.stamp("r/A")
        var earlier = a
        earlier.foundBirth = .init(stamp.birth - 2)
        let root = try scratch.identity("")
        let b = FolderIdentity(
            key: FolderKey(volume: root.key.volume, path: try rig.key("r/B")), url: scratch.url("r/B"), inode: 0,
            volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false, keyedByListing: true)
        store.foldersMoved([(earlier, b)])
        #expect(try rig.settings("r/A") == "{\"textSize\":16}")
        #expect(try rig.settings("r/B") == nil)
    }

    /// R25: a window's held folder tells, when it leaves, the birth `fstat` gave for it.
    @Test func aHeldFolderTellsItsBirthWhenItLeaves() throws {
        try scratch.makeFolder("r/H")
        let ancestry = FolderAncestry(onNote: {})
        ancestry.holdShown(scratch.url("r/H").path, keeping: false)
        let held = try #require(ancestry.shown)
        let stamp = try FeedRigLite(scratch).stamp("r/H")
        let departure = held.departure(from: try scratch.identity("r/H").key, mount: "/")
        #expect(departure.birth == stamp.birth)
    }

    /// Rule (b) in `legacyRow`: a folder in a Trash takes no row without a mark found under
    /// another spelling of its key.
    @Test func aFolderInATrashTakesNoUnmarkedRowUnderAnotherSpelling() throws {
        try scratch.makeFolder("t/.Trashes/501/Photos")
        try scratch.makeFolder("t/Other")
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let rig = try FeedRigLite(scratch)
        var photos = try rig.found("t/.Trashes/501/Photos")
        photos.foundPath = try rig.key("t/.Trashes/501/photos")
        try rig.insertUnmarked(store, "t/.Trashes/501/photos", textSize: 15)
        #expect(store.overrides(for: photos).textSize == nil)
        // Outside a Trash the same row is given (control).
        var other = try rig.found("t/Other")
        other.foundPath = try rig.key("t/other")
        try rig.insertUnmarked(store, "t/other", textSize: 14)
        #expect(store.overrides(for: other).textSize == 14)
    }
}

/// A few helpers for store tests on the scratch tree, without a feed.
@MainActor
struct FeedRigLite {
    let scratch: Scratch

    init(_ scratch: Scratch) throws { self.scratch = scratch }

    func key(_ relative: String) throws -> String { try scratch.identity("").key.path + "/" + relative }

    func stamp(_ relative: String) throws -> FeedStamp {
        var info = stat()
        try #require(lstat(scratch.url(relative).path, &info) == 0)
        return FeedStamp(
            inode: UInt64(info.st_ino),
            birth: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000)
    }

    /// As a window on a listed volume finds it, with its birth.
    func found(_ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode))
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true, foundBirth: .init(try stamp(relative).birth))
    }

    func insert(_ store: FolderSettingsStore, _ relative: String, textSize: Int, mark: Int64, birth: Double) throws {
        let volume = try scratch.identity("").key.volume
        try sql(
            "INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth) VALUES ('\(volume)', NULL, '\(try key(relative))', '{\"textSize\":\(textSize)}', 1, \(mark), \(birth))"
        )
        store.discardCache()
    }

    func insertUnmarked(_ store: FolderSettingsStore, _ relative: String, textSize: Int) throws {
        let volume = try scratch.identity("").key.volume
        try sql(
            "INSERT INTO folder_views(volume, inode, path, settings, updated) VALUES ('\(volume)', NULL, '\(try key(relative))', '{\"textSize\":\(textSize)}', 1)"
        )
        store.discardCache()
    }

    func settings(_ relative: String) throws -> String? {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT settings FROM folder_views WHERE inode IS NULL AND path = ?1", -1, &statement, nil) == SQLITE_OK
        else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_finalize(statement) }
        let path = try key(relative)
        sqlite3_bind_text(statement, 1, path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return String(cString: sqlite3_column_text(statement, 0))
    }

    func sql(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(FolderIdentity.fileSystemPath(scratch.databaseURL), &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "?"
            sqlite3_free(error)
            throw FolderSettingsStoreError.sqlite(code: 1, message: message)
        }
    }
}
