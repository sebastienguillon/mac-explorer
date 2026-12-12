import CoreServices
import Darwin
import Foundation
import Synchronization
import os

/// One event as a stream gives it: the path as FSEvents spells it (relative to the volume's
/// root on a mount that keeps a history, absolute on one that does not), its flags, its id and
/// the item's inode (`fileID`, 0 when none was given).
nonisolated struct RawFolderEvent: Sendable, Equatable {
    let id: UInt64
    let path: String
    let flags: UInt32
    let fileID: UInt64
}

/// A folder renamed or moved, as the feed keeps it (rule B18): its inode (the event's fileID,
/// which is `lstat`'s inode and a row's mark), the path the event names below the volume's root,
/// and when it arrived (the feed's clock, seconds). The path is FSEvents' spelling: the last
/// name as the renaming process typed it, the names above as the kernel cached them. It is never
/// a key: it only says where to look.
nonisolated struct FolderEvent: Sendable, Equatable {
    let id: UInt64
    let path: String
    let fileID: UInt64
    let flags: UInt32
    let arrival: Double
}

/// A folder renamed, as the buffer's entries tell it (`FeedBuffer.renames`): the id of the event
/// of its new path, its inode, its old path (nil when that was not heard) and its new path.
nonisolated struct FolderRename: Sendable {
    let id: UInt64
    let fileID: UInt64
    let old: FeedFollowing.Path?
    let new: FeedFollowing.Path
}

/// What one raw event tells the feed.
nonisolated enum ParsedFolderEvent: Sendable, Equatable {
    /// A folder renamed or moved, below the root. With Removed too: FAT gives a plain rename's
    /// new path Removed|Renamed (m1), so the flag cannot tell a removal there; `placeNow`
    /// compares the folder's birth instead (sticks F1).
    case kept(FolderEvent)
    /// A folder removed without a rename (deleted): its inode, the event id and when it came.
    case removed(fileID: UInt64, id: UInt64, arrival: Double)
    /// A folder made (Created, not Renamed), below the root. With Removed too when FSEvents
    /// folded the removal of the folder that stood there into the same event: a folder removed
    /// and made again at once (FAT gives it Created|Removed|IsDir with the one inode,
    /// `mxspike-f3-events.sh`). Used only to tell a folder made at a gone folder's path from one
    /// moved there (`ListedVolumeFeeds.arrivedByRename`); it plans nothing.
    case made(FolderEvent)
    /// The replay of the mount's history is over.
    case historyDone(id: UInt64)
    /// A volume was mounted (in the replay: the current mount's own entry).
    case mount(id: UInt64)
    /// Events were lost: the burst cannot be trusted.
    case dropped
    /// The volume went away (Unmount), or its root changed (RootChanged, `id` not 0).
    case gone(id: UInt64)
    /// Nothing the feed uses.
    case ignored
    /// A path neither below the mount nor relative: dropped, and counted.
    case outside
}

