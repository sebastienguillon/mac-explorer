import DiskArbitration
import Dispatch
import Foundation
import Synchronization
import os

/// Every folder walk and subfolder scan running now, by the folder it started from, so a volume
/// about to be unmounted can stop the ones on it at once and wait for their folders to close.
///
/// Lock-protected and usable from any thread: walks register on their own threads, and the
/// unmount approval runs on DiskArbitration's queue.
nonisolated final class WalkRegistry: Sendable {
    static let shared = WalkRegistry()

    nonisolated struct Token: Sendable, Hashable {
        fileprivate let id: Int
    }

    private struct Entry: Sendable {
        let path: String
        let cancel: CancelFlag
        /// Left when the walk ends: the approval waits on it.
        let group: DispatchGroup
    }

    private struct State: Sendable {
        var next = 0
        var entries: [Int: Entry] = [:]
        /// Volumes whose unmount was approved lately, with when that lapses (see `enter`).
        var going: [String: DispatchTime] = [:]
    }

    private let state = Mutex(State())
    /// Told of each approval (`cancelWalks`), on the approving thread: the feeds hold their
    /// plans (`ListedVolumeFeeds`).
    private let goingObservers = Mutex<[@Sendable (String) -> Void]>([])

    /// How long a volume whose unmount was approved stops the walks that start on it, unless it
    /// is settled sooner (`volumeSettled`): by then the unmount has been tried.
    static let goingWindow: DispatchTimeInterval = .seconds(5)

    init() {}

    /// A walk or scan from `path` starts; `cancel` stops it.
    ///
    /// On a volume whose unmount was approved lately, `cancel` is set at once. Such a walk was
    /// queued before the approval looked for the walks to stop, or started since by a size
    /// service that had not heard of it yet; it must not open the volume while it is being
    /// unmounted (the eject would fail "Resource busy"). Walkers check the flag before they
    /// open anything. Taken under the same lock as `cancelWalks`'s list: a walk is either on
    /// that list (stopped and waited for) or sees the mark.
    func enter(path: String, cancel: CancelFlag) -> Token {
        let group = DispatchGroup()
        group.enter()
        let path = FolderPath.normalised(path)
        return state.withLock { state in
            let now = DispatchTime.now()
            if !state.going.isEmpty {
                state.going = state.going.filter { $0.value > now }
                if state.going.keys.contains(where: { FolderPath.isAtOrInside(path, $0) }) { cancel.set() }
            }
            state.next += 1
            state.entries[state.next] = Entry(path: path, cancel: cancel, group: group)
            return Token(id: state.next)
        }
    }

    /// The volume at `volumePath` stayed mounted (its unmount failed or was refused), or is gone
    /// (another one may be mounted there next): walks starting there are no longer stopped.
    func volumeSettled(_ volumePath: String) {
        let volume = FolderPath.normalised(volumePath)
        state.withLock { _ = $0.going.removeValue(forKey: volume) }
    }

    func leave(_ token: Token) {
        let entry = state.withLock { $0.entries.removeValue(forKey: token.id) }
        entry?.group.leave()
    }

    /// `observer` is told the mount path of each volume whose unmount is approved, on the
    /// approving thread, before the walks there are waited for.
    func observeGoing(_ observer: @escaping @Sendable (String) -> Void) {
        goingObservers.withLock { $0.append(observer) }
    }

    /// Tests: whether walks starting at or below `path` are stopped as they start.
    func isGoing(_ path: String) -> Bool {
        let path = FolderPath.normalised(path)
        let now = DispatchTime.now()
        return state.withLock { state in
            state.going.contains { $0.value > now && FolderPath.isAtOrInside(path, $0.key) }
        }
    }

    /// Stops every walk and scan at or below `volumePath` and waits until they have closed
    /// their folders, `timeout` at most. The number stopped. Walks that start there in the next
    /// few seconds are stopped as they start (`enter`).
    @discardableResult
    func cancelWalks(onVolumeAt volumePath: String, waitingUpTo timeout: DispatchTimeInterval) -> Int {
        let volume = FolderPath.normalised(volumePath)
        // The startup disk is never unmounted; "/" would match every walk.
        guard volume != "/" else { return 0 }
        let matching = state.withLock { state in
            state.going[volume] = .now() + Self.goingWindow
            return state.entries.values.filter { FolderPath.isAtOrInside($0.path, volume) }
        }
        for entry in matching { entry.cancel.set() }
        for observer in goingObservers.withLock({ $0 }) { observer(volume) }
        let deadline = DispatchTime.now() + timeout
        for entry in matching { _ = entry.group.wait(timeout: deadline) }
        return matching.count
    }
}

/// Lets the size service know a volume is going away (to forget what it knew about it).
nonisolated protocol VolumeEjectGuarding: AnyObject, Sendable {
    /// `handler` is called, on any thread, with the mount path of a volume about to be
    /// unmounted or gone.
    func setVolumeGoneHandler(_ handler: @escaping @Sendable (String) -> Void)
}

