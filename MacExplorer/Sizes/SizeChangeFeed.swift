import CoreServices
import Darwin
import Foundation
import os

/// What an event says beyond "something in this folder changed".
nonisolated struct ChangeFlags: OptionSet, Sendable, Hashable {
    let rawValue: UInt32

    init(rawValue: UInt32) { self.rawValue = rawValue }

    /// Events were coalesced or dropped: everything below the path may have changed.
    static let mustScanSubDirs = ChangeFlags(rawValue: 1 << 0)
    /// A watched root itself was moved, renamed or deleted.
    static let rootChanged = ChangeFlags(rawValue: 1 << 1)
    static let eventIdsWrapped = ChangeFlags(rawValue: 1 << 2)
    /// The replay of past events (since the ID the stream was created with) is complete.
    static let historyDone = ChangeFlags(rawValue: 1 << 3)
    static let mount = ChangeFlags(rawValue: 1 << 4)
    static let unmount = ChangeFlags(rawValue: 1 << 5)
    /// The folder at exactly this path was renamed, moved or removed (FSEvents names it at its
    /// old path and at its new one): what is cached at or below that path describes another
    /// folder now, or the same one after a stay elsewhere whose changes were reported under the
    /// other path (§4.6 rule 4a).
    static let folderMoved = ChangeFlags(rawValue: 1 << 6)
    /// (Step-2 review round 3) A folder above the stream's paths was renamed, moved or removed,
    /// as the feed's own watch of those folders found (`ChangeFeed.watchMoves`), not FSEvents:
    /// the rows at and below it describe another folder now, or this one after a stay elsewhere
    /// (§4.6 rule 6a). It carries no event ID (0).
    static let ancestorMoved = ChangeFlags(rawValue: 1 << 7)
    /// (Step-2 review round 3) Delivered by a stream since replaced, in the short while it runs
    /// on (`FSEventsChangeFeed.watch`): mapped as usual, but it does not tell how far the current
    /// stream has delivered, whose own events may still come with lower IDs.
    static let replacedStream = ChangeFlags(rawValue: 1 << 8)

    init(fsEventFlags flags: UInt32) {
        var result: ChangeFlags = []
        let pairs: [(Int, ChangeFlags)] = [
            (kFSEventStreamEventFlagMustScanSubDirs, .mustScanSubDirs), (kFSEventStreamEventFlagUserDropped, .mustScanSubDirs),
            (kFSEventStreamEventFlagKernelDropped, .mustScanSubDirs), (kFSEventStreamEventFlagRootChanged, .rootChanged),
            (kFSEventStreamEventFlagEventIdsWrapped, .eventIdsWrapped), (kFSEventStreamEventFlagHistoryDone, .historyDone),
            (kFSEventStreamEventFlagMount, .mount), (kFSEventStreamEventFlagUnmount, .unmount),
        ]
        for (bit, flag) in pairs where flags & UInt32(bit) != 0 { result.insert(flag) }
        self = result
    }
}

/// One folder whose items changed, with the highest event ID seen for it in its delivery.
nonisolated struct ChangeEvent: Sendable, Equatable {
    /// Normalised: FSEvents' "…/b/" arrives as "…/b".
    var path: String
    var flags: ChangeFlags
    var id: UInt64

    init(path: String, flags: ChangeFlags = [], id: UInt64) {
        self.path = FolderPath.normalised(path)
        self.flags = flags
        self.id = id
    }

    /// What one event of a file-level stream says about folders: an item that changed is a
    /// change of the folder holding it (what a directory-level stream reports, so the mapping
    /// rules stay the same), and a folder renamed, moved or removed is also named as such at
    /// its own path. Events about the stream itself (replay done, events dropped, a watched
    /// root moved, mounts) keep their path.
    ///
    /// The stream is file-level for that second part: a directory-level stream says only that
    /// the parent changed, with no flags [measured, review round 2: `mv nm nm.bak; mv nm.bak nm`
    /// gives "proj/" twice, live and replayed, while a file-level stream gives "proj/nm.bak" and
    /// "proj/nm" with ItemRenamed and ItemIsDir, live, replayed from the volume's history, and
    /// live on FAT]. It costs the same live (FSEvents sends one event per change either way:
    /// 200,000 files made, 200,360 events against 200,251), and more to replay, where history
    /// keeps one record per folder or per item: 820 events against 200,404 for that tree,
    /// 0.03 s against 0.54 s of CPU on the stream's queue.
    static func folderChanges(path rawPath: String, flags: UInt32) -> [(path: String, flags: ChangeFlags)] {
        let path = FolderPath.normalised(rawPath)
        let aboutTheStream =
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagHistoryDone | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        let item =
            kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsSymlink
            | kFSEventStreamEventFlagItemIsHardlink | kFSEventStreamEventFlagItemIsLastHardlink
        guard flags & UInt32(aboutTheStream) == 0, flags & UInt32(item) != 0 else {
            return [(path, ChangeFlags(fsEventFlags: flags))]
        }
        var changes: [(path: String, flags: ChangeFlags)] = [(FolderPath.parent(of: path) ?? path, [])]
        let moved = kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved
        if flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0, flags & UInt32(moved) != 0 {
            changes.append((path, .folderMoved))
        }
        return changes
    }
}

