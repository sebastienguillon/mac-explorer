import AppKit
import Darwin
import Foundation
import SQLite3
import Testing

@testable import MacExplorer

/// A feed on a real FAT or exFAT image (rule B18): FSEvents, `lstat` and the listings for real.
/// Only the test's own mount is admitted; no other volume is resolved or streamed.
@MainActor
private final class RealFeed {
    let store: FolderSettingsStore
    let feeds: ListedVolumeFeeds
    let registry = WalkRegistry()
    let database: URL

    init(_ volume: RealVolume, database: URL) async throws {
        self.database = database
        store = try FolderSettingsStore(databaseURL: database)
        let root = volume.path
        let store = self.store
        feeds = ListedVolumeFeeds(
            store: store, admits: { $0 == root },
            flushWindows: { volume, mount in BrowserWindowController.followNow(on: volume, mount: mount, in: store) },
            registry: registry)
        try await start()
    }

    /// Starts the feed and waits for its replay, its plan and early marking.
    func start() async throws {
        feeds.start()
        try #require(await eventually(within: 20) { !self.feeds.statuses.isEmpty && self.feeds.isSettled }, "no feed")
    }

    /// Waits until `condition` holds, then until the feed is quiet.
    func until(within seconds: Double = 15, _ condition: () throws -> Bool) async rethrows -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while try !condition() {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        _ = await feeds.settle(timeout: 10)
        return true
    }

    var status: FeedStatus? { feeds.statuses.first }

    /// Text sizes by key path, read on a connection of its own.
    func textSizes() throws -> [String: Int] {
        var handle: OpaquePointer?
        try #require(sqlite3_open_v2(FolderIdentity.fileSystemPath(database), &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 2000)
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(handle, "SELECT path, settings FROM folder_views WHERE inode IS NULL", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var sizes: [String: Int] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let path = String(cString: sqlite3_column_text(statement, 0))
            let settings = String(cString: sqlite3_column_text(statement, 1))
            if let size = (try? JSONDecoder().decode(FolderViewOverrides.self, from: Data(settings.utf8)))?.textSize {
                sizes[path] = size
            }
        }
        return sizes
    }

    func stop() { feeds.stop() }
}

