import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// Final re-check, RC4-2, on real FAT volumes (opt-in, as `RealVolumeTests`): a check that no
/// test caught, and that only a volume whose births are cut to 2 s can show. Fails with mutation
/// Q36 of the final fix pass (`follow/fix4/mut/mutations4.py`) applied alone.
@Suite(
    "A gone folder's bound on FAT, for real", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
@MainActor
struct FinalCheckRealVolumeTests {
    /// Q36: the bound takes the step of the gone folder's volume. On FAT a folder's birth is up
    /// to 1.98 s before the clock read when it was made: a folder made there again (another
    /// inode: another folder took the freed cluster) whose birth is 1 s before the window last
    /// saw the gone one takes its row. With exFAT's step it was refused (a loss).
    @Test(arguments: RealVolumeTests.fat)
    func aFolderMadeAgainWithinTheBirthStepOnFATTakesItsRow(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("t", "t/a")
            let store = try FolderSettingsStore(databaseURL: nil)
            let a = try volume.identity("t/a")
            store.update(a) { $0.textSize = 11 }
            try #require(Darwin.rmdir(volume.path + "/t/a") == 0, "rmdir: errno \(errno)")
            volume.makeFolders("t/filler", "t/a")
            let again = try volume.identity("t/a")
            try #require(again.inode != a.inode, "the folder made again took the freed cluster")
            let born = try #require(again.birth)
            #expect(FolderSpelling.birthTimeStepForTesting(of: volume.path) == 2)
            store.foldersGone([
                FolderSettingsStore.Departure(
                    key: a.key, inode: a.inode, mount: volume.path, seenThereAt: born + 1, deleted: true, birth: a.birth)
            ])
            #expect(store.overrides(for: again).textSize == 11)
        }
    }
}