/// Tells the size service what changed on disk. One stream per volume, over the folders the
/// service names (what is on screen and what is being walked), replaying the history from an
/// event ID when asked. A fake in tests.
@MainActor protocol ChangeFeed: AnyObject {
    /// Each delivery for a volume, deduplicated by path, on the main actor.
    var onEvents: (@MainActor (_ volume: String, _ events: [ChangeEvent]) -> Void)? { get set }
    /// Replaces the volume's stream with one over `paths`, delivering the events after `since`
    /// first (then `historyDone`), or only new ones when `since` is nil. Empty `paths` stops
    /// it. False when no stream could be made (nothing will be delivered).
    @discardableResult
    func watch(volume: String, paths: [String], exclusions: [String], since: UInt64?) -> Bool
    /// (Step-2 review round 3) Watches `folders` (the folders above the stream's paths) for
    /// being renamed, moved or removed, from now on instead of what was watched for the volume.
    /// Each one found is delivered as an `ancestorMoved` event at its path. FSEvents tells of
    /// such a move with a `RootChanged` for one of the stream's paths below the folder (the
    /// last one given), and sometimes for none [measured]. Returns the folders it watches (one
    /// it cannot open is not).
    @discardableResult
    func watchMoves(volume: String, folders: Set<String>) -> Set<String>
    /// Delivers now, through `onEvents`, the moves found and not delivered yet: at quit, before
    /// how far rows were watched is written down.
    func deliverPendingMoves()
    /// `FSEventsGetCurrentEventId()`.
    var currentEventID: UInt64 { get }
    /// The volume's event database (`FSEventsCopyUUIDForDevice`); nil when it keeps no history
    /// (FAT, exFAT, some disk images), whose sizes are then kept in memory only.
    func historyUUID(forDevice device: dev_t) -> String?
}

/// The feed on FSEvents: file-level events mapped to the folders holding them, with folders
/// renamed or removed named at their own path (`ChangeEvent.folderChanges`),
/// `kFSEventStreamCreateFlagWatchRoot`, a latency of one second, callbacks on a private serial
/// queue. Each callback's events are deduplicated by folder there (a storm of 22,201 events in
/// 770 callbacks becomes about 2,000 folders [measured]) before one hop to the main actor.
///
/// (Step-2 review round 3) The folders above the streams' paths are watched by `FolderMoveWatch`.
final class FSEventsChangeFeed: ChangeFeed {
    var onEvents: (@MainActor (_ volume: String, _ events: [ChangeEvent]) -> Void)?

    private let queue = DispatchQueue(label: "mx.sizes.events", qos: .utility)
    private let latency: CFTimeInterval
    private var streams: [String: (stream: FSEventStreamRef, generation: Int)] = [:]
    /// Streams replaced by one without a replay, kept until they have delivered what they held.
    private var retiring: [Int: FSEventStreamRef] = [:]
    private var generation = 0
    private let moves = FolderMoveWatch()

