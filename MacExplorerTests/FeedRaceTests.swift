import Foundation
import Testing

@testable import MacExplorer

/// Code check F1 (follow round): what the feed does when the disk moves on between a plan's snapshot of the
/// events and its looks (`lstat`). The quiet timer fires 0.5 s after the last event arrived, and
/// FSEvents delivers 0.2 s or more after the disk changed, so a rename made in that gap is on disk
/// but not in the snapshot.
@Suite("The feed and a disk that moves on during a plan")
@MainActor
struct FeedRaceTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func shown(_ rig: FeedRig, _ places: [String]) throws -> [Int?] {
        rig.store.discardCache()
        return try places.map { try rig.store.overrides(for: rig.listed($0)).textSize }
    }

    /// A swap of two names through tmp, done by hand or by a script: the first two renames come
    /// in one burst, and the third is made after the plan's snapshot but before its looks. Its
    /// events come after the plan.
    @Test func swapWhoseLastRenameLandsDuringAPlanLosesNoRow() async throws {
        try scratch.makeFolder("r/Photos/2024")
        try scratch.makeFolder("r/Archive/2024")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Photos/2024")) { $0.textSize = 11 }
        rig.store.update(try rig.listed("r/Archive")) { $0.textSize = 14 }
        rig.store.update(try rig.listed("r/Archive/2024")) { $0.textSize = 12 }
        let photos = try rig.inode("r/Photos")
        try rig.rename("r/Photos", "r/tmp")
        try rig.rename("r/Archive", "r/Photos")
        // On disk at once; its events only after the plan below.
        try rig.rename("r/tmp", "r/Archive", told: false)
        await rig.settle()
        rig.source.rename(photos, try rig.key("r/tmp"), try rig.key("r/Archive"))
        await rig.settle()
        // Old Photos (15, 11) is now Archive; old Archive (14, 12) is now Photos.
        let got = try shown(rig, ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"])
        let rows = try rig.rows()
        #expect(got == [15, 11, 14, 12], "shown \(got); rows \(rows.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.textSize ?? 0)" })")
        #expect(rows.keys.sorted() == ["r/Archive", "r/Archive/2024", "r/Photos", "r/Photos/2024"])
    }

    /// The same with a plan forced mid-burst by the 5 s cap: a folder renamed again after the
    /// snapshot, onto whose old name another was renamed before it.
    @Test func renameChainCutByTheCapLosesNoRow() async throws {
        try scratch.makeFolder("r/A")
        try scratch.makeFolder("r/B")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/A")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/B")) { $0.textSize = 14 }
        let a = try rig.inode("r/A")
        try rig.rename("r/A", "r/A1")
        try rig.rename("r/B", "r/A")
        try rig.rename("r/A1", "r/A2", told: false)
        await rig.settle()
        rig.source.rename(a, try rig.key("r/A1"), try rig.key("r/A2"))
        await rig.settle()
        let got = try shown(rig, ["r/A2", "r/A"])
        let rows = try rig.rows()
        #expect(got == [15, 14], "shown \(got); rows \(rows.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.textSize ?? 0)" })")
    }
}