/// Reads raw events of one mount (`mount`, as `statfs` names it).
nonisolated struct FolderEventParser: Sendable {
    let mount: String
    /// `realpath(mount)`, when it is spelled otherwise (/tmp is /private/tmp).
    let realMount: String?

    init(mount: String) {
        self.mount = mount
        let resolved = realpath(mount, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }
        realMount = resolved.flatMap { $0.utf8.elementsEqual(mount.utf8) ? nil : $0 }
    }

    static let mustScanSubDirs = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
    static let userDropped = UInt32(kFSEventStreamEventFlagUserDropped)
    static let kernelDropped = UInt32(kFSEventStreamEventFlagKernelDropped)
    static let idsWrapped = UInt32(kFSEventStreamEventFlagEventIdsWrapped)
    static let historyDone = UInt32(kFSEventStreamEventFlagHistoryDone)
    static let rootChanged = UInt32(kFSEventStreamEventFlagRootChanged)
    static let mountFlag = UInt32(kFSEventStreamEventFlagMount)
    static let unmountFlag = UInt32(kFSEventStreamEventFlagUnmount)
    static let removedFlag = UInt32(kFSEventStreamEventFlagItemRemoved)
    static let createdFlag = UInt32(kFSEventStreamEventFlagItemCreated)
    static let renamedFlag = UInt32(kFSEventStreamEventFlagItemRenamed)
    static let isDirFlag = UInt32(kFSEventStreamEventFlagItemIsDir)
    static let dropFlags = mustScanSubDirs | userDropped | kernelDropped | idsWrapped

    func parse(_ raw: RawFolderEvent, arrival: Double) -> ParsedFolderEvent {
        let flags = raw.flags
        if flags & Self.historyDone != 0 { return .historyDone(id: raw.id) }
        if flags & Self.dropFlags != 0 { return .dropped }
        if flags & Self.unmountFlag != 0 { return .gone(id: raw.id) }
        // At the start a stream may say its root changed with id 0: nothing happened.
        if flags & Self.rootChanged != 0 { return raw.id == 0 ? .ignored : .gone(id: raw.id) }
        if flags & Self.mountFlag != 0 { return .mount(id: raw.id) }
        guard flags & Self.isDirFlag != 0, FolderIdentity.isRealInode(raw.fileID) else { return .ignored }
        let renamed = flags & Self.renamedFlag != 0
        let removed = flags & Self.removedFlag != 0
        let created = flags & Self.createdFlag != 0
        // Files, and folders only changed, give nothing: deleting a big tree fills nothing. Folders
        // made are kept apart, capped (`FeedBuffer.madeCap`).
        guard renamed || removed || created else { return .ignored }
        guard let path = relative(raw.path) else { return renamed || removed ? .outside : .ignored }
        if path.isEmpty { return .ignored }
        if renamed {
            return .kept(FolderEvent(id: raw.id, path: path, fileID: raw.fileID, flags: flags, arrival: arrival))
        }
        if created { return .made(FolderEvent(id: raw.id, path: path, fileID: raw.fileID, flags: flags, arrival: arrival)) }
        return .removed(fileID: raw.fileID, id: raw.id, arrival: arrival)
    }

    /// The path below the volume's root, by bytes: a relative path as it is, an absolute one
    /// with the mount point (as `statfs` or `realpath` spells it) taken off. Nil for any other.
    func relative(_ path: String) -> String? {
        let bytes = Array(path.utf8)
        guard bytes.first == UInt8(ascii: "/") else { return path }
        for root in [mount] + (realMount.map { [$0] } ?? []) {
            let prefix = Array(root.utf8)
            if bytes == prefix { return "" }
            if bytes.count > prefix.count, bytes.starts(with: prefix), bytes[prefix.count] == UInt8(ascii: "/") {
                return String(decoding: bytes[(prefix.count + 1)...], as: UTF8.self)
            }
        }
        return nil
    }
}