    init(latency: CFTimeInterval = 1.0) {
        self.latency = latency
        moves.whenFound { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.deliverPendingMoves() }
            }
        }
    }

    isolated deinit {
        for entry in streams.values { Self.stop(entry.stream) }
        for stream in retiring.values { Self.stop(stream) }
        moves.stopAll()
    }

    var currentEventID: UInt64 { FSEventsGetCurrentEventId() }

    func historyUUID(forDevice device: dev_t) -> String? {
        guard let uuid = FSEventsCopyUUIDForDevice(device) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// (Step-2 review round 3) A stream replaced by another goes on until its latency is over,
    /// and what it delivers meanwhile is mapped: stopped at once, what it had not delivered yet
    /// was lost. That is a `RootChanged` (never replayed), and on a volume without history, where
    /// the next stream starts from now, every change of its last second. Flushing it first is
    /// not enough: `FSEventStreamFlushSync` returns before the event service has sent its changes
    /// [measured: none delivered by then in 4 runs of 4], and a `RootChanged` was not delivered
    /// by it once either. Its events are delivered but its `historyDone` (`deliver`), marked as a
    /// replaced stream's (they say nothing of how far the new stream has delivered); what both
    /// streams deliver is mapped twice (the service's rules compare event IDs; a `MustScanSubDirs`
    /// given twice may walk a row again, never keep a stale one).
    @discardableResult
    func watch(volume: String, paths: [String], exclusions: [String], since: UInt64?) -> Bool {
        let previous = streams.removeValue(forKey: volume)
        let made = paths.isEmpty ? nil : makeStream(volume: volume, paths: paths, exclusions: exclusions, since: since)
        if let previous {
            if made != nil {
                let retired = previous.generation
                retiring[retired] = previous.stream
                DispatchQueue.main.asyncAfter(deadline: .now() + latency + 0.5) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let stream = self?.retiring.removeValue(forKey: retired) else { return }
                        Self.stop(stream)
                    }
                }
            } else {
                Self.stop(previous.stream)
            }
        }
        if let made { streams[volume] = made }
        return paths.isEmpty || made != nil
    }

    private func makeStream(volume: String, paths: [String], exclusions: [String], since: UInt64?)
        -> (stream: FSEventStreamRef, generation: Int)?
    {
        generation += 1
        let delivery = SizeEventDelivery(volume: volume, generation: generation) { [weak self] volume, generation, events in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.deliver(volume, generation, events) }
            }
        }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(delivery).toOpaque(), retain: nil,
            release: sizeEventDeliveryRelease, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents)
        let start = since.map { FSEventStreamEventId($0) } ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        guard
            let stream = FSEventStreamCreate(
                kCFAllocatorDefault, sizeEventCallback, &context, paths as CFArray, start, latency, flags)
        else {
            // The stream never took the delivery: balance the retain given to it.
            Unmanaged<SizeEventDelivery>.fromOpaque(context.info!).release()
            Log.files.error("Cannot watch folder sizes on \(volume, privacy: .private)")
            return nil
        }
        if !exclusions.isEmpty {
            // At most 8; they only save callbacks, the mapping rules stay the authority.
            FSEventStreamSetExclusionPaths(stream, Array(exclusions.prefix(8)) as CFArray)
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return (stream, generation)
    }

    @discardableResult
    func watchMoves(volume: String, folders: Set<String>) -> Set<String> {
        moves.watch(volume: volume, folders: folders)
    }

    func deliverPendingMoves() {
        for (volume, folders) in moves.take() {
            onEvents?(volume, folders.map { ChangeEvent(path: $0, flags: .ancestorMoved, id: 0) })
        }
    }

    private static func stop(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// A stream since replaced keeps its events but its `historyDone`, which would be taken for
    /// the new stream's (see `watch`), and they are marked `replacedStream`.
    private func deliver(_ volume: String, _ generation: Int, _ events: [ChangeEvent]) {
        if streams[volume]?.generation == generation {
            onEvents?(volume, events)
            return
        }
        let events = events.compactMap { event in
            event.flags.contains(.historyDone)
                ? nil : ChangeEvent(path: event.path, flags: event.flags.union(.replacedStream), id: event.id)
        }
        if !events.isEmpty { onEvents?(volume, events) }
    }
}

