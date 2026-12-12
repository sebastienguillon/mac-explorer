import Foundation
import Testing

@testable import MacExplorer

/// Follow re-check R5: after a failed eject the stream started again gave nothing of what came
/// while it was stopped, so the renames made meanwhile are found by looking. On FAT and exFAT
/// an inode alone never proves a folder: the birth must match too.
@Suite("Renames found by looking after a failed eject")
struct GapRenameTests {
    private func row(_ key: String, inode: Int64, birth: Double, id: Int64 = 1) -> FeedRow {
        FeedRow(source: .row(id), key: key, mark: inode, birth: birth, offset: 0, updated: 1)
    }

    private func look(_ rows: [FeedRow], _ probe: FakeFeedProbe, skipping: Set<UInt64> = [])
        -> [String]
    {
        FeedFollowing.gapRenames(rows: rows, skipping: skipping, probe: probe, cancel: CancelFlag())
            .map { "\($0.inode) \($0.old) > \($0.new)" }
    }

    @Test func aFolderRenamedInItsParentIsFound() {
        let probe = FakeFeedProbe(["r": FeedStamp(inode: 2, birth: 10), "r/B2": FeedStamp(inode: 9, birth: 100)])
        #expect(look([row("r/B", inode: 9, birth: 100)], probe) == ["9 r/B > r/B2"])
    }

    /// FAT gives a deleted folder's inode to a folder made later: its birth tells them apart.
    @Test func aFolderWithTheRowsInodeAndAnotherBirthIsNotTakenForIt() {
        let probe = FakeFeedProbe(["r": FeedStamp(inode: 2, birth: 10), "r/N": FeedStamp(inode: 9, birth: 900)])
        #expect(look([row("r/B", inode: 9, birth: 100)], probe).isEmpty)
    }

    @Test func twoFoldersThatCouldBeItAreNotGuessedBetween() {
        let probe = FakeFeedProbe([
            "r": FeedStamp(inode: 2, birth: 10), "r/B2": FeedStamp(inode: 9, birth: 100),
            "r/B3": FeedStamp(inode: 9, birth: 100),
        ])
        #expect(look([row("r/B", inode: 9, birth: 100)], probe).isEmpty)
    }

    @Test func aFolderStillAtItsKeyIsLeftAlone() {
        let probe = FakeFeedProbe([
            "r": FeedStamp(inode: 2, birth: 10), "r/B": FeedStamp(inode: 9, birth: 100),
            "r/B2": FeedStamp(inode: 9, birth: 100),
        ])
        #expect(look([row("r/B", inode: 9, birth: 100)], probe).isEmpty)
    }

    /// The plan takes the rows below a renamed folder with it; they are not looked for.
    @Test func rowsBelowARenamedFolderAreLeftToThePlan() {
        let probe = FakeFeedProbe([
            "r": FeedStamp(inode: 2, birth: 10), "r/B2": FeedStamp(inode: 9, birth: 100),
            "r/B2/sub": FeedStamp(inode: 12, birth: 120),
        ])
        let rows = [row("r/B/sub", inode: 12, birth: 120, id: 2), row("r/B", inode: 9, birth: 100)]
        #expect(look(rows, probe) == ["9 r/B > r/B2"])
    }

    /// A folder the feed has events of is left to those events.
    @Test func aFolderTheFeedHeardOfIsNotLookedFor() {
        let probe = FakeFeedProbe(["r": FeedStamp(inode: 2, birth: 10), "r/B2": FeedStamp(inode: 9, birth: 100)])
        #expect(look([row("r/B", inode: 9, birth: 100)], probe, skipping: [9]).isEmpty)
    }

    /// Moved to another parent: not found (accepted, section 10 of the addendum).
    @Test func aFolderMovedToAnotherParentIsNotFound() {
        let probe = FakeFeedProbe([
            "r": FeedStamp(inode: 2, birth: 10), "r/X": FeedStamp(inode: 3, birth: 30),
            "r/X/D": FeedStamp(inode: 9, birth: 100),
        ])
        #expect(look([row("r/D", inode: 9, birth: 100)], probe).isEmpty)
    }
}
