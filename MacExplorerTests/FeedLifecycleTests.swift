import AppKit
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Rule B18: which volumes get a feed, and when it starts, stops and starts again. Only FAT
/// and exFAT volumes, found in the kernel's cached mount list without looking at any other
/// volume; one feed per volume key; every start replays the mount's history from 0.
@Suite("A feed per FAT or exFAT volume")
@MainActor
struct FeedLifecycleTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    @Test func everyStartReplaysFromZero() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.feeds.volumeRenamed(from: rig.mount, to: rig.mount)
        try await rig.waitForStream()
        #expect(rig.source.starts.count == 2)
        #expect(rig.source.starts.allSatisfy { $0.since == 0 })
    }

    @Test func historyDoneStartsOnePlanThenB17() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        try rig.insert("r/P", textSize: 15, mark: nil, birth: nil)
        rig.feeds.start()
        try await rig.waitForStream()
        #expect(try rig.rows()["r/P"]?.mark == nil)
        rig.source.historyDone()
        _ = await rig.feeds.settle(timeout: 10)
        #expect(rig.status?.plans == 1)
        let stamp = try rig.stamp("r/P")
        #expect(try rig.rows()["r/P"] == FeedRig.Row(textSize: 15, mark: Int64(stamp.inode), birth: stamp.birth))
    }

    @Test func feedStartsOnlyOnListedVolumes() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        rig.mounts.set([
            MountEntry(fstype: "apfs", flags: UInt32(MNT_LOCAL), path: "/"),
            MountEntry(fstype: "devfs", flags: UInt32(MNT_LOCAL), path: "/dev"),
            MountEntry(fstype: "msdos", flags: UInt32(MNT_LOCAL) | UInt32(MNT_RDONLY), path: "/Volumes/READONLY"),
            MountEntry(fstype: "exfat", flags: 0, path: "/Volumes/REMOTE"),
            MountEntry(fstype: "hfs", flags: UInt32(MNT_LOCAL), path: "/Volumes/HFS"),
        ])
        rig.feeds.start()
        let end = Date().addingTimeInterval(2)
        while rig.mounts.lists == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.resolves.value == 0)
        #expect(rig.source.starts.isEmpty)
        rig.mounts.set([MountEntry(fstype: "msdos", flags: UInt32(MNT_LOCAL), path: rig.mount)])
        rig.feeds.volumeMounted()
        try await rig.waitForStream()
        #expect(rig.resolves.value == 1)
    }

    @Test func realSourceRefusesANonFATDevice() throws {
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let source = FSEventsFolderEventSource()
        let token = source.start(
            device: info.st_dev, mount: scratch.root.path, since: 0, latency: 0.2, queue: DispatchQueue(label: "test"),
            deliver: { _ in })
        #expect(token == nil)
    }

    @Test func twoVolumesWithOneKeyGetNoFeed() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        rig.mounts.set([
            MountEntry(fstype: "msdos", flags: UInt32(MNT_LOCAL), path: rig.mount),
            MountEntry(fstype: "exfat", flags: UInt32(MNT_LOCAL), path: scratch.root.path),
        ])
        rig.feeds.start()
        let end = Date().addingTimeInterval(2)
        while rig.resolves.value < 2, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.source.starts.isEmpty)
        #expect(!rig.store.feedFollows(rig.volume))
        // One goes: the other starts.
        rig.mounts.set([MountEntry(fstype: "msdos", flags: UInt32(MNT_LOCAL), path: rig.mount)])
        rig.feeds.volumeUnmounted(at: scratch.root.path)
        try await rig.waitForStream()
        #expect(rig.store.feedFollows(rig.volume))
    }

    @Test func unmountStopsTheStreamAndDropsPending() async throws {
        try scratch.makeFolder("r/P")
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        try rig.rename("r/P", "r/Q")
        #expect(rig.feeds.bufferForTesting(rig.volume)?.entries.count == 2)
        rig.mounts.set([])
        rig.source.unmount()
        let end = Date().addingTimeInterval(5)
        while !rig.source.running.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(rig.source.running.isEmpty)
        #expect(rig.feeds.bufferForTesting(rig.volume) == nil)
        #expect(!rig.store.feedFollows(rig.volume))
    }

    @Test func renameVolumeRestartsTheFeed() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.feeds.volumeRenamed(from: rig.mount, to: rig.mount)
        try await rig.waitForStream()
        #expect(rig.source.stops == 1)
        #expect(rig.source.running.count == 1)
    }

    @Test func wakeRestartsAFeedWhoseDeviceChanged() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.mounts.setMounted(false)
        rig.feeds.woke()
        // Looked at off the main thread (code F3); the mounts are looked at again, and the start
        // that follows finds the volume changed too.
        _ = await rig.feeds.settle(timeout: 5)
        #expect(rig.source.stops >= 1)
        #expect(rig.source.running.isEmpty)
        #expect(!rig.store.feedFollows(rig.volume))
        // The volume is found again as it is now.
        rig.mounts.setMounted(true)
        rig.feeds.volumeMounted()
        try await rig.waitForStream()
        #expect(rig.source.running.count == 1)
    }

    @Test func wakeKeepsAFeedWhoseVolumeIsTheSame() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        rig.feeds.woke()
        _ = await rig.feeds.settle(timeout: 5)
        #expect(rig.source.stops == 0)
        #expect(rig.store.feedFollows(rig.volume))
    }

    @Test func checksAfterStartStopAFeedWhoseMountChanged() async throws {
        let rig = try await FeedRig(scratch, clock: FakeFeedClock(), start: false)
        rig.mounts.setMounted(false)
        rig.feeds.start()
        let end = Date().addingTimeInterval(5)
        while rig.source.starts.isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        // The check after the start runs off the main thread (code F3), then main stops it.
        _ = await rig.feeds.settle(timeout: 5)
        #expect(rig.source.starts.count == 1)
        #expect(rig.source.running.isEmpty)
        #expect(!rig.store.feedFollows(rig.volume))
    }

    @Test func scriptedRunStartsFeedsOnlyUnderTheFeedRoot() {
        #expect(ListedVolumeFeeds.admits("/Volumes/NO NAME", scripted: false, feedRoot: nil))
        #expect(!ListedVolumeFeeds.admits("/Volumes/NO NAME", scripted: true, feedRoot: nil))
        #expect(!ListedVolumeFeeds.admits("/Volumes/NO NAME", scripted: true, feedRoot: "/tmp/x/mnt"))
        #expect(ListedVolumeFeeds.admits("/tmp/x/mnt/Users/x1", scripted: true, feedRoot: "/tmp/x/mnt"))
        #expect(!ListedVolumeFeeds.admits("/tmp/x/mntother", scripted: true, feedRoot: "/tmp/x/mnt"))
        #expect(!ListedVolumeFeeds.admits("/tmp/x/mnt", scripted: true, feedRoot: "/tmp/x/mnt"))
    }

    @Test func noFeedWithAnInMemoryStore() async throws {
        let store = try FolderSettingsStore(databaseURL: nil)
        let rig = try await FeedRig(scratch, store: store, clock: FakeFeedClock(), start: false)
        rig.feeds.start()
        let end = Date().addingTimeInterval(2)
        while rig.resolves.value == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.source.starts.isEmpty)
    }
}

