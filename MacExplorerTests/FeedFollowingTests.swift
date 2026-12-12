import Foundation
import SQLite3
import Synchronization
import Testing

@testable import MacExplorer

/// Rule B18 through the store: the feed of a FAT or exFAT volume moves rows with a stamp to
/// the keys where `lstat` finds their folders after renames no window saw; rows a window's
/// move replaced are kept and written at their folders (W2); a plan never writes over a change
/// made since it read the rows. Played on the scratch tree, which stands in for the volume:
/// events from a fake source, timers on a fake clock, the real `lstat` (or a fake probe for
/// what the test machine cannot make).
@Suite("Settings follow folders renamed where no window saw")
@MainActor
struct FeedFollowingTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func rig(probe: (any FeedProbe)? = nil, store: FolderSettingsStore? = nil) async throws -> FeedRig {
        try await FeedRig(scratch, store: store, probe: probe, clock: FakeFeedClock())
    }

    /// Text sizes as the store gives them to the folders standing at these places now.
    private func shown(_ rig: FeedRig, _ places: [String]) throws -> [Int?] {
        rig.store.discardCache()
        return try places.map { try rig.store.overrides(for: rig.listed($0)).textSize }
    }

    /// S1's tree, each folder with its own text size: Photos 15, Photos/2024 11, Archive 14,
    /// Archive/2024 12.
    private func s1Tree(_ rig: FeedRig) throws {
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Photos/2024")) { $0.textSize = 11 }
        rig.store.update(try rig.listed("r/Archive")) { $0.textSize = 14 }
        rig.store.update(try rig.listed("r/Archive/2024")) { $0.textSize = 12 }
    }

    private func makeS1Folders() throws {
        try scratch.makeFolder("r/Photos/2024")
        try scratch.makeFolder("r/Archive/2024")
    }

    /// What a window's last look told: not listed alike (rule B15h).
    private func departure(_ folder: FolderIdentity) -> FolderSettingsStore.Departure {
        FolderSettingsStore.Departure(
            key: folder.key, inode: folder.inode, mount: folder.volumeRootPath, seenThereAt: Date().timeIntervalSince1970 - 5,
            look: FolderSpelling.Look(listedAlike: false, at: Date().timeIntervalSince1970 - 5))
    }

    /// A place on the scratch volume, whether a folder stands there or not, known as a listed one.
    private func place(_ rig: FeedRig, _ relative: String, inode: UInt64) throws -> FolderIdentity {
        let root = try scratch.identity("")
        return FolderIdentity(
            key: FolderKey(volume: rig.volume, path: try rig.key(relative)), url: scratch.url(relative), inode: inode,
            volumeRootPath: root.volumeRootPath, supportsPersistentIDs: false, keyedByListing: true)
    }

    /// The keys the store posted changes for while `body` ran.
    private func posted(_ rig: FeedRig, during body: () async throws -> Void) async rethrows -> [String] {
        let keys = Keys()
        let observer = NotificationCenter.default.addObserver(
            forName: FolderSettingsStore.didChangeNotification, object: rig.store, queue: nil
        ) { notification in
            keys.add((notification.userInfo?[FolderSettingsStore.keyUserInfoKey] as? FolderKey)?.path ?? "*")
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await body()
        return keys.all
    }

    // MARK: Renames no window saw

    @Test func renameNoWindowSawMovesTheFolderAndItsSubfolders() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/P/a")) { $0.textSize = 11 }
        let stamps = try [rig.stamp("r/P"), rig.stamp("r/P/a")]
        try rig.rename("r/P", "r/Q")
        await rig.settle()
        #expect(try shown(rig, ["r/Q", "r/Q/a"]) == [15, 11])
        let rows = try rig.rows()
        #expect(rows.keys.sorted() == ["r/Q", "r/Q/a"])
        #expect(rows["r/Q"] == FeedRig.Row(textSize: 15, mark: Int64(stamps[0].inode), birth: stamps[0].birth))
        #expect(rows["r/Q/a"] == FeedRig.Row(textSize: 11, mark: Int64(stamps[1].inode), birth: stamps[1].birth))
    }

    @Test func swapThroughATemporaryNameWithNoWindow() async throws {
        try makeS1Folders()
        let rig = try await rig()
        try s1Tree(rig)
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        await rig.settle()
        #expect(try shown(rig, ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"]) == [15, 11, 14, 12])
        #expect(try rig.rows().keys.sorted() == ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"])
    }

    @Test func rowsAWindowLeftAtTmpGoToTheirFolder() async throws {
        try makeS1Folders()
        let rig = try await rig()
        try s1Tree(rig)
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Photos", "r/tmp")
        // A window saw the first rename only (M1): the rows went to r/tmp.
        rig.store.foldersMoved([(photos, try rig.listed("r/tmp"))], seen: [departure(photos)])
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        await rig.settle()
        #expect(try shown(rig, ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"]) == [15, 11, 14, 12])
        #expect(try rig.rows().keys.sorted() == ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"])
    }

    /// Critic F1: a window that saw Photos go to Archive moves old Photos' rows over old
    /// Archive's. Those are displaced (W2), and the feed writes them where old Archive went.
    @Test(arguments: [false, true])
    func windowMoveOverTheOtherFoldersRowsIsRestoredByTheFeed(throughTmp: Bool) async throws {
        try makeS1Folders()
        let rig = try await rig()
        try s1Tree(rig)
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Photos", "r/tmp")
        if throughTmp { rig.store.foldersMoved([(photos, try rig.listed("r/tmp"))], seen: [departure(photos)]) }
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        let tmp = try place(rig, "r/tmp", inode: photos.inode)
        rig.store.foldersMoved([(throughTmp ? tmp : photos, try rig.listed("r/Archive"))])
        #expect(rig.store.displacedRows(on: rig.volume).count == 2)
        await rig.settle()
        #expect(try shown(rig, ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"]) == [15, 11, 14, 12])
        #expect(rig.status?.restored == 2)
        #expect(rig.store.displacedRows(on: rig.volume).isEmpty)
    }

    @Test func noDisplacedRowsWithoutAFeed() throws {
        try makeS1Folders()
        let store = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        let photos = try FeedRigFree.listed(scratch, "r/Photos")
        store.update(photos) { $0.textSize = 15 }
        store.update(try FeedRigFree.listed(scratch, "r/Archive")) { $0.textSize = 14 }
        try scratch.move("r/Archive", to: "r/Elsewhere")
        try scratch.move("r/Photos", to: "r/Archive")
        store.foldersMoved([(photos, try FeedRigFree.listed(scratch, "r/Archive"))])
        #expect(store.displacedCountForTesting == 0)
    }

    @Test func displacedRowsExpireAfter60Seconds() async throws {
        try makeS1Folders()
        let rig = try await rig()
        let now = Keys.Clock(Date().timeIntervalSince1970)
        rig.store.clock = { now.value }
        try s1Tree(rig)
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        rig.store.foldersMoved([(photos, try rig.listed("r/Archive"))])
        #expect(rig.store.displacedRows(on: rig.volume).count == 2)
        now.value += 61
        #expect(rig.store.displacedRows(on: rig.volume).isEmpty)
        await rig.settle()
        // Lost, as before the feed: old Archive shows the defaults, and no folder another's.
        #expect(try shown(rig, ["r/Archive", "r/Photos"]) == [15, nil])
    }

    @Test func destinationRowWithoutABirthIsReplacedAsToday() async throws {
        try makeS1Folders()
        let rig = try await rig()
        try s1Tree(rig)
        try rig.sql("UPDATE folder_views SET made_for_birth = NULL WHERE path = '\(try rig.key("r/Archive"))'")
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        rig.store.foldersMoved([(photos, try rig.listed("r/Archive"))])
        // Only Archive/2024's row had a stamp.
        #expect(rig.store.displacedRows(on: rig.volume).map(\.key) == [try rig.key("r/Archive/2024")])
    }

    @Test func rowMovedToTmpSubfolderIsFoundThroughTwoMovers() async throws {
        try makeS1Folders()
        let rig = try await rig()
        try s1Tree(rig)
        // A stale window move left old Archive/2024's row at r/tmp/2024.
        try rig.sql("UPDATE folder_views SET path = '\(try rig.key("r/tmp/2024"))' WHERE path = '\(try rig.key("r/Archive/2024"))'")
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        await rig.settle()
        #expect(try shown(rig, ["r/Photos/2024"]) == [12])
        #expect(try rig.rows()["r/tmp/2024"] == nil)
    }

    @Test func nestedRenamesChildThenParent() async throws {
        try scratch.makeFolder("r/Photos/2024/Jan")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Photos/2024")) { $0.textSize = 11 }
        rig.store.update(try rig.listed("r/Photos/2024/Jan")) { $0.textSize = 12 }
        try rig.rename("r/Photos/2024", "r/Photos/2025")
        try rig.rename("r/Photos", "r/Pictures")
        await rig.settle()
        #expect(try shown(rig, ["r/Pictures", "r/Pictures/2025", "r/Pictures/2025/Jan"]) == [15, 11, 12])
        #expect(try rig.rows().keys.sorted() == ["r/Pictures", "r/Pictures/2025", "r/Pictures/2025/Jan"])
    }

    @Test func nestedRenamesParentThenChild() async throws {
        try scratch.makeFolder("r/Photos/2024/Jan")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Photos/2024")) { $0.textSize = 11 }
        rig.store.update(try rig.listed("r/Photos/2024/Jan")) { $0.textSize = 12 }
        try rig.rename("r/Photos", "r/Pictures")
        try rig.rename("r/Pictures/2024", "r/Pictures/2025")
        await rig.settle()
        #expect(try shown(rig, ["r/Pictures", "r/Pictures/2025", "r/Pictures/2025/Jan"]) == [15, 11, 12])
        #expect(try rig.rows().keys.sorted() == ["r/Pictures", "r/Pictures/2025", "r/Pictures/2025/Jan"])
    }

    @Test func relevanceClosureFindsParrenWithOnlyTheChildsRow() async throws {
        try scratch.makeFolder("r/Photos/2024")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/Photos/2024")) { $0.textSize = 11 }
        try rig.rename("r/Photos", "r/Pictures")
        try rig.rename("r/Pictures/2024", "r/Pictures/2025")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/Pictures/2025"])
    }

    @Test func chainAndBack() async throws {
        try scratch.makeFolder("r/A1")
        try scratch.makeFolder("r/Photos")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/A1")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 14 }
        try rig.rename("r/A1", "r/A2")
        try rig.rename("r/A2", "r/A3")
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Photos", "r/tmp")
        rig.store.foldersMoved([(photos, try rig.listed("r/tmp"))], seen: [departure(photos)])
        try rig.rename("r/tmp", "r/Photos")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/A3", "r/Photos"])
        #expect(try shown(rig, ["r/A3", "r/Photos"]) == [15, 14])
    }

    @Test func caseOnlyRenameIsRespelled() async throws {
        try scratch.makeFolder("r/P")
        let root = try scratch.identity("")
        let real = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let probe = ScratchProbe(base: VolumeFeedProbe(mount: root.volumeRootPath, device: info.st_dev), rootKey: root.key.path, realRoot: real)
        let rig = try await rig(probe: probe)
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/p")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/p"])
    }

    @Test func rowsWithoutAStampNeverMove() async throws {
        for name in ["A", "B", "C"] { try scratch.makeFolder("r/" + name) }
        let rig = try await rig()
        try rig.insert("r/A", textSize: 15, mark: nil, birth: nil)
        try rig.insert("r/B", textSize: 14, mark: -1, birth: nil)
        try rig.insert("r/C", textSize: 13, mark: Int64(try rig.inode("r/C")), birth: nil)
        for name in ["A", "B", "C"] { try rig.rename("r/" + name, "r/" + name + "2") }
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/A", "r/B", "r/C"])
    }

    /// Critic F2, modelled: FAT gave a deleted folder's inode to a new folder. The stale row's
    /// stamp names the deleted folder: its birth is not the new folder's, so it stays.
    @Test(arguments: [false, true])
    func staleMarkWithAReusedInodeIsNotFollowed(window: Bool) async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        let k = { (relative: String) in try rig.key(relative) }
        try rig.insert("r/Photos", textSize: 14, mark: 6, birth: 600)
        try rig.insert("r/Photos/Jan", textSize: 15, mark: 21, birth: 2100)
        try probe.set(k("r/Old"), FeedStamp(inode: 5, birth: 500))
        try probe.set(k("r/Old/Jan"), FeedStamp(inode: 21, birth: 9999))
        try probe.set(k("r/Archive"), FeedStamp(inode: 6, birth: 600))
        rig.source.rename(5, try k("r/Archive"), try k("r/Old"))
        rig.source.rename(6, try k("r/Photos"), try k("r/Archive"))
        if window {
            // A window saw Photos go to Archive: it took both rows along.
            let photos = try place(rig, "r/Photos", inode: 6)
            rig.store.foldersMoved([(photos, try place(rig, "r/Archive", inode: 6))])
        }
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/Old/Jan"] == nil)
        #expect(rows["r/Archive"]?.textSize == 14)
    }

    @Test func inodeReusedInTheSameBurstIsNotFollowed() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        try rig.insert("r/X", textSize: 15, mark: 7, birth: 700)
        probe.set(try rig.key("r/Z"), FeedStamp(inode: 7, birth: 800))
        rig.source.removed(7, try rig.key("r/X"))
        rig.source.rename(7, try rig.key("r/Y"), try rig.key("r/Z"))
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/X"])
    }

    @Test func removedBitsOnARenamedFolderAreIgnored() async throws {
        try scratch.makeFolder("r/A")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/A")) { $0.textSize = 15 }
        let inode = try rig.inode("r/A")
        try scratch.move("r/A", to: "r/A2")
        let dir = FolderEventParser.isDirFlag | FolderEventParser.renamedFlag
        rig.source.push([
            RawFolderEvent(id: 5001, path: try rig.key("r/A"), flags: dir | 0x100, fileID: inode),
            RawFolderEvent(id: 5002, path: try rig.key("r/A2"), flags: dir | FolderEventParser.removedFlag, fileID: inode),
        ])
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/A2"])
    }

    @Test func subfolderMovedOutEarlierStays() async throws {
        try scratch.makeFolder("r/Photos/2024")
        try scratch.makeFolder("r/Elsewhere")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Photos/2024")) { $0.textSize = 11 }
        try rig.rename("r/Photos/2024", "r/Elsewhere/2024", told: false)
        try rig.rename("r/Photos", "r/Pictures")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/Photos/2024", "r/Pictures"])
    }

    @Test func placeNotProvableLeavesRows() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        try rig.rename("r/Q", "r/Q2", told: false)
        let keys = await posted(rig) { await rig.settle() }
        #expect(keys.isEmpty)
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        #expect(rig.status?.writes == 0)
    }

    // MARK: Drops and stops

    @Test func dropDiscardsTheBurst() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        rig.source.mustScan()
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        #expect(rig.status?.drops == 1)
    }

    @Test func eventsAfterADropAreFollowed() async throws {
        try scratch.makeFolder("r/P")
        try scratch.makeFolder("r/S")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/S")) { $0.textSize = 14 }
        try rig.rename("r/P", "r/Q")
        rig.source.mustScan()
        try rig.rename("r/S", "r/T")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/P", "r/T"])
    }

    @Test func planDiscardedWhenTheVolumeGoes() async throws {
        try scratch.makeFolder("r/P")
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let root = try scratch.identity("")
        let gated = GatedProbe(VolumeFeedProbe(mount: root.volumeRootPath, device: info.st_dev))
        let rig = try await rig(probe: gated)
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        (rig.clock as? FakeFeedClock)?.advance(by: 1)
        let end = Date().addingTimeInterval(10)
        while gated.entered.load(ordering: .relaxed) == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gated.entered.load(ordering: .relaxed) > 0, "the plan did not start")
        rig.mounts.set([])
        rig.feeds.volumeUnmounted(at: rig.mount)
        gated.release()
        _ = await rig.feeds.settle(timeout: 10)
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        #expect(!rig.store.feedFollows(rig.volume))
    }

    // MARK: Collisions

    @Test func destinationRowOfTheSameFolderWins() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        let p = try rig.listed("r/P")
        rig.store.update(p) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        // The folder already has its row at Q, written there by a window since.
        rig.store.update(try rig.listed("r/Q")) { $0.textSize = 20 }
        await rig.settle()
        #expect(try shown(rig, ["r/Q"]) == [20])
        #expect(try rig.rows()["r/P"]?.textSize == 15)
    }

    @Test func staleRowAtTheDestinationIsReplaced() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        // Rows of folders long gone: no mark, owner unknown, another folder's mark.
        try rig.insert("r/Q", textSize: 9, mark: nil, birth: nil)
        try rig.insert("r/R", textSize: 9, mark: -1, birth: nil)
        try rig.insert("r/S", textSize: 9, mark: 4_000_000_000, birth: 1)
        try rig.rename("r/P", "r/Q")
        await rig.settle()
        #expect(try shown(rig, ["r/Q"]) == [15])
        try rig.rename("r/Q", "r/R")
        await rig.settle()
        #expect(try shown(rig, ["r/R"]) == [15])
        try rig.rename("r/R", "r/S")
        await rig.settle()
        #expect(try shown(rig, ["r/S"]) == [15])
        #expect(try rig.rows().keys.sorted() == ["r/S"])
    }

    @Test func twinsRowAtANameListedAlikeIsNeverReplaced() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        try rig.insert("r/P", textSize: 15, mark: 10, birth: 100)
        try rig.insert("r/Q", textSize: 9, mark: 99, birth: 990)
        probe.set(try rig.key("r/Q"), FeedStamp(inode: 10, birth: 100))
        probe.listAlike(try rig.key("r/Q"))
        rig.source.rename(10, try rig.key("r/P"), try rig.key("r/Q"))
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/Q"]?.textSize == 9)
        #expect(rows["r/P"]?.textSize == 15)
    }

    @Test func occupantMarkedForAPlacedMoverIsNeverReplaced() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        // Old Archive's row is displaced... modelled as a row left at r/Archive; old Photos' own
        // row sits at r/Photos without a birth (it cannot move), and old Photos stands at r/Archive.
        try rig.insert("r/Photos", textSize: 15, mark: 1, birth: nil)
        try rig.insert("r/Archive", textSize: 14, mark: 3, birth: 300)
        probe.set(try rig.key("r/Archive"), FeedStamp(inode: 1, birth: 100))
        probe.set(try rig.key("r/Photos"), FeedStamp(inode: 3, birth: 300))
        rig.source.rename(1, try rig.key("r/Photos"), try rig.key("r/tmp"))
        rig.source.rename(3, try rig.key("r/Archive"), try rig.key("r/Photos"))
        rig.source.rename(1, try rig.key("r/tmp"), try rig.key("r/Archive"))
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/Photos"]?.textSize == 15)
        #expect(rows["r/Archive"]?.textSize == 14)
    }

    @Test func twoRowsForOneTargetKeepTheLatest() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        try rig.insert("r/P", textSize: 15, mark: 10, birth: 100, updated: 5)
        try rig.insert("r/p2", textSize: 16, mark: 10, birth: 100, updated: 9)
        probe.set(try rig.key("r/Q"), FeedStamp(inode: 10, birth: 100))
        rig.source.rename(10, try rig.key("r/P"), try rig.key("r/p2"))
        rig.source.rename(10, try rig.key("r/p2"), try rig.key("r/Q"))
        await rig.settle()
        let rows = try rig.rows()
        #expect(rows["r/Q"]?.textSize == 16)
        #expect(rows["r/P"]?.textSize == 15)
    }

    // MARK: The feed and the windows

    @Test func windowFollowingFirstThenFeedChangesNothing() async throws {
        try scratch.makeFolder("r/P/a")
        let rig = try await rig()
        let p = try rig.listed("r/P")
        rig.store.update(p) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/P/a")) { $0.textSize = 11 }
        try rig.rename("r/P", "r/Q")
        rig.store.foldersMoved([(p, try rig.listed("r/Q"))], seen: [departure(p)])
        let keys = await posted(rig) { await rig.settle() }
        #expect(keys.isEmpty)
        #expect(rig.status?.writes == 0)
        #expect(try rig.rows().keys.sorted() == ["r/Q", "r/Q/a"])
    }

    @Test func feedFirstThenStaleWindowMoveKeepsTheOtherFoldersRow() async throws {
        try makeS1Folders()
        let rig = try await rig()
        try s1Tree(rig)
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        await rig.settle()
        // A window tells, late, that old Photos went to r/tmp (W1, then the re-armed plan).
        rig.store.foldersMoved([(photos, try place(rig, "r/tmp", inode: photos.inode))], seen: [departure(photos)])
        await rig.settle()
        #expect(try shown(rig, ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"]) == [15, 11, 14, 12])
        #expect(try rig.rows().keys.sorted() == ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"])
    }

    @Test func writeSkipsARowChangedSinceThePlan() async throws {
        try scratch.makeFolder("r/Q")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/Q")) { $0.textSize = 15 }
        let row = try #require(try FeedRowReader(path: FolderIdentity.fileSystemPath(scratch.databaseURL)).rows(on: rig.volume).first)
        try rig.sql("UPDATE folder_views SET updated = updated + 1")
        let outcome = rig.store.applyFeedPlan(
            FeedPlan(volume: rig.volume, mount: rig.mount, moves: [FeedMove(row: row, to: try rig.key("r/R"))], replaced: []))
        #expect(outcome == .written(moved: 0, restored: 0))
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
    }

    @Test func writeDuringABatchRetries() async throws {
        try scratch.makeFolder("r/P")
        try scratch.makeFolder("r/S")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        let paused = Atomic<Int>(0)
        let resume = DispatchSemaphore(value: 0)
        rig.store.batchHooks = SettingsBatchWriter.Hooks(beforeCommit: {
            paused.add(1, ordering: .relaxed)
            resume.wait()
        })
        let s = try rig.listed("r/S")
        let batch = Task { try await rig.store.applyViewOptions(FolderViewOverrides(), to: [], on: s) }
        let end = Date().addingTimeInterval(10)
        while paused.load(ordering: .relaxed) < 1, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(rig.store.isWritingBatch)
        try rig.rename("r/P", "r/Q")
        (rig.clock as? FakeFeedClock)?.advance(by: 1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try rig.rows().keys.sorted() == ["r/P"])
        rig.store.batchHooks = nil
        resume.signal()
        _ = try await batch.value
        await rig.store.waitUntilBatchesEnd()
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
    }

    @Test func choiceMadeWhileAPlanRunsIsKept() async throws {
        try scratch.makeFolder("r/P")
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let root = try scratch.identity("")
        let gated = GatedProbe(VolumeFeedProbe(mount: root.volumeRootPath, device: info.st_dev))
        let rig = try await rig(probe: gated)
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        (rig.clock as? FakeFeedClock)?.advance(by: 1)
        let end = Date().addingTimeInterval(10)
        while gated.entered.load(ordering: .relaxed) == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gated.entered.load(ordering: .relaxed) > 0, "the plan did not start")
        rig.store.update(try rig.listed("r/Q")) { $0.textSize = 20 }
        gated.release()
        _ = await rig.feeds.settle(timeout: 10)
        #expect(try shown(rig, ["r/Q"]) == [20])
    }

    @Test func undoOfApplyFindsRowsTheFeedMoved() async throws {
        try scratch.makeFolder("r/P/a")
        try scratch.makeFolder("r/P/b")
        let home = try #require(FolderIdentity.canonicalPath(of: try scratch.makeFolder("home")))
        let rig = try await rig()
        let p = try rig.listed("r/P")
        rig.store.update(p) { $0.textSize = 15 }
        let policy = PrivacyPolicy(locations: ProtectedLocations(home: home), context: p.path, grantedRoots: [])
        let scan = try #require(
            SubfolderScanner.scan(source: p, includeHidden: false, policy: policy, cancel: CancelFlag(), found: ProgressCounter()))
        let record = try await rig.store.applyViewOptions(rig.store.overrides(for: p), to: scan.targets, on: p)
        #expect(try shown(rig, ["r/P/a", "r/P/b"]) == [15, 15])
        try rig.rename("r/P", "r/Q")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/Q", "r/Q/a", "r/Q/b"])
        try await rig.store.revert(record)
        #expect(try shown(rig, ["r/Q", "r/Q/a", "r/Q/b"]) == [15, nil, nil])
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
    }

    /// Critic F3: Restore to Defaults in Q, Q renamed Q2 where no window saw, then the undo.
    @Test func undoOfRestoreFollowsARenameNoWindowSaw() async throws {
        try scratch.makeFolder("r/Q")
        let rig = try await rig()
        let q = try rig.listed("r/Q")
        rig.store.update(q) { $0.textSize = 15 }
        let stamp = try rig.stamp("r/Q")
        // Restore to Defaults: the row goes.
        rig.store.set(FolderViewOverrides(), for: q)
        #expect(try rig.rows().isEmpty)
        let mark = rig.store.pathKeyedMoveMark
        try rig.rename("r/Q", "r/Q2")
        await rig.settle()
        let kept = try #require(rig.store.folder(q, followedSince: mark))
        rig.store.update(kept) { $0.textSize = 15 }
        let rows = try rig.rows()
        #expect(rows.keys.sorted() == ["r/Q2"])
        #expect(rows["r/Q2"] == FeedRig.Row(textSize: 15, mark: Int64(stamp.inode), birth: stamp.birth))
        try scratch.makeFolder("r/Q")
        #expect(try shown(rig, ["r/Q"]) == [nil])
    }

    @Test func placeNowRefusesARemovedInode() async throws {
        try scratch.makeFolder("r/Q")
        let rig = try await rig()
        let q = try rig.listed("r/Q")
        let mark = rig.store.pathKeyedMoveMark
        try rig.rename("r/Q", "r/Q2")
        rig.source.removed(q.inode, try rig.key("r/Q2"))
        #expect(rig.store.folder(q, followedSince: mark)?.key.path == q.key.path)
    }

    @Test func placeNowNeedsTheOldPath() async throws {
        try scratch.makeFolder("r/Q")
        let rig = try await rig()
        let q = try rig.listed("r/Q")
        let mark = rig.store.pathKeyedMoveMark
        try scratch.move("r/Q", to: "r/X")
        rig.source.rename(q.inode, try rig.key("r/X"), try rig.key("r/Q2"))
        try scratch.move("r/X", to: "r/Q2")
        #expect(rig.store.folder(q, followedSince: mark)?.key.path == q.key.path)
    }

    @Test func keptFolderAfter60SecondsBehavesAsToday() async throws {
        try scratch.makeFolder("r/Q")
        let rig = try await rig()
        let q = try rig.listed("r/Q")
        let mark = rig.store.pathKeyedMoveMark
        try rig.rename("r/Q", "r/Q2")
        let q2 = try rig.key("r/Q2")
        #expect(rig.store.folder(q, followedSince: mark)?.key.path == q2)
        (rig.clock as? FakeFeedClock)?.advance(by: 61)
        #expect(rig.store.folder(q, followedSince: mark)?.key.path == q.key.path)
    }

    // MARK: When plans run

    @Test func oneApplyAfterTheBurstIsQuiet() async throws {
        for name in ["A", "B", "C"] { try scratch.makeFolder("r/" + name) }
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock)
        let plans = rig.status?.plans ?? 0
        for name in ["A", "B", "C"] {
            rig.store.update(try rig.listed("r/" + name)) { $0.textSize = 15 }
        }
        for name in ["A", "B", "C"] {
            try rig.rename("r/" + name, "r/" + name + "2")
            clock.advance(by: 0.3)
        }
        _ = await rig.feeds.settle(timeout: 1)
        #expect(rig.status?.plans == plans)
        clock.advance(by: 0.3)
        _ = await rig.feeds.settle(timeout: 10)
        #expect(rig.status?.plans == plans + 1)
        #expect(try rig.rows().keys.sorted() == ["r/A2", "r/B2", "r/C2"])
    }

    @Test func longBurstAppliesEveryFiveSeconds() async throws {
        for index in 0..<15 { try scratch.makeFolder("r/F\(index)") }
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock)
        let plans = rig.status?.plans ?? 0
        for index in 0..<15 {
            try rig.rename("r/F\(index)", "r/G\(index)")
            clock.advance(by: 0.4)
        }
        _ = await rig.feeds.settle(timeout: 2)
        // One plan at 5 s, while events still came every 0.4 s.
        #expect(rig.status?.plans == plans + 1)
    }

    @Test func chainSplitAcrossTwoPlans() async throws {
        try scratch.makeFolder("r/A1")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/A1")) { $0.textSize = 15 }
        try rig.rename("r/A1", "r/A2")
        await rig.settle()
        try rig.rename("r/A2", "r/A3")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/A3"])
    }

    /// Critic E4: an idle feed does nothing, and a rename that concerns no row reads no window.
    @Test func noTimerNoPlanNoFlushWhileIdle() async throws {
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, clock: clock)
        #expect(clock.armed == 0)
        #expect(rig.flushCount == 0)
        #expect(rig.status?.plans == 1)
    }

    @Test func irrelevantRenameMakesNoFlushAndNoWrite() async throws {
        try scratch.makeFolder("r/P")
        try scratch.makeFolder("r/X")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/X", "r/Y")
        await rig.settle()
        #expect(rig.flushCount == 0)
        #expect(rig.status?.writes == 0)
    }

    @Test func onlyRowMovesAreLoggedForFolderFollowedSince() async throws {
        try makeS1Folders()
        let rig = try await rig()
        try s1Tree(rig)
        let photos = try rig.listed("r/Photos")
        let mark = rig.store.pathKeyedMoveMark
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        rig.store.foldersMoved([(photos, try rig.listed("r/Archive"))])
        await rig.settle()
        #expect(rig.status?.restored == 2)
        let archive = try rig.key("r/Archive")
        #expect(rig.store.folder(photos, followedSince: mark)?.key.path == archive)
    }

    @Test func feedPostsChangeForMovedKeysOnly() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        let keys = await posted(rig) { await rig.settle() }
        #expect(keys.sorted() == [try rig.key("r/P"), try rig.key("r/Q")].sorted())
    }

    @Test func feedRowQueryUsesThePathIndex() throws {
        _ = try FolderSettingsStore(databaseURL: scratch.databaseURL)
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        for (sql, lookup) in [
            (FeedRowReader.rowsQuery, "INDEX folder_views_path_only (volume=?)"),
            (FeedRowReader.occupantsQuery, "INDEX folder_views_path_only (volume=? AND path=?)"),
        ] {
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &statement, nil) == SQLITE_OK)
            var plan: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { plan.append(String(cString: sqlite3_column_text(statement, 3))) }
            sqlite3_finalize(statement)
            #expect(plan == ["SEARCH folder_views USING " + lookup], "\(plan)")
        }
    }

    @Test func moveIntoATrashIsLeftToTheWindowsRule() async throws {
        try scratch.makeFolder("r/P")
        try scratch.makeFolder("r/.Trashes/501")
        let rig = try await rig()
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/.Trashes/501/P")
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/P"])
    }
}

/// Identities of the scratch tree for tests that run without a feed.
@MainActor
enum FeedRigFree {
    static func listed(_ scratch: Scratch, _ relative: String) throws -> FolderIdentity {
        let found = try scratch.identity(relative)
        try #require(FolderIdentity.isRealInode(found.inode), "the scratch volume's inodes are above UInt32.max")
        return FolderIdentity(
            key: found.key, url: found.url, inode: found.inode, volumeRootPath: found.volumeRootPath,
            supportsPersistentIDs: false, keyedByListing: true)
    }
}

/// What a test collects from callbacks.
nonisolated final class Keys: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String] = []

    func add(_ key: String) { lock.withLock { keys.append(key) } }
    var all: [String] { lock.withLock { keys } }

    /// A time a test moves.
    final class Clock: @unchecked Sendable {
        var value: Double
        init(_ value: Double) { self.value = value }
    }
}
