import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// The volume key of a FAT volume (rules C1 to C4 and C7 of the final design).
///
/// The kernel gives the second mounted of two FAT volumes with one serial a random UUID, new at
/// each mount [measured: 120 mounts, 120 values], so what was chosen there was lost at the next
/// mount. DiskArbitration still knows the UUID made from the serial: that one becomes the key,
/// and the size service keeps the kernel's.
///
/// DiskArbitration is stood for by a lookup that notes what it was asked, except in the one test
/// that asks the real one about the startup disk.
@Suite("The volume key of a FAT volume mounted second")
@MainActor struct VolumeKeyTests {
    /// Made from the serial (version 3): what every source gives the volume mounted first.
    nonisolated static let stable = "FF002921-FF00-33B8-AB33-E27D96B9A6F1"
    nonisolated static let otherStable = "751DD5F9-B06D-3722-A58D-0CCC257C1F42"
    /// Made for one mount (version 4): what the kernel gives the volume mounted second.
    nonisolated static let random = "7C088CA7-CE18-4B70-88DA-EAEFF6D8CD35"
    nonisolated static let otherRandom = "AF17BE38-E613-4B23-BA22-3945CD42E7E2"
    /// DiskArbitration's answer for a FAT volume with no serial, whatever the volume.
    nonisolated static let noSerial = "00000000-0000-0000-0000-000000000000"

    /// A source whose DiskArbitration is `answer`; each mount point asked about is noted in
    /// `asked`.
    private func source(_ asked: Locked<[String]>, answer: @escaping @Sendable (String) -> String?) -> VolumeUUIDSource {
        VolumeUUIDSource { mountPoint in
            asked.withLock { $0.append(mountPoint) }
            return answer(mountPoint)
        }
    }

    // MARK: Which volumes are asked about (C1, C4)

    @Test func volumeKeyAsksOnlyForMsdosWithAVersion4UUID() {
        let asked = Locked<[String]>([])
        let source = source(asked) { _ in Self.stable }
        func key(_ uuid: String, _ type: String?) -> String {
            FolderIdentity.volumeKey(kernelUUID: uuid, typeName: type, mountPoint: "/Volumes/STICK", source: source)
        }
        // exFAT volumes with one serial get one UUID from the kernel: nothing was replaced.
        #expect(key(Self.random, "exfat") == Self.random)
        // An APFS volume's own UUID is of version 4 too, and stored on the volume.
        #expect(key(Self.random, "apfs") == Self.random)
        #expect(key(Self.random, "hfs") == Self.random)
        #expect(key(Self.random, nil) == Self.random)
        // FAT, mounted alone or first: the kernel's UUID is the one made from the serial.
        #expect(key(Self.stable, "msdos") == Self.stable)
        #expect(asked.value.isEmpty)

        #expect(key(Self.random, "msdos") == Self.stable)
        #expect(asked.value == ["/Volumes/STICK"])
    }

    @Test func randomIsVersion4OfAWholeUUID() {
        #expect(VolumeUUIDSource.isRandom(Self.random))
        #expect(VolumeUUIDSource.isRandom(Self.random.lowercased()))
        #expect(!VolumeUUIDSource.isRandom(Self.stable))
        #expect(!VolumeUUIDSource.isRandom(Self.noSerial))
        // The version is the fifteenth character of the 36, nothing else.
        #expect(!VolumeUUIDSource.isRandom("44444444-4444-3444-4444-444444444444"))
        #expect(!VolumeUUIDSource.isRandom(String(Self.random.dropLast())))
        #expect(!VolumeUUIDSource.isRandom(Self.random + "0"))
        #expect(!VolumeUUIDSource.isRandom(""))
        // The other forms a volume key takes.
        #expect(!VolumeUUIDSource.isRandom("boot"))
        #expect(!VolumeUUIDSource.isRandom("path:/Volumes/NO NAME 4"))
        #expect(!VolumeUUIDSource.isRandom("net:smb://server/share/4"))
    }

    // MARK: What is done with the answer (C1, C2, C3)