/// The events one volume's feed holds (behind its lock): the kept entries of the last minute,
/// and the inodes of the folders removed meanwhile (for `placeNow`). Pruned by arrival time at
/// each append and each snapshot. While the mount's history is replayed (until HistoryDone) the
/// entries are kept as they come; at HistoryDone those older than the current mount's own Mount
/// entry are dropped: a driver whose history outlives a mount must not replay an earlier one.
/// The rest counts as arriving at HistoryDone, when its plan comes: a replay can take longer
/// than the window (a mount session of 140,000 file events took 92 s on FAT32), and pruned as it
/// came, the renames it gave first were lost [measured: `mxspike-fm-replay.sh` first].
nonisolated struct FeedBuffer: Sendable {
    /// How long a kept entry is used.
    static let window = 60.0
    /// More than this many kept entries, or removed inodes, counts as a drop.
    static let entryCap = 50_000
    static let removedCap = 100_000
    /// Folders made, kept apart: when twice this many are held, the oldest are dropped down to
    /// this many (copying a big tree onto the volume makes many). Never a drop of the renames.
    static let madeCap = 4096


    private(set) var entries: [FolderEvent] = []
    private(set) var removed: [(fileID: UInt64, id: UInt64, arrival: Double)] = []
    /// The folders made (not renamed) of the last minute, for `latestMaking` only.
    private(set) var made: [FolderEvent] = []
    /// True until HistoryDone.
    private(set) var replaying = true
    /// The replayed entries kept after the Mount cutoff.
    private(set) var replayed = 0
    private var highestMount: UInt64 = 0
    /// Kept entries counted since the last snapshot taken for a plan: a plan in flight is
    /// followed by another when this moved.
    private(set) var generation = 0

    /// What adding an event did.
    enum Effect: Equatable {
        case none
        /// A kept entry arrived live: (re)arm the quiet timer.
        case kept
        case historyDone
        case dropped
        case gone
        case outside
    }

    mutating func add(_ parsed: ParsedFolderEvent, now: Double) -> Effect {
        switch parsed {
        case .kept(let event):
            entries.append(event)
            generation += 1
            if entries.count > Self.entryCap { return drop() }
            return replaying ? .none : .kept
        case .removed(let fileID, let id, let arrival):
            removed.append((fileID, id, arrival))
            if removed.count > Self.removedCap { return drop() }
            return .none
        case .made(let event):
            // The removal folded into the event counts as before: as a removal.
            if event.flags & FolderEventParser.removedFlag != 0 {
                removed.append((event.fileID, event.id, event.arrival))
                if removed.count > Self.removedCap { return drop() }
            }
            made.append(event)
            if made.count >= 2 * Self.madeCap { made.removeFirst(made.count - Self.madeCap) }
            return .none
        case .mount(let id):
            if replaying { highestMount = max(highestMount, id) }
            return .none
        case .historyDone:
            guard replaying else { return .none }
            replaying = false
            if highestMount > 0 {
                entries.removeAll { $0.id < highestMount }
                removed.removeAll { $0.id < highestMount }
                made.removeAll { $0.id < highestMount }
            }
            entries = entries.map { FolderEvent(id: $0.id, path: $0.path, fileID: $0.fileID, flags: $0.flags, arrival: now) }
            made = made.map { FolderEvent(id: $0.id, path: $0.path, fileID: $0.fileID, flags: $0.flags, arrival: now) }
            removed = removed.map { ($0.fileID, $0.id, now) }
            replayed = entries.count
            return .historyDone
        case .dropped:
            return drop()
        case .gone:
            return .gone
        case .outside:
            return .outside
        case .ignored:
            return .none
        }
    }

    /// Events were lost: what the buffer holds cannot be trusted. Later events are used.
    mutating func drop() -> Effect {
        entries.removeAll()
        removed.removeAll()
        made.removeAll()
        generation += 1
        return .dropped
    }

    mutating func prune(now: Double) {
        // The replay is planned whole at HistoryDone, however long it takes to come.
        guard !replaying else { return }
        let oldest = now - Self.window
        if let first = entries.first, first.arrival < oldest { entries.removeAll { $0.arrival < oldest } }
        if let first = removed.first, first.arrival < oldest { removed.removeAll { $0.arrival < oldest } }
        if let first = made.first, first.arrival < oldest { made.removeAll { $0.arrival < oldest } }
    }

    /// Changes whenever an entry, a making or a removal is added or pruned: what was read from
    /// the buffer still holds while it is the same.
    var fingerprint: [UInt64] {
        [
            UInt64(entries.count), entries.last?.id ?? 0, entries.first?.id ?? 0, UInt64(made.count), made.last?.id ?? 0,
            made.first?.id ?? 0, UInt64(removed.count), removed.last?.id ?? 0, removed.first?.id ?? 0,
            UInt64(generation),
        ]
    }

    /// Whether `fileID` was removed (not renamed) in the last minute.
    func wasRemoved(_ fileID: UInt64) -> Bool { removed.contains { $0.fileID == fileID } }

    /// The latest kept entry (a rename) of `fileID` since its last removal, nil when none: the
    /// path a folder with that inode was last renamed to or from (rule B9, `arrivals`).
    func latestRename(of fileID: UInt64) -> FolderEvent? {
        let removal = removed.lazy.filter { $0.fileID == fileID }.map(\.id).max() ?? 0
        return entries.lazy.filter { $0.fileID == fileID && $0.id > removal }.max { $0.id < $1.id }
    }

    /// Where the folder with `fileID` was made, when that is the latest the feed heard of it: a
    /// folder made (`made`) with no rename of the inode since, and no removal since but the one
    /// folded into its own event. Nil otherwise (rule B9, `arrivedByRename`).
    func latestMaking(of fileID: UInt64) -> FolderEvent? {
        Self.latestMaking(of: fileID, made: made, entries: entries, removed: removed)
    }

    /// `latestMaking(of:)` on a snapshot of the buffer (a plan's).
    static func latestMaking(
        of fileID: UInt64, made: [FolderEvent], entries: [FolderEvent], removed: [(fileID: UInt64, id: UInt64, arrival: Double)]
    ) -> FolderEvent? {
        let removal = removed.lazy.filter { $0.fileID == fileID }.map(\.id).max() ?? 0
        guard let making = made.lazy.filter({ $0.fileID == fileID && $0.id >= removal }).max(by: { $0.id < $1.id })
        else { return nil }
        if entries.contains(where: { $0.fileID == fileID && $0.id > making.id }) { return nil }
        return making
    }

    /// The renames of the buffer, in the order heard (`FeedBuffer.renames`).
    func renames() -> [FolderRename] { Self.renames(entries, removed: removed) }

    /// Each rename the entries tell, in the order heard: two entries of one inode in a row (since
    /// its last removal before them) at paths with other names, the earlier its old path. An
    /// inode's only entry since its last removal is a rename whose old path was not heard (`old`
    /// nil). Entries of an inode before one of its removals were another folder's.
    static func renames(_ entries: [FolderEvent], removed: [(fileID: UInt64, id: UInt64, arrival: Double)]) -> [FolderRename] {
        var removals: [UInt64: [UInt64]] = [:]
        for entry in removed { removals[entry.fileID, default: []].append(entry.id) }
        // Each inode's entries since a removal, in the order heard.
        var runs: [UInt64: [[FolderEvent]]] = [:]
        for entry in entries.sorted(by: { $0.id < $1.id }) {
            var inode = runs[entry.fileID] ?? []
            if let before = inode.last?.last,
                removals[entry.fileID]?.contains(where: { $0 > before.id && $0 < entry.id }) != true
            {
                inode[inode.count - 1].append(entry)
            } else {
                inode.append([entry])
            }
            runs[entry.fileID] = inode
        }
        var found: [FolderRename] = []
        let names = FeedFollowing.Names()
        for (fileID, inode) in runs {
            for run in inode {
                if run.count == 1 {
                    found.append(FolderRename(id: run[0].id, fileID: fileID, old: nil, new: FeedFollowing.Path(run[0].path)))
                    continue
                }
                for index in 1..<run.count {
                    let old = FeedFollowing.Path(run[index - 1].path)
                    let new = FeedFollowing.Path(run[index].path)
                    // The second entry of a pair that is the first of the next: the same place.
                    if names.inside(old, new), names.inside(new, old) { continue }
                    found.append(FolderRename(id: run[index].id, fileID: fileID, old: old, new: new))
                }
            }
        }
        return found.sorted { $0.id < $1.id }
    }

    /// Where `path`, heard at event `id` (the folder with `fileID`'s), stands after the renames
    /// heard since of the folders above it: each carries it from below its old path to below its
    /// new one, in the order heard. `renames` in that order (`renames()`).
    static func carried(_ path: String, of fileID: UInt64, after id: UInt64, renames: [FolderRename]) -> String {
        let names = FeedFollowing.Names()
        var place = FeedFollowing.Path(path)
        var moved = false
        // The first rename heard after `id`.
        var start = 0
        var end = renames.count
        while start < end {
            let middle = (start + end) / 2
            if renames[middle].id > id { end = middle } else { start = middle + 1 }
        }
        while start < renames.count {
            let rename = renames[start]
            start += 1
            guard rename.fileID != fileID, let old = rename.old, names.strictlyInside(place, old) else { continue }
            place = FeedFollowing.rebase(place, old, rename.new)
            moved = true
        }
        return moved ? place.string : path
    }

    /// Whether a folder arrived by a rename above `key` (names compared as FAT and exFAT compare
    /// them), and is still there as far as the feed heard, that did not bring the gone folder's
    /// row with it: what stands at `key` came with it, or was put in it since [re-check 3, code
    /// F2 and F3]. Walked back from the latest rename: through a rename that carried the row (a
    /// window's move took it from that rename's old path: one of `rowWasAt`, the keys the row had
    /// before), the key is followed back to where it was; a folder that moved on since, without
    /// the key, left [final re-check, RC4-3: a tree made again at a gone folder's path, its parent
    /// then renamed by a window, was refused its rows]. `renames` in the order heard.
    static func arrivedAbove(_ key: String, rowWasAt: [String], renames: [FolderRename]) -> Bool {
        let names = FeedFollowing.Names()
        let before = rowWasAt.map { FeedFollowing.Path($0) }
        var place = FeedFollowing.Path(key)
        var left: Set<UInt64> = []
        for rename in renames.reversed() {
            if names.strictlyInside(place, rename.new) {
                if let old = rename.old {
                    let was = FeedFollowing.rebase(place, rename.new, old)
                    if before.contains(where: { names.inside(was, $0) && names.inside($0, was) }) {
                        place = was
                        continue
                    }
                }
                if !left.contains(rename.fileID) { return true }
            }
            left.insert(rename.fileID)
        }
        return false
    }

    /// For each inode with kept entries, the latest since its last removal.
    static func latestRenames(_ entries: [FolderEvent], removed: [(fileID: UInt64, id: UInt64, arrival: Double)])
        -> [UInt64: FolderEvent]
    {
        var removal: [UInt64: UInt64] = [:]
        for entry in removed { removal[entry.fileID] = max(removal[entry.fileID] ?? 0, entry.id) }
        var latest: [UInt64: FolderEvent] = [:]
        for entry in entries where entry.id > (removal[entry.fileID] ?? 0) {
            if let known = latest[entry.fileID], known.id > entry.id { continue }
            latest[entry.fileID] = entry
        }
        return latest
    }
}

