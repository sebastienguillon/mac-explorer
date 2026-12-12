import Foundation
import Testing

@testable import MacExplorer

/// Rule B17: when a feed starts, after its replay, a row without a mark whose folder stands at
/// its listed key gets that folder's mark and birth (B4, done at mount), and a marked row without
/// a birth whose folder stands at its key gets that folder's birth (one with another birth is
/// another folder's: sticks F7). A row a rename in the buffer touched, a
/// row under another spelling and a row at a name listed alike stay as they are. Then the feed
/// can follow those folders through renames no window sees.
@Suite("Rows get a stamp when the feed starts")
@MainActor
struct EarlyMarkingTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    /// A rig whose rows are written before the feed starts.
    private func rig(probe: (any FeedProbe)? = nil) async throws -> FeedRig {
        try await FeedRig(scratch, probe: probe, clock: FakeFeedClock(), start: false)
    }

    @Test func oldRowOfAStandingFolderGetsMarkAndBirth() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        try rig.insert("r/P", textSize: 15, mark: nil, birth: nil)
        try await rig.startAndReplay()
        let stamp = try rig.stamp("r/P")
        #expect(try rig.rows()["r/P"] == FeedRig.Row(textSize: 15, mark: Int64(stamp.inode), birth: stamp.birth))
        #expect(rig.status?.marked == 1)
    }

    @Test func markedRowGetsItsBirth() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        let stamp = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(stamp.inode), birth: nil)
        try await rig.startAndReplay()
        #expect(try rig.rows()["r/P"]?.birth == stamp.birth)
    }

    @Test func markedRowKeepsItsBirthWhenTheFolderAtItsKeyIsOneTickLater() async throws {
        // A folder made again at the row's key with the old inode, one FAT tick later: another
        // folder (rule a, sticks F7). The row keeps its birth, and that folder is refused it.
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        try rig.insert("r/P", textSize: 15, mark: 10, birth: 100)
        probe.set(try rig.key("r/P"), FeedStamp(inode: 10, birth: 102))
        try await rig.startAndReplay()
        #expect(try rig.rows()["r/P"] == FeedRig.Row(textSize: 15, mark: 10, birth: 100))
    }

    @Test func markedRowOfAFolderAwayGetsNoBirth() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        let stamp = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(stamp.inode), birth: nil)
        try scratch.move("r/P", to: "r/Away")
        try await rig.startAndReplay()
        #expect(try rig.rows()["r/P"] == FeedRig.Row(textSize: 15, mark: Int64(stamp.inode), birth: nil))
    }

    @Test func oldRowAtANameListedAlikeStaysUnmarked() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        try rig.insert("r/P", textSize: 15, mark: nil, birth: nil)
        probe.set(try rig.key("r/P"), FeedStamp(inode: 10, birth: 100))
        probe.listAlike(try rig.key("r/P"))
        try await rig.startAndReplay()
        #expect(try rig.rows()["r/P"]?.mark == nil)
    }

    @Test func oldRowTouchedByRecentOrReplayedEventsStaysUnmarked() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        try rig.insert("r/P/a", textSize: 15, mark: nil, birth: nil)
        try rig.insert("r/S", textSize: 14, mark: nil, birth: nil)
        probe.set(try rig.key("r/P/a"), FeedStamp(inode: 11, birth: 110))
        probe.set(try rig.key("r/S"), FeedStamp(inode: 12, birth: 120))
        rig.feeds.start()
        try await rig.waitForStream()
        // Replayed: a folder above P/a was renamed while the app was quit.
        rig.source.rename(10, try rig.key("r/P"), try rig.key("r/Old"))
        rig.source.historyDone()
        _ = await rig.feeds.settle(timeout: 10)
        let rows = try rig.rows()
        #expect(rows["r/P/a"]?.mark == nil)
        #expect(rows["r/S"]?.mark == 12)
    }

    @Test func oldRowUnderAnotherSpellingStaysUnmarked() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        try rig.insert("r/p", textSize: 15, mark: nil, birth: nil)
        probe.set(try rig.key("r/p"), FeedStamp(inode: 10, birth: 100))
        probe.spell(try rig.key("r/p"), as: try rig.key("r/P"))
        try await rig.startAndReplay()
        #expect(try rig.rows()["r/p"]?.mark == nil)
    }

    @Test func noMarkingWithoutAFeed() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await rig()
        try rig.insert("r/P", textSize: 15, mark: nil, birth: nil)
        rig.mounts.set([])
        rig.feeds.start()
        let end = Date().addingTimeInterval(2)
        while rig.mounts.lists == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try rig.rows()["r/P"]?.mark == nil)
    }

    @Test func moreThan2000RowsAreAllVisited() async throws {
        let probe = FakeFeedProbe()
        let rig = try await rig(probe: probe)
        var values: [String] = []
        for index in 0..<2500 {
            values.append("('\(rig.volume)', NULL, '\(try rig.key("r/f\(index)"))', '{}', 1, NULL, NULL)")
            probe.set(try rig.key("r/f\(index)"), FeedStamp(inode: UInt64(100 + index), birth: 5))
        }
        try rig.sql(
            "INSERT INTO folder_views(volume, inode, path, settings, updated, made_for, made_for_birth) VALUES "
                + values.joined(separator: ", "))
        try await rig.startAndReplay()
        let rows = try rig.rows()
        #expect(rows.count == 2500)
        #expect(rows.values.allSatisfy { $0.mark != nil && $0.birth == 5 })
    }

    @Test func listingMemoReadsEachParentOnce() throws {
        for index in 0..<30 { try scratch.makeFolder("r/f\(index)") }
        let real = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        let memo = ListingMemo()
        #expect(!FolderSpelling.isListedAlike(relative: "r/f0", belowMount: real, memo: memo))
        let once = memo.readsForTesting
        #expect(once == 2)
        for index in 1..<30 {
            #expect(!FolderSpelling.isListedAlike(relative: "r/f\(index)", belowMount: real, memo: memo))
        }
        #expect(memo.readsForTesting == once)
    }

    /// Keys spelled with a memo: each parent read once for all its folders, and the same keys as
    /// without one, a folder given under another case spelled as listed. A pass per folder made a
    /// plan of 3,000 subfolders of one folder take 26 s on FAT32.
    @Test func keyPathWithAMemoReadsEachParentOnce() throws {
        for index in 0..<30 { try scratch.makeFolder("r/f\(index)") }
        let real = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        let memo = ListingMemo()
        for index in 0..<30 {
            let given = index == 7 ? "R/F7" : "r/f\(index)"
            let plain = FolderSpelling.keyPath(ofRelative: given, belowMount: real)
            #expect(FolderSpelling.keyPath(ofRelative: given, belowMount: real, memo: memo) == plain)
            #expect(plain == "r/f\(index)")
        }
        // The root, r, and r given as "R": the memo goes by the path as given, as the kernel holds it.
        #expect(memo.readsForTesting == 3)
        // A folder that is not there, and a name that is not a folder: the bytes given.
        try Data().write(to: scratch.url("r/file"))
        #expect(FolderSpelling.keyPath(ofRelative: "r/none/x", belowMount: real, memo: memo) == "r/none/x")
        #expect(FolderSpelling.keyPath(ofRelative: "r/file", belowMount: real, memo: memo) == "r/file")
    }

    /// The rows of two folders without a mark, then a swap no window saw: each folder keeps its
    /// own choices. Without B17 the rows stayed at their keys, and each folder was given the
    /// other's at its next read.
    @Test func oldRowsAreNotGivenToAnotherFolderAfterASwap() async throws {
        try scratch.makeFolder("r/Photos")
        try scratch.makeFolder("r/Archive")
        let rig = try await rig()
        try rig.insert("r/Photos", textSize: 15, mark: nil, birth: nil)
        try rig.insert("r/Archive", textSize: 14, mark: nil, birth: nil)
        try await rig.startAndReplay()
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        try rig.rename("r/tmp", "r/Archive")
        await rig.settle()
        rig.store.discardCache()
        #expect(rig.store.overrides(for: try rig.listed("r/Archive")).textSize == 15)
        #expect(rig.store.overrides(for: try rig.listed("r/Photos")).textSize == 14)
    }
}