    @Test func allZeroAnswerKeepsTheKernelUUIDAndIsRemembered() {
        let asked = Locked<[String]>([])
        let source = source(asked) { _ in Self.noSerial }
        // A FAT volume with no serial mounted second: the all-zero UUID is every such volume's,
        // so it is never a key.
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.random)
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.random)
        #expect(asked.value.count == 1)
    }

    @Test func noAnswerIsAskedAgain() {
        let asked = Locked<[String]>([])
        let source = source(asked) { _ in asked.value.count < 2 ? nil : Self.stable }
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.random)
        #expect(asked.value.count == 1)
        // Nothing was remembered: the next question gets the answer, and that one is kept.
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.stable)
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.stable)
        #expect(asked.value.count == 2)
    }

    @Test func answerIsCachedByKernelUUIDNotByMountPoint() {
        let asked = Locked<[String]>([])
        let mounted = Locked<[String: String]>(["/Volumes/A": Self.stable])
        let source = source(asked) { mounted.value[$0] }
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.stable)
        // The same mount, named another way: the kernel's UUID is the mount, no question.
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/Elsewhere") == Self.stable)
        #expect(asked.value == ["/Volumes/A"])

        // Another volume takes the mount point: it has another kernel UUID, and is asked about.
        mounted.withLock { $0["/Volumes/A"] = Self.otherStable }
        #expect(source.key(forKernelUUID: Self.otherRandom, mountPoint: "/Volumes/A") == Self.otherStable)
        #expect(asked.value == ["/Volumes/A", "/Volumes/A"])
        // The first mount's answer did not change with it.
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.stable)
        #expect(asked.value.count == 2)
    }

    @Test func cacheIsEmptiedAt64Answers() {
        let asked = Locked<[String]>([])
        let source = source(asked) { _ in Self.stable }
        func random(_ index: Int) -> String { String(format: "%08X-0000-4000-8000-000000000000", index) }
        for index in 0..<64 { #expect(source.key(forKernelUUID: random(index), mountPoint: "/Volumes/A") == Self.stable) }
        #expect(asked.value.count == 64)
        // All 64 are remembered.
        for index in 0..<64 { _ = source.key(forKernelUUID: random(index), mountPoint: "/Volumes/A") }
        #expect(asked.value.count == 64)
        // One more: the 64 go, and it alone is remembered.
        _ = source.key(forKernelUUID: random(64), mountPoint: "/Volumes/A")
        _ = source.key(forKernelUUID: random(64), mountPoint: "/Volumes/A")
        #expect(asked.value.count == 65)
        _ = source.key(forKernelUUID: random(0), mountPoint: "/Volumes/A")
        #expect(asked.value.count == 66)
    }

    /// `resolve` runs on any thread (windows, scripted runs, scans): the question and its
    /// answer are one step, so threads that ask about one mount at once make one question.
    @Test func manyThreadsAskingAtOnceMakeOneQuestion() {
        let asked = Locked<[String]>([])
        let source = source(asked) { _ in
            usleep(2000)
            return Self.stable
        }
        let answers = Locked<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let key = source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A")
            answers.withLock { $0.append(key) }
        }
        #expect(answers.value == Array(repeating: Self.stable, count: 16))
        #expect(asked.value.count == 1)
    }

    /// DiskArbitration is asked off the main thread and waited for about 100 ms at most. Asked on
    /// the main thread with no limit, and under the lock, a busy or hung `diskarbitrationd` (a
    /// damaged disk being probed) held every window's navigation for as long as it took [review
    /// F4]. On time-out the kernel's UUID keys the volume (the second clone's own: a loss at
    /// worst) and nothing is remembered. The question goes on, the only one for that mount, and
    /// its answer is the key once it came. A remembered answer for another mount is given at
    /// once meanwhile: the lock is not held during the question.
    @Test func slowDiskArbitrationIsNotWaitedForAndItsLateAnswerIsKept() async throws {
        let asked = Locked<[String]>([])
        let onMainThread = Locked<[Bool]>([])
        let source = VolumeUUIDSource { mountPoint in
            asked.withLock { $0.append(mountPoint) }
            onMainThread.withLock { $0.append(pthread_main_np() != 0) }
            if mountPoint == "/Volumes/A" { Thread.sleep(forTimeInterval: 2) }
            return mountPoint == "/Volumes/A" ? Self.stable : Self.otherStable
        }
        func key(_ uuid: String, _ mountPoint: String) -> (key: String, took: Duration) {
            let start = ContinuousClock.now
            let key = FolderIdentity.volumeKey(kernelUUID: uuid, typeName: "msdos", mountPoint: mountPoint, source: source)
            return (key, ContinuousClock.now - start)
        }
        // Another mount, answered at once: remembered.
        #expect(await eventually { key(Self.otherRandom, "/Volumes/B").key == Self.otherStable })

        let first = key(Self.random, "/Volumes/A")
        #expect(first.key == Self.random)
        #expect(first.took < .milliseconds(200), "\(first.took)")
        // While the question is out: no second question for that mount, no wait, and the other
        // mount's answer as remembered.
        let second = key(Self.random, "/Volumes/A")
        #expect(second.key == Self.random)
        #expect(second.took < .milliseconds(200), "\(second.took)")
        let other = key(Self.otherRandom, "/Volumes/B")
        #expect(other.key == Self.otherStable)
        #expect(other.took < .milliseconds(200), "\(other.took)")
        #expect(asked.value == ["/Volumes/B", "/Volumes/A"])

        // The answer came: it is the key from then on, without another question.
        #expect(await eventually(within: 10) { key(Self.random, "/Volumes/A").key == Self.stable })
        #expect(key(Self.random, "/Volumes/A").key == Self.stable)
        #expect(asked.value == ["/Volumes/B", "/Volumes/A"])
        #expect(onMainThread.value == [false, false])
    }

    /// A question that comes back with no answer after the wait is not remembered either: the
    /// next resolve asks again.
    @Test func lateNoAnswerIsAskedAgain() async throws {
        let asked = Locked<Int>(0)
        let source = VolumeUUIDSource { _ in
            let count = asked.withLock {
                $0 += 1
                return $0
            }
            if count == 1 {
                Thread.sleep(forTimeInterval: 0.5)
                return nil
            }
            return Self.stable
        }
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.random)
        // Until it came back, the one question stands for the mount.
        #expect(source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.random)
        #expect(asked.value == 1)
        #expect(await eventually(within: 10) { source.key(forKernelUUID: Self.random, mountPoint: "/Volumes/A") == Self.stable })
        #expect(asked.value == 2)
    }

    /// The real question, about places that are always there: the startup disk has a UUID, and a
    /// folder inside a volume is not a mount point (no answer, so the kernel's UUID stays).
    @Test func diskArbitrationAnswersForAMountPointOnly() throws {
        let source = VolumeUUIDSource()
        let answer = source.key(forKernelUUID: Self.random, mountPoint: "/")
        #expect(answer != Self.random)
        #expect(answer != Self.noSerial)
        #expect(UUID(uuidString: answer) != nil)

        let scratch = try Scratch()
        let inside = try #require(FolderIdentity.canonicalPath(of: scratch.root))
        #expect(source.key(forKernelUUID: Self.otherRandom, mountPoint: inside) == Self.otherRandom)
        // The key of an identity never asks when its volume is not FAT.
        #expect(FolderIdentity.volumeKey(kernelUUID: Self.random, typeName: "apfs", mountPoint: "/") == Self.random)
    }

    // MARK: The size service keeps the kernel's UUID (C7)

    @Test func sizeVolumeIsTheKernelUUIDWhenTheKeyWasReplaced() throws {
        let scratch = try Scratch()
        var identity = try #require(FolderIdentity.resolve(scratch.root))
        // Built as today: one string for both.
        #expect(identity.mountVolume == nil)
        #expect(identity.sizeVolume == identity.key.volume)

        identity = FolderIdentity(
            key: FolderKey(volume: Self.stable, path: "t/P"), url: identity.url, inode: identity.inode,
            volumeRootPath: identity.volumeRootPath, supportsPersistentIDs: false)
        #expect(identity.sizeVolume == Self.stable)
        identity.mountVolume = Self.random
        #expect(identity.sizeVolume == Self.random)
        #expect(identity.key.volume == Self.stable)
    }

    /// A folder kept for later (the undo of Restore to Defaults, a window size) and found again
    /// after a rename is still a folder of its own mount. Without its `mountVolume` it would
    /// read the sizes of the volume mounted first, and would not equal the identity a window
    /// finds at that place.
    @Test func folderKeptForLaterKeepsItsMountVolumeAfterAMove() throws {
        // A folder of a FAT volume mounted at /Volumes/B, keyed by path; nothing is looked at.
        func folder(_ path: String, mountVolume: String?) -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: Self.stable, path: path),
                url: URL(fileURLWithPath: "/Volumes/B/" + path, isDirectory: true), inode: 0,
                volumeRootPath: "/Volumes/B", supportsPersistentIDs: false, mountVolume: mountVolume)
        }
        let store = try FolderSettingsStore(databaseURL: nil)
        let mark = store.pathKeyedMoveMark
        store.folder(folder("t/P", mountVolume: Self.random), movedTo: folder("t/Q", mountVolume: Self.random))

        let second = try #require(store.folder(folder("t/P/c", mountVolume: Self.random), followedSince: mark))
        #expect(second.key == FolderKey(volume: Self.stable, path: "t/Q/c"))
        #expect(second.mountVolume == Self.random)
        #expect(second.sizeVolume == Self.random)
        #expect(second == folder("t/Q/c", mountVolume: Self.random))
        // The volume mounted first has the key as its kernel UUID, before and after.
        let first = try #require(store.folder(folder("t/P/c", mountVolume: nil), followedSince: mark))
        #expect(first.key == second.key)
        #expect(first.mountVolume == nil)
        #expect(first.sizeVolume == Self.stable)
    }

    /// A folder `a` at the root of a volume mounted at `mount` (a scratch folder), observed as a
    /// row of that root. The volume has the key of a FAT volume mounted first; `mountVolume` is
    /// the kernel's UUID of one mounted second, nil for the first itself.
    private func row(_ h: SizeHarness, mount: String, mountVolume: String?) throws -> SizeRequest {
        let made = try h.request(mount + "/a")
        var context = FolderIdentity(
            key: FolderKey(volume: Self.stable, path: ""), url: made.context.url, inode: made.context.inode,
            volumeRootPath: made.context.path, supportsPersistentIDs: false)
        context.mountVolume = mountVolume
        return SizeRequest(path: made.path, context: context, fileID: made.fileID)
    }

    @Test func sizeRowsOfTheSecondMountAreKeptUnderItsKernelUUID() async throws {
        let h = try SizeHarness()
        h.fake.respond { _ in FakeWalker.completed(100, milliseconds: 500) }
        let first = try row(h, mount: "fatA", mountVolume: nil)
        let second = try row(h, mount: "fatB", mountVolume: Self.random)
        let a = h.service.observe(first, priority: .visible) { _ in }
        let b = h.service.observe(second, priority: .visible) { _ in }
        await h.settle()
        #expect(a.state == SizeHarness.ready(100))
        #expect(b.state == SizeHarness.ready(100))
        #expect(h.volatile.row(volume: Self.stable, path: first.path) != nil)
        #expect(h.volatile.row(volume: Self.random, path: second.path) != nil)
        #expect(h.volatile.row(volume: Self.stable, path: second.path) == nil)
        #expect(h.cache.rowCount == 0)
        a.cancelNow()
        b.cancelNow()
    }

    /// With one state for both, ejecting the volume the state was made for left the other one's
    /// sizes at "--" for good [measured on exFAT, which shares its UUID: check-volumes E14].
    @Test func ejectingTheFirstMountLeavesTheSecondMountsSizes() async throws {
        let guardian = FakeEjectGuard()
        let h = try SizeHarness(uuid: nil, ejectGuard: guardian)
        h.fake.respond { _ in FakeWalker.completed(100, milliseconds: 500) }
        let first = try row(h, mount: "fatA", mountVolume: nil)
        let second = try row(h, mount: "fatB", mountVolume: Self.random)
        let gone = first.context.volumeRootPath
        h.service.mountedDevice = { path in
            var info = stat()
            return path != gone && stat(path, &info) == 0 ? info.st_dev : nil
        }
        let a = h.service.observe(first, priority: .visible) { _ in }
        let b = h.service.observe(second, priority: .visible) { _ in }
        await h.settle()
        #expect(a.state == SizeHarness.ready(100))
        #expect(b.state == SizeHarness.ready(100))

        guardian.fire(gone)
        #expect(await eventually { a.state == .unknown })
        await h.advance(6)
        #expect(b.state == SizeHarness.ready(100))
        #expect(h.volatile.row(volume: Self.random, path: second.path) != nil)
        a.cancelNow()
        b.cancelNow()
    }

    /// Walks are counted per volume: two mounts are two volumes, as today.
    @Test func eachMountWalksInItsOwnSlot() async throws {
        var limits = FolderSizeService.Limits()
        limits.localWalks = 1
        let h = try SizeHarness(limits: limits)
        h.fake.hold(true)
        let a = h.service.observe(try row(h, mount: "fatA", mountVolume: nil), priority: .visible) { _ in }
        let b = h.service.observe(try row(h, mount: "fatB", mountVolume: Self.random), priority: .visible) { _ in }
        #expect(await eventually(within: 2) { h.fake.running == 2 })
        h.fake.hold(false)
        h.fake.release()
        h.fake.release()
        await h.settle()
        #expect(a.state == SizeHarness.ready(100))
        #expect(b.state == SizeHarness.ready(100))
        a.cancelNow()
        b.cancelNow()
    }
}