/// Keeps walks from blocking an eject. Without it an open folder makes `hdiutil detach` fail
/// ("Resource busy"); with it the walk's folders were closed in 21 ms and the eject went
/// through [measured `mxspike-szunmount`].
///
/// DiskArbitration asks for approval before unmounting: the callback tells the size service the
/// volume is going (so it starts nothing more there), stops every walk and scan on that volume
/// through `WalkRegistry`, waits up to 500 ms for them, and approves (it never refuses an
/// eject). See `approveUnmount` for why in that order. The approval comes before the unmount is
/// tried, which may still fail (a file open on the volume, another app refusing): the service
/// forgets the volume only once it is really gone, and starts its walks again if it stays. A
/// forced unmount skips approval; the walks then fail with EIO and end as `volumeGone`, and the
/// disappearance is a second signal.
nonisolated final class DiskArbitrationEjectGuard: VolumeEjectGuarding {
    private let registry: WalkRegistry
    private let queue = DispatchQueue(label: "mx.sizes.diskarbitration")
    /// Made in `init` and used again only in `deinit`: never shared while in use.
    private nonisolated(unsafe) let session: DASession?
    private let handler = Mutex<(@Sendable (String) -> Void)?>(nil)
    static let approvalWait: DispatchTimeInterval = .milliseconds(500)

    init(registry: WalkRegistry = .shared) {
        self.registry = registry
        session = DASessionCreate(kCFAllocatorDefault)
        guard let session else {
            Log.files.error("DiskArbitration unavailable: walks are stopped only by their volume's errors")
            return
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskUnmountApprovalCallback(session, nil, ejectGuardUnmountApproval, context)
        DARegisterDiskDisappearedCallback(session, nil, ejectGuardDiskDisappeared, context)
        DASessionSetDispatchQueue(session, queue)
    }

    deinit {
        guard let session else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let approval: DADiskUnmountApprovalCallback = ejectGuardUnmountApproval
        let disappeared: DADiskDisappearedCallback = ejectGuardDiskDisappeared
        // Approval callbacks are unregistered through the same call as the others.
        DAUnregisterCallback(session, unsafeBitCast(approval, to: UnsafeMutableRawPointer.self), context)
        DAUnregisterCallback(session, unsafeBitCast(disappeared, to: UnsafeMutableRawPointer.self), context)
        DASessionSetDispatchQueue(session, nil)
    }

    func setVolumeGoneHandler(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler.withLock { $0 = handler }
    }

    fileprivate func volumeWillUnmount(_ path: String) {
        let handler = handler.withLock { $0 }
        let stopped = Self.approveUnmount(of: path, registry: registry) { handler?($0) }
        if stopped > 0 { Log.files.info("Stopped \(stopped) walks before an unmount") }
    }

    fileprivate func volumeDisappeared(_ path: String) {
        let handler = handler.withLock { $0 }
        Self.approveUnmount(of: path, registry: registry, waitingUpTo: .milliseconds(0)) { handler?($0) }
    }

    /// What the guard does when a volume is about to go (tests run it with their own handler and
    /// registry), in this order:
    /// 1. `notify` (the size service queues `volumeGoing` on the main queue);
    /// 2. then every walk on the volume is stopped, and waited for up to `timeout`.
    ///
    /// The other order restarted the walks it stopped: a walk queues its end on the main queue
    /// right after it leaves the registry, ahead of `volumeGoing`, and the service, still
    /// holding the volume's state, started it again at once on the volume being unmounted
    /// [measured by WP5's verifier: 20 restarts in 20 rounds; a real FAT image opened in 7 of
    /// 10 non-forced detaches]. Told first, the service holds the volume by the time the stopped
    /// walks end, and starts nothing there until it knows whether the volume went. A walk the
    /// service starts before it hears of it, or one queued earlier, is stopped as it registers
    /// (`WalkRegistry.enter`). Returns how many were stopped.
    @discardableResult
    static func approveUnmount(
        of path: String, registry: WalkRegistry, waitingUpTo timeout: DispatchTimeInterval = approvalWait,
        notify: (String) -> Void
    ) -> Int {
        notify(path)
        return registry.cancelWalks(onVolumeAt: path, waitingUpTo: timeout)
    }

    fileprivate static func volumePath(of disk: DADisk) -> String? {
        guard let description = DADiskCopyDescription(disk) as? [CFString: Any],
            let url = description[kDADiskDescriptionVolumePathKey] as? URL
        else { return nil }
        return FolderPath.normalised(FolderIdentity.fileSystemPath(url))
    }
}

private nonisolated func ejectGuardUnmountApproval(_ disk: DADisk, _ context: UnsafeMutableRawPointer?)
    -> Unmanaged<DADissenter>?
{
    guard let context, let path = DiskArbitrationEjectGuard.volumePath(of: disk) else { return nil }
    Unmanaged<DiskArbitrationEjectGuard>.fromOpaque(context).takeUnretainedValue().volumeWillUnmount(path)
    return nil  // approve
}

private nonisolated func ejectGuardDiskDisappeared(_ disk: DADisk, _ context: UnsafeMutableRawPointer?) {
    guard let context, let path = DiskArbitrationEjectGuard.volumePath(of: disk) else { return }
    Unmanaged<DiskArbitrationEjectGuard>.fromOpaque(context).takeUnretainedValue().volumeDisappeared(path)
}