/// Critic E1: the delivery queue never waits for a plan. Events keep coming into the buffer
/// while a plan is held, and none is lost.
@Suite("The feed's delivery never waits")
@MainActor
struct FeedQueueTests {
    @Test func deliveryGoesOnWhileAPlanIsBlocked() async throws {
        let scratch = try Scratch()
        try scratch.makeFolder("r/P")
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let root = try scratch.identity("")
        let gated = GatedProbe(VolumeFeedProbe(mount: root.volumeRootPath, device: info.st_dev))
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, probe: gated, clock: clock)
        rig.store.update(try rig.listed("r/P")) { $0.textSize = 15 }
        try rig.rename("r/P", "r/Q")
        clock.advance(by: 1)
        let end = Date().addingTimeInterval(10)
        while gated.entered.load(ordering: .relaxed) == 0, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gated.entered.load(ordering: .relaxed) > 0, "the plan did not start")
        let started = Date()
        for index in 0..<5000 {
            rig.source.rename(UInt64(100_000 + index), try rig.key("r/x\(index)"), try rig.key("r/y\(index)"))
        }
        let took = Date().timeIntervalSince(started)
        #expect(rig.feeds.bufferForTesting(rig.volume)?.entries.count == 10_002)
        #expect(rig.status?.drops == 0)
        #expect(took < 10)
        gated.release()
        await rig.settle()
        #expect(try rig.rows().keys.sorted() == ["r/Q"])
    }
}

