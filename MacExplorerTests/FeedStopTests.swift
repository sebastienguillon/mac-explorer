import Foundation
import Testing

@testable import MacExplorer

/// Code check T1 (follow round): what a feed that stops (eject, unmount, sleep) leaves in the store.
/// Mutations M17 (feed stop keeps displaced rows) and M63 (feed stop does not tell the store)
/// went unnoticed by the round's tests.
@Suite("A stopped feed keeps no displaced row")
@MainActor
struct FeedStopTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    @Test func feedStopDropsDisplacedRowsAndDisplacesNoMore() async throws {
        try scratch.makeFolder("r/Photos")
        try scratch.makeFolder("r/Archive")
        try scratch.makeFolder("r/Docs")
        try scratch.makeFolder("r/Notes")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.store.update(try rig.listed("r/Photos")) { $0.textSize = 15 }
        rig.store.update(try rig.listed("r/Archive")) { $0.textSize = 14 }
        rig.store.update(try rig.listed("r/Docs")) { $0.textSize = 13 }
        rig.store.update(try rig.listed("r/Notes")) { $0.textSize = 12 }
        // A window saw Photos go to Archive's name: Archive's row is displaced (W2).
        let photos = try rig.listed("r/Photos")
        try rig.rename("r/Archive", "r/Elsewhere", told: false)
        try rig.rename("r/Photos", "r/Archive", told: false)
        rig.store.foldersMoved([(photos, try rig.listed("r/Archive"))])
        #expect(rig.store.displacedRows(on: rig.volume).count == 1)
        rig.feeds.stop()
        // Stopped, the feed will never place them: they go (design: kept only while it runs).
        #expect(rig.store.displacedRows(on: rig.volume).isEmpty, "displaced rows kept after the feed stopped")
        // And a window move now displaces nothing, as with no feed.
        let docs = try rig.listed("r/Docs")
        try rig.rename("r/Notes", "r/Other", told: false)
        try rig.rename("r/Docs", "r/Notes", told: false)
        rig.store.foldersMoved([(docs, try rig.listed("r/Notes"))])
        #expect(rig.store.displacedCountForTesting == 0, "a window move displaced a row with no feed running")
    }
}