/// One running stream; `FolderEventSource.stop` ends it.
nonisolated final class FolderEventStreamToken: @unchecked Sendable {
    let device: dev_t
    let mount: String
    /// The real source's stream and its context box; nothing for a fake.
    fileprivate var stream: FSEventStreamRef?
    fileprivate var box: Unmanaged<FSEventsBox>?
    let id: Int

    init(device: dev_t, mount: String, id: Int) {
        self.device = device
        self.mount = mount
        self.id = id
    }
}

/// Where the feed's events come from: FSEvents in the app, a fake in the tests (rule B18).
nonisolated protocol FolderEventSource: AnyObject, Sendable {
    /// Starts a stream of the whole device `device` mounted at `mount`, from `since` (0: the
    /// mount's history, then live), delivering batches on `queue`. Nil when it cannot start.
    func start(
        device: dev_t, mount: String, since: UInt64, latency: Double, queue: DispatchQueue,
        deliver: @escaping @Sendable ([RawFolderEvent]) -> Void
    ) -> FolderEventStreamToken?
    func stop(_ token: FolderEventStreamToken)
    /// Delivers the events the stream holds back (its latency) before it returns.
    func flush(_ token: FolderEventStreamToken)
    /// The id of the latest event the system gave (`FSEventsGetCurrentEventId`).
    func currentEventID() -> UInt64
    /// The UUID of the device's event history, nil when it keeps none.
    func historyUUID(device: dev_t) -> String?
}