/// (Step-2 review round 3) Watches the folders above a size stream's paths for being renamed,
/// moved or removed: an event-only descriptor (`O_EVTONLY`, which never keeps a volume from
/// unmounting) and a vnode source for each [measured on APFS and FAT: one event per rename, at
/// the folder that moved; none for an entry added or renamed in it]. FSEvents tells of such a move
/// only with a `RootChanged` for one of the stream's paths below the folder (the last one given),
/// and sometimes for none [measured: none in 1 run of 245], and nothing in its history names it
/// there.
///
/// A folder found moved is re-opened at its path at once (if it is back there, the watch goes
/// on), and handed over through `found`. The folders are those of a path the user opened: the
/// folder shown and those above it. Not on network volumes (a slow server would stall the
/// opening): the service does not ask for them there.
///
/// Every property is used on `queue` only (the sources' handlers run there, the other calls wait
/// for it), hence `@unchecked Sendable`.
nonisolated final class FolderMoveWatch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mx.sizes.moves", qos: .utility)
    private var found: (@Sendable () -> Void)?
    private var sources: [String: [String: any DispatchSourceFileSystemObject]] = [:]
    private var pending: [String: [String]] = [:]

    init() {}

    /// `found` is called on the watch's queue each time a move is found (then `take` it).
    func whenFound(_ found: @escaping @Sendable () -> Void) {
        queue.sync { self.found = found }
    }

    /// Watches exactly `folders` of `volume` from now on; returns those it watches. A handler
    /// already queued runs first, so a move found just before a folder stops being watched is
    /// kept for `take`.
    func watch(volume: String, folders: Set<String>) -> Set<String> {
        queue.sync {
            var watched = sources[volume] ?? [:]
            for (folder, source) in watched where !folders.contains(folder) {
                source.cancel()
                watched[folder] = nil
            }
            for folder in folders where watched[folder] == nil {
                watched[folder] = arm(folder, volume: volume)
            }
            sources[volume] = watched.isEmpty ? nil : watched
            return Set(watched.keys)
        }
    }

    /// The folders found moved since the last call, by volume, in the order found.
    func take() -> [String: [String]] {
        queue.sync {
            defer { pending = [:] }
            return pending
        }
    }

    func stopAll() {
        queue.sync {
            for source in sources.values.flatMap(\.values) { source.cancel() }
            sources = [:]
        }
    }

    /// On `queue`. No link is followed anywhere on the path (D24): a folder that cannot be
    /// opened so is not watched.
    private func arm(_ folder: String, volume: String) -> (any DispatchSourceFileSystemObject)? {
        let descriptor = open(folder, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.rename, .delete, .revoke], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            self.handle(folder, volume: volume, source: source)
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    /// On `queue`. A volume unmounting revokes the descriptor: that is no move (the service
    /// learns of it from DiskArbitration), and the folder is no longer watched. A folder that
    /// moved took the watched folders below it along, their descriptors following them: each is
    /// opened again at its path, where another folder may be now (or nothing: then it is not
    /// watched until asked for again).
    private func handle(_ folder: String, volume: String, source: any DispatchSourceFileSystemObject) {
        guard sources[volume]?[folder] === source else { return }
        if source.data.contains(.revoke) {
            source.cancel()
            sources[volume]?[folder] = nil
            return
        }
        let moved = (sources[volume] ?? [:]).keys.filter { FolderPath.isAtOrInside($0, folder) }
        for path in moved {
            sources[volume]?[path]?.cancel()
            sources[volume]?[path] = arm(path, volume: volume)
        }
        if pending[volume]?.contains(folder) != true { pending[volume, default: []].append(folder) }
        found?()
    }
}

/// What a stream's callback needs: which volume and stream it serves, and how to hand events
/// over. Retained by the stream, released with it.
nonisolated final class SizeEventDelivery: Sendable {
    let volume: String
    let generation: Int
    let send: @Sendable (String, Int, [ChangeEvent]) -> Void

    init(volume: String, generation: Int, send: @escaping @Sendable (String, Int, [ChangeEvent]) -> Void) {
        self.volume = volume
        self.generation = generation
        self.send = send
    }
}

private nonisolated func sizeEventDeliveryRelease(_ info: UnsafeRawPointer?) {
    guard let info else { return }
    Unmanaged<SizeEventDelivery>.fromOpaque(info).release()
}

/// On the feed's serial queue: map each event to folders, deduplicate by folder (flags merged,
/// highest ID kept), keep `historyDone` last, then hand over.
private nonisolated func sizeEventCallback(
    _ stream: ConstFSEventStreamRef,
    _ info: UnsafeMutableRawPointer?,
    _ count: Int,
    _ paths: UnsafeMutableRawPointer,
    _ flags: UnsafePointer<FSEventStreamEventFlags>,
    _ ids: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    let delivery = Unmanaged<SizeEventDelivery>.fromOpaque(info).takeUnretainedValue()
    let cPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    var order: [String] = []
    var merged: [String: (flags: ChangeFlags, id: UInt64)] = [:]
    var historyDone: [ChangeEvent] = []
    for index in 0..<count {
        let eventFlags = flags[index]
        if eventFlags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
            historyDone.append(ChangeEvent(path: String(cString: cPaths[index]), flags: .historyDone, id: ids[index]))
            continue
        }
        for change in ChangeEvent.folderChanges(path: String(cString: cPaths[index]), flags: eventFlags) {
            if let existing = merged[change.path] {
                merged[change.path] = (existing.flags.union(change.flags), max(existing.id, ids[index]))
            } else {
                order.append(change.path)
                merged[change.path] = (change.flags, ids[index])
            }
        }
    }
    var events = order.compactMap { path in merged[path].map { ChangeEvent(path: path, flags: $0.flags, id: $0.id) } }
    events += historyDone
    delivery.send(delivery.volume, delivery.generation, events)
}