/// Critic E2: an eject is never held up by the feed. DiskArbitration's approval stops the plan
/// (and early marking) through `WalkRegistry`, as it stops size walks, and the plan writes
/// nothing. Nothing runs at willUnmount or willSleep.
@Suite("An eject stops the feed's plans")
@MainActor
struct FeedEjectTests {
    @Test func unmountApprovalStopsAPlanWithin500ms() async throws {
        let scratch = try Scratch()
        for index in 0..<40 { try scratch.makeFolder("r/P/s\(index)") }
        var info = stat()
        try #require(lstat(scratch.root.path, &info) == 0)
        let mount = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        let slow = SlowProbe(VolumeFeedProbe(mount: mount, device: info.st_dev), delay: 0.05)
        let clock = FakeFeedClock()
        let rig = try await FeedRig(scratch, probe: slow, clock: clock, rooted: true)
        let p = try rig.stamp("r/P")
        try rig.insert("r/P", textSize: 15, mark: Int64(p.inode), birth: p.birth)
        for index in 0..<40 {
            let s = try rig.stamp("r/P/s\(index)")
            try rig.insert("r/P/s\(index)", textSize: 11, mark: Int64(s.inode), birth: s.birth)
        }
        try rig.rename("r/P", "r/Q")
        clock.advance(by: 1)
        let end = Date().addingTimeInterval(10)
        while slow.looks.load(ordering: .relaxed) < 3, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(slow.looks.load(ordering: .relaxed) >= 3, "the plan did not start")
        let registry = rig.registry
        let (stopped, took) = await Task.detached {
            let started = Date()
            let stopped = DiskArbitrationEjectGuard.approveUnmount(
                of: mount, registry: registry, waitingUpTo: .milliseconds(500), notify: { _ in })
            return (stopped, Date().timeIntervalSince(started))
        }.value
        #expect(stopped == 1)
        #expect(took < 0.5)
        registry.volumeSettled(mount)
        _ = await rig.feeds.settle(timeout: 10)
        // Nothing was written: the rows are where they were.
        #expect(try rig.rows()["r/P"]?.textSize == 15)
        #expect(try rig.rows()["r/Q"] == nil)
    }

    @Test func nothingRunsAtWillUnmountOrWillSleep() async throws {
        let scratch = try Scratch()
        let rig = try await FeedRig(scratch, clock: FakeFeedClock())
        let lists = rig.mounts.lists
        for name in [NSWorkspace.willUnmountNotification, NSWorkspace.willSleepNotification] {
            // A volume no window shows: the windows that hear it have nothing to do.
            NSWorkspace.shared.notificationCenter.post(
                name: name, object: nil,
                userInfo: [NSWorkspace.volumeURLUserInfoKey: URL(fileURLWithPath: "/Volumes/MXNoSuchVolume")])
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.mounts.lists == lists)
        #expect(rig.source.stops == 0)
        #expect(rig.status?.plans == 1)
    }
}