/// Opt-in, as `RealVolumeTests`: the feed on `-nobrowse` copies of fresh FAT16, FAT32 and exFAT
/// images. fseventsd keeps a history for such a mount only when its path holds "/Users/" (m1):
/// the runs that must behave like a stick put `MX_VOLUME_DIR` under such a path, and one run
/// does not. Windows are offscreen, never ordered in.
@Suite("The feed on FAT and exFAT volumes, for real", .serialized, .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"))
@MainActor
struct RealFeedTests {
    private func window(_ store: FolderSettingsStore, at url: URL) async throws -> BrowserWindowController {
        let controller = BrowserWindowController(store: store, preferences: AppPreferences(), offscreen: true)
        #expect(controller.navigate(to: url))
        #expect(await eventually { !controller.isBusy && controller.isWatchingFolder })
        return controller
    }

    @Test(arguments: RealVolumeTests.all)
    func feedFollowsARenameNoWindowSaw(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/P", "r/P/a")
            let feed = try await RealFeed(volume, database: volumes.file("settings.sqlite"))
            defer { feed.stop() }
            feed.store.update(try volume.identity("r/P")) { $0.textSize = 15 }
            feed.store.update(try volume.identity("r/P/a")) { $0.textSize = 11 }
            volume.rename("r/P", "r/Q")
            let moved = try await feed.until { try feed.textSizes() == ["r/Q": 15, "r/Q/a": 11] }
            let sizes = try feed.textSizes()
            #expect(moved, "\(sizes)")
            feed.store.discardCache()
            #expect(feed.store.overrides(for: try volume.identity("r/Q")).textSize == 15)
            #expect(feed.store.overrides(for: try volume.identity("r/Q/a")).textSize == 11)
        }
    }

    /// S1, ten times, with no window and with a window on Photos/2024: each tree's rows end at
    /// its folder. Counts both trees' rows: lost (at no key of its folder) and wrong (at another's).
    @Test(arguments: RealVolumeTests.all, [false, true])
    func feedFollowsS1(image variable: String, window: Bool) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let feed = try await RealFeed(volume, database: volumes.file("settings.sqlite"))
            defer { feed.stop() }
            var lost = 0
            var wrong = 0
            for run in 0..<10 {
                let r = "r\(run)"
                volume.makeFolders(r, r + "/Photos", r + "/Photos/2024", r + "/Archive", r + "/Archive/2024")
                feed.store.update(try volume.identity(r + "/Photos")) { $0.textSize = 15 }
                feed.store.update(try volume.identity(r + "/Photos/2024")) { $0.textSize = 11 }
                feed.store.update(try volume.identity(r + "/Archive")) { $0.textSize = 14 }
                feed.store.update(try volume.identity(r + "/Archive/2024")) { $0.textSize = 12 }
                let controller = window ? try await self.window(feed.store, at: volume.url(r + "/Photos/2024")) : nil
                volume.rename(r + "/Photos", r + "/tmp")
                volume.rename(r + "/Archive", r + "/Photos")
                volume.rename(r + "/tmp", r + "/Archive")
                let expected = [r + "/Archive": 15, r + "/Archive/2024": 11, r + "/Photos": 14, r + "/Photos/2024": 12]
                _ = try await feed.until {
                    let sizes = try feed.textSizes()
                    return expected.allSatisfy { sizes[$0.key] == $0.value }
                }
                controller?.close()
                let sizes = try feed.textSizes()
                for (key, value) in expected {
                    if let found = sizes[key], found != value { wrong += 1 }
                    if sizes[key] != value { lost += 1 }
                }
            }
            print("feedFollowsS1 \(variable) window \(window): lost \(lost) wrong \(wrong) of 40; \(String(describing: feed.status))")
            #expect(wrong == 0)
            #expect(lost == 0)
        }
    }

    /// Renamed while the app was quit, the stick still mounted: the next start replays the
    /// mount's history and follows. On a mount without a history, nothing moves.
    @Test(arguments: RealVolumeTests.all)
    func feedReplaysAfterRelaunch(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/P")
            let database = volumes.file("settings.sqlite")
            var feed: RealFeed? = try await RealFeed(volume, database: database)
            feed?.store.update(try volume.identity("r/P")) { $0.textSize = 15 }
            feed?.stop()
            feed?.store.close()
            feed = nil
            volume.rename("r/P", "r/Q")
            try await Task.sleep(for: .seconds(1))
            let again = try await RealFeed(volume, database: database)
            defer { again.stop() }
            let history = FSEventsFolderEventSource().historyUUID(device: volume.device) != nil
            if history {
                let moved = try await again.until { try again.textSizes() == ["r/Q": 15] }
                let sizes = try again.textSizes()
                #expect(moved, "\(sizes)")
                #expect((again.status?.replayed ?? 0) >= 2)
            } else {
                #expect(try again.textSizes() == ["r/P": 15])
            }
        }
    }

    /// Critic E1's chain on FAT: Photos/Jan deleted, a folder made in Archive gets its inode,
    /// then Archive goes to Old and Photos to Archive. The stale row never reaches Old/Jan.
    @Test(arguments: RealVolumeTests.fat)
    func feedDoesNotFollowAStaleMarkThroughAReusedInode(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/Photos", "r/Photos/Jan", "r/Archive")
            let feed = try await RealFeed(volume, database: volumes.file("settings.sqlite"))
            defer { feed.stop() }
            feed.store.update(try volume.identity("r/Photos")) { $0.textSize = 15 }
            feed.store.update(try volume.identity("r/Photos/Jan")) { $0.textSize = 11 }
            let jan = try volume.inode("r/Photos/Jan")
            try await Task.sleep(for: .seconds(2.5))
            try volume.remove("r/Photos/Jan")
            try await Task.sleep(for: .seconds(0.5))
            volume.makeFolders("r/Archive/Jan")
            let reused = try volume.inode("r/Archive/Jan") == jan
            // Out of the feed's minute: the deletion is not in the buffer.
            try await Task.sleep(for: .seconds(1))
            volume.rename("r/Archive", "r/Old")
            volume.rename("r/Photos", "r/Archive")
            _ = try await feed.until { try feed.textSizes()["r/Archive"] == 15 }
            let sizes = try feed.textSizes()
            print("chain \(variable): inode reused \(reused), rows \(sizes)")
            #expect(sizes["r/Old/Jan"] == nil)
            #expect(sizes["r/Archive"] == 15)
        }
    }

    /// Critic E6: without a history, nested renames can give no event. The rows that cannot be
    /// followed stay; none reaches another folder.
    @Test(arguments: RealVolumeTests.all, ["renpar", "parren"])
    func nestedRenamesGiveNoWrongFolder(image variable: String, order: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/Photos", "r/Photos/2024", "r/Photos/2024/Jan", "r/Other")
            let feed = try await RealFeed(volume, database: volumes.file("settings.sqlite"))
            defer { feed.stop() }
            feed.store.update(try volume.identity("r/Photos")) { $0.textSize = 15 }
            feed.store.update(try volume.identity("r/Photos/2024")) { $0.textSize = 11 }
            feed.store.update(try volume.identity("r/Photos/2024/Jan")) { $0.textSize = 12 }
            feed.store.update(try volume.identity("r/Other")) { $0.textSize = 9 }
            if order == "renpar" {
                volume.rename("r/Photos/2024", "r/Photos/2025")
                volume.rename("r/Photos", "r/Pictures")
            } else {
                volume.rename("r/Photos", "r/Pictures")
                volume.rename("r/Pictures/2024", "r/Pictures/2025")
            }
            let expected = ["r/Pictures": 15, "r/Pictures/2025": 11, "r/Pictures/2025/Jan": 12, "r/Other": 9]
            let followed = try await feed.until(within: 8) { try feed.textSizes() == expected }
            let sizes = try feed.textSizes()
            let history = FSEventsFolderEventSource().historyUUID(device: volume.device) != nil
            print("nested \(order) \(variable): history \(history), followed \(followed), rows \(sizes)")
            // Each value is at its own folder's key, or at the key it had: never another folder's.
            let places: [Int: Set<String>] = [
                15: ["r/Pictures", "r/Photos"], 11: ["r/Pictures/2025", "r/Photos/2024", "r/Pictures/2024", "r/Photos/2025"],
                12: ["r/Pictures/2025/Jan", "r/Photos/2024/Jan", "r/Pictures/2024/Jan", "r/Photos/2025/Jan"], 9: ["r/Other"],
            ]
            for (key, value) in sizes { #expect(places[value]?.contains(key) == true, "\(key): \(value)") }
            if history { #expect(followed) }
        }
    }

    /// Critic E2: an eject while a plan runs. DiskArbitration's approval stops the plan, and
    /// `hdiutil detach` (not forced) succeeds.
    @Test(arguments: RealVolumeTests.all)
    func ejectDuringAPlanSucceeds(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/P")
            for index in 0..<300 { volume.makeFolders("r/P/s\(index)") }
            let feed = try await RealFeed(volume, database: volumes.file("settings.sqlite"))
            defer { feed.stop() }
            let guardian = DiskArbitrationEjectGuard(registry: feed.registry)
            feed.store.update(try volume.identity("r/P")) { $0.textSize = 15 }
            for index in 0..<300 { feed.store.update(try volume.identity("r/P/s\(index)")) { $0.textSize = 11 } }
            volume.rename("r/P", "r/Q")
            // As soon as the plan runs.
            let during = await eventually(within: 10) { feed.status?.state == "planning" }
            let detached = volume.detachReporting()
            print("eject \(variable): during a plan \(during), hdiutil detach \(detached)")
            #expect(detached == 0)
            _ = await feed.feeds.settle(timeout: 10)
            withExtendedLifetime(guardian) {}
        }
    }

    /// Sticks F1, as `undoreuse2.sh`: Restore to Defaults in Q, no window left on it; another
    /// process renames Q to Q2 and deletes it, then makes Z, which FAT gives Q's inode, and
    /// renames it Y; Y is given a choice. The undo of the Restore follows Q only to a folder
    /// with Q's birth too: it writes nothing on Y.
    @Test(arguments: RealVolumeTests.fat)
    func undoOfRestoreGivesNothingToAFolderMadeWithTheFreedInode(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/Q")
            let feed = try await RealFeed(volume, database: volumes.file("settings.sqlite"))
            defer { feed.stop() }
            let q = try volume.identity("r/Q")
            feed.store.update(q) { $0.textSize = 14 }
            feed.store.set(FolderViewOverrides(), for: q)
            let mark = feed.store.pathKeyedMoveMark
            try await Task.sleep(for: .seconds(2.2))
            volume.rename("r/Q", "r/Q2")
            try volume.remove("r/Q2")
            volume.makeFolders("r/Z")
            try await Task.sleep(for: .seconds(0.3))
            volume.rename("r/Z", "r/Y")
            let reused = try volume.inode("r/Y") == q.inode
            _ = await feed.until(within: 3) { false }
            feed.store.update(try volume.identity("r/Y")) { $0.textSize = 16 }
            // The undo, as `BrowserWindowController.restoreDefaults` makes it.
            let kept = try #require(feed.store.folder(q, followedSince: mark))
            feed.store.update(kept) { $0.textSize = 14 }
            feed.store.discardCache()
            let y = feed.store.overrides(for: try volume.identity("r/Y")).textSize
            print("undo of restore \(variable): inode reused \(reused), kept at \(kept.key.path), Y shows \(String(describing: y))")
            #expect(!kept.key.path.utf8.elementsEqual("r/Y".utf8))
            #expect(y == 16)
        }
    }

    /// Sticks F7: Photos renamed P2 (the feed follows its row), then P2 deleted and a folder
    /// made at P2, which FAT gives Photos' inode. The new P2 is refused Photos' row, also after
    /// a restart of the feed (B17 leaves a birth it has).
    @Test(arguments: RealVolumeTests.fat)
    func folderMadeAtAFollowedFoldersKeyWithItsInodeIsRefusedItsRow(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            volume.makeFolders("r", "r/Photos")
            let database = volumes.file("settings.sqlite")
            var feed: RealFeed? = try await RealFeed(volume, database: database)
            let photos = try volume.identity("r/Photos")
            feed?.store.update(photos) { $0.textSize = 11 }
            volume.rename("r/Photos", "r/P2")
            let followed = try await feed!.until { try feed!.textSizes() == ["r/P2": 11] }
            try await Task.sleep(for: .seconds(2.2))
            try volume.remove("r/P2")
            volume.makeFolders("r/P2")
            let reused = try volume.inode("r/P2") == photos.inode
            print("F7 \(variable): followed \(followed), inode reused \(reused)")
            try #require(reused, "FAT gave the new folder another inode")
            feed?.store.discardCache()
            #expect(feed?.store.overrides(for: try volume.identity("r/P2")).textSize == nil)
            feed?.stop()
            feed = nil
            let again = try await RealFeed(volume, database: database)
            defer { again.stop() }
            #expect(again.store.overrides(for: try volume.identity("r/P2")).textSize == nil)
        }
    }

    /// Twins on exFAT (B14 to B15n, design 3.12): two folders listed with one name, the second
    /// made in a later mount session. Only the second is reached in its session; it is renamed
    /// while the feed runs. The first's row stays at the key, the second's new place gets
    /// nothing, and the first has its row again once the stick is put back.
    @Test(arguments: ["MX_EXFAT_IMAGE"])
    func feedKeepsTwinsApartOnExFAT(image variable: String) async throws {
        try await withRealVolumes(variable) { volumes in
            let volume = try volumes.volume()
            try volume.attach()
            let older = "t/\u{3AC}x"
            let newer = "t/\u{1F71}x"
            let listed = "t/\u{3B1}\u{301}x"
            volume.makeFolders("t", older)
            let first = try volume.inode(older)
            let database = volumes.file("settings.sqlite")
            let store = try FolderSettingsStore(databaseURL: database)
            store.update(try volume.identity(older)) { $0.textSize = 15 }
            try await volume.reattach()
            try #require(Darwin.mkdir(volume.path + "/" + newer, 0o755) == 0, "exFAT took the two names for one folder: errno \(errno)")
            let second = try volume.inode(newer)
            try #require(second != first, "exFAT took the two names for one folder")
            let feed = try await RealFeed(volume, database: database)
            defer { feed.stop() }
            #expect(feed.store.overrides(for: try volume.identity(newer)).textSize == nil)
            volume.rename(newer, "t/Moved")
            _ = await feed.until(within: 4) { false }
            let sizes = try feed.textSizes()
            print("twins \(variable): history \(feed.status?.history == true), rows \(sizes)")
            #expect(sizes == [listed: 15])
            feed.store.discardCache()
            #expect(feed.store.overrides(for: try volume.identity("t/Moved")).textSize == nil)
            feed.stop()
            try await volume.reattach()
            let again = try volume.identity(older)
            try #require(again.inode == first)
            #expect(try FolderSettingsStore(databaseURL: database).overrides(for: again).textSize == 15)
        }
    }
}