/// The context a real stream's callback gets.
private nonisolated final class FSEventsBox: @unchecked Sendable {
    let deliver: @Sendable ([RawFolderEvent]) -> Void
    /// Set when the stream is stopped: a batch already queued is not delivered.
    let stopped = Atomic<Bool>(false)

    init(deliver: @escaping @Sendable ([RawFolderEvent]) -> Void) {
        self.deliver = deliver
    }
}

/// FSEvents, one device stream per listed volume. It refuses any other volume: the stream is
/// made only when `statfs` of the mount gives msdos or exfat and `stat` gives the device asked
/// for, so no test can stream the startup volume.
nonisolated final class FSEventsFolderEventSource: FolderEventSource {
    private let counter = Atomic<Int>(0)

    init() {}

    func start(
        device: dev_t, mount: String, since: UInt64, latency: Double, queue: DispatchQueue,
        deliver: @escaping @Sendable ([RawFolderEvent]) -> Void
    ) -> FolderEventStreamToken? {
        guard Self.isListedVolume(mount: mount, device: device) else {
            Log.settings.info("Feed refused a volume that is not FAT or exFAT on its device")
            return nil
        }
        let box = Unmanaged.passRetained(FSEventsBox(deliver: deliver))
        var context = FSEventStreamContext(version: 0, info: box.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        // No NoDefer and no IgnoreSelf: the app's own renames must come back, since a window
        // does not hold the folders it lists.
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagUseExtendedData)
        guard
            let stream = FSEventStreamCreateRelativeToDevice(
                nil, feedStreamCallback, &context, device, [""] as CFArray, since, latency, flags)
        else {
            box.release()
            return nil
        }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            box.release()
            return nil
        }
        let token = FolderEventStreamToken(device: device, mount: mount, id: counter.add(1, ordering: .relaxed).newValue)
        token.stream = stream
        token.box = box
        return token
    }

    func stop(_ token: FolderEventStreamToken) {
        guard let stream = token.stream, let box = token.box else { return }
        token.stream = nil
        token.box = nil
        box.takeUnretainedValue().stopped.store(true, ordering: .relaxed)
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        box.release()
    }

    /// `FSEventStreamFlushSync`: the events that occurred and were not yet delivered are, on the
    /// stream's queue, before it returns. Called on main, as `stop` is: never during it.
    func flush(_ token: FolderEventStreamToken) {
        guard let stream = token.stream else { return }
        FSEventStreamFlushSync(stream)
    }

    func currentEventID() -> UInt64 { FSEventsGetCurrentEventId() }

    func historyUUID(device: dev_t) -> String? {
        guard let uuid = FSEventsCopyUUIDForDevice(device) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// `statfs(mount)` names msdos or exfat, and `stat(mount)` is on `device`.
    static func isListedVolume(mount: String, device: dev_t) -> Bool {
        var volume = statfs()
        var info = stat()
        guard statfs(mount, &volume) == 0, stat(mount, &info) == 0, info.st_dev == device else { return false }
        let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "msdos" || type == "exfat"
    }

    /// The raw events of one callback: the path as the CFString's own UTF-8 (never
    /// `CFStringGetFileSystemRepresentation`, which decomposes), and the inode.
    static func events(count: Int, paths: UnsafeMutableRawPointer, flags: UnsafePointer<UInt32>, ids: UnsafePointer<UInt64>)
        -> [RawFolderEvent]
    {
        let array = unsafeBitCast(paths, to: CFArray.self)
        var events: [RawFolderEvent] = []
        events.reserveCapacity(count)
        for index in 0..<count {
            let item = unsafeBitCast(CFArrayGetValueAtIndex(array, index), to: CFTypeRef.self)
            var path = ""
            var fileID: UInt64 = 0
            if CFGetTypeID(item) == CFDictionaryGetTypeID(), let entry = item as? [String: Any] {
                path = (entry[kFSEventStreamEventExtendedDataPathKey as String] as? String) ?? ""
                fileID = (entry[kFSEventStreamEventExtendedFileIDKey as String] as? NSNumber)?.uint64Value ?? 0
            } else if CFGetTypeID(item) == CFStringGetTypeID() {
                path = (item as? String) ?? ""
            }
            events.append(RawFolderEvent(id: ids[index], path: path, flags: flags[index], fileID: fileID))
        }
        return events
    }
}

private nonisolated func feedStreamCallback(
    _ stream: ConstFSEventStreamRef, _ info: UnsafeMutableRawPointer?, _ count: Int,
    _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>,
    _ ids: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    let box = Unmanaged<FSEventsBox>.fromOpaque(info).takeUnretainedValue()
    if box.stopped.load(ordering: .relaxed) { return }
    box.deliver(FSEventsFolderEventSource.events(count: count, paths: paths, flags: flags, ids: ids))
}
