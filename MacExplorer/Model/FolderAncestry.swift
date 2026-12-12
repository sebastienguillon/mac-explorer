import Darwin
import Foundation

/// What a window holds on the folder it shows and, on a volume keyed by path (FAT, exFAT,
/// network shares), on every folder above it up to the volume's root (excluded): an event-only
/// descriptor on each (`O_EVTONLY`: it follows its folder through renames and moves, and never
/// keeps a volume from being ejected), all on one kqueue that tells when one of them is renamed,
/// deleted or its volume revoked. The kqueue is read at every look the window takes, and asks for
/// a look as soon as it has something to tell, so a rename made just as the window starts watching
/// its folder at a new place is seen too [fatfix round 3, `parentcase.sh fat`].
///
/// Why the folders above: there choices are stored under the folder's path, and a folder above
/// that moved took the shown one along. Told only the window's own move, the store left the
/// choices of that folder and of its other subfolders at the old paths, for folders made there
/// later [fatfix round 1, `parentmove.sh`, `parentundo.sh`]. So each held folder's place is told
/// with the shown folder's (`FolderAncestry.gathered`), and the store moves what each one holds.
/// A folder is where its descriptor says (or, when it says nothing, at its last place) only if
/// `lstat` there gives what `fstat` gives for the descriptor (`place`): its identity is the
/// descriptor's, never a stamp found elsewhere. FAT gives a deleted folder's inode to the next
/// folder made and keeps birth times in 2 s steps, and a creation date can be set or copied: a
/// new folder could carry a deleted one's whole stamp, and inherit its choices [fatfix round 2,
/// `falsematch.sh`; round 3, `setbirth.sh`].
///
/// A held folder is gone once its kqueue tells NOTE_DELETE (removed, or replaced by a folder
/// renamed over it) or NOTE_REVOKE: on FAT the descriptor of a deleted folder still answers
/// `fstat` with its stamp, and `F_GETPATH` with its last place, where the next folder made may
/// stand with that stamp [measured, fatfix round 2, `spike/kq.out`]. A rename to another
/// spelling of its own name (case or Unicode normalisation, which the volume ignores) is told
/// NOTE_DELETE too, with NOTE_RENAME [`spike/kqname.out`]: then the folder is gone unless its
/// place is its last place, spelled otherwise (a rename and a deletion leave none there).
/// NOTE_LINK (a subfolder made or removed in it) is not asked for: read with a respelling, it
/// made the respelling look like a deletion [fatfix round 3, `caselink.sh`].
///
/// On a FAT or exFAT volume (`FolderIdentity.keyedByListing`) a row is kept for the folder it
/// was made for, and to the user a folder made where one was deleted, or put back from a Trash,
/// is that folder again. So a held folder seen gone is told to the store (`takeGone`,
/// `FolderSettingsStore.foldersGone`), which gives its rows by path again. Seen gone is
/// stricter than gone: the kqueue told NOTE_DELETE without NOTE_RENAME and without NOTE_REVOKE
/// (`wasDeleted`), or the window found the folder in a Trash. A respelling is told NOTE_DELETE
/// with NOTE_RENAME, in two deliveries now and then: the reader got NOTE_DELETE alone first for
/// 37 of 140,000 respellings on FAT16, FAT32 and exFAT, and NOTE_RENAME 0.6 to 102 µs later
/// [measured: known/design-final, `kqgap.sh`]. So a deletion told alone is read once more,
/// within 2 ms, before it is believed: a real deletion is never followed by a rename. A held
/// folder is never let go of away from its place with its leaving untold (`release`, rule
/// B15m): its note can come after the window has moved on.
///
/// There a key is spelled as the folders' listings spell it (`FolderSpelling`), while the
/// kernel (`realpath`, `F_GETPATH`) spells a folder as the mount session's first lookup did.
/// So where a folder above is now is spelled the same way before it is compared with the key it
/// was held at (`placed`): spelled as its descriptor says, a folder that had not moved was told
/// moved to the kernel's spelling, and its rows went there. And a folder above is recognised by
/// its stamp, never by what its descriptor says of its path (`holdAbove`). A note read means a
/// folder held was renamed, deleted or revoked: a name remembered for a key may be an old one,
/// so any note empties that table.
///
/// A network share's kqueue tells only what this Mac does, and a folder renamed or deleted from
/// another computer keeps naming its last place. It is followed only where a rename made here
/// takes it, and only where `lstat` gives its device, inode and birth time: a folder above
/// renamed remotely is not followed (its rows stay where they are, never given to another).
final class FolderAncestry {
    typealias Move = (old: FolderIdentity, new: FolderIdentity)

    /// A folder held, and its last place (absolute; for a folder above, its key too).
    final class Held {
        let descriptor: Int32
        /// The folder's inode, as `fstat` gave it when the folder was opened (0 when it gave
        /// none): on a FAT or exFAT volume, what the rows made for it are marked with
        /// (`FolderIdentity.madeFor`).
        let inode: UInt64
        /// The folder's birth, as that `fstat` gave it (nil when it gave none): what the rows made
        /// for it carry with the mark (`FolderIdentity.birth`).
        let birth: Double?
        /// The Mac's UTC offset when `birth` was read (`FolderIdentity.birthOffset`).
        let birthOffset: Int
        fileprivate(set) var path: String
        fileprivate(set) var key = ""
        fileprivate(set) var isGone = false
        /// Its kqueue told NOTE_DELETE alone: it was removed, where `isGone` is also true for
        /// a folder renamed away and then lost, and for one whose volume was revoked.
        fileprivate(set) var wasDeleted = false
        /// The store was told that it is gone (`takeGone`): it is told once.
        fileprivate(set) var toldGone = false
        /// Its kqueue told NOTE_REVOKE: its volume was taken away, its folders as they were.
        fileprivate(set) var wasRevoked = false
        /// The store was told that it left the key it was held at (`departure`), since it was
        /// last held at a place.
        fileprivate(set) var toldLeft = false
        /// Held on a FAT or exFAT volume, its key spelled by the listings: let go of away from its
        /// place, it is told the store (rule B15m, `release`). With the key's volume and the
        /// volume's mount point, which the window may have left by then.
        fileprivate(set) var isListed = false
        fileprivate(set) var volume = ""
        fileprivate(set) var mount = ""
        /// When the folder was last seen at its place, in seconds since 1970: when it was opened
        /// or held again there, and at each read of the kqueue that told nothing of it before
        /// one told something. It left its place after that time, if it did.
        fileprivate(set) var seenThereAt = Date().timeIntervalSince1970
        /// When the last read of the kqueue that told something of it was taken, in seconds
        /// since 1970; nil when none did since it was held at its place. The kqueue wakes the
        /// window at once, so a folder that left was gone shortly before that time. With
        /// `seenThereAt` it bounds when it left (`FolderSpelling.isNameLeftToAnother`, rule B15).
        fileprivate(set) var toldAt: Double?
        /// On a FAT or exFAT volume, what the listing pass that spelled its name at the window's
        /// last look told of it: listed alike or not, and when (rule B15h). Taken from the
        /// identity the look found (`FolderIdentity.looks`), so it costs no listing pass. Never
        /// replaced by what an older pass told (rule B15k: a window holds its folders again
        /// through an identity found earlier when another window sees a move). Nil when no pass
        /// told it, and off listed volumes.
        fileprivate(set) var look: FolderSpelling.Look?

        /// Held again at its place, seen there now.
        fileprivate func seenThere(at path: String) {
            self.path = path
            seenThereAt = Date().timeIntervalSince1970
            toldAt = nil
            toldLeft = false
        }

        /// Held at `key` on a FAT or exFAT volume (`folder`'s), as `folder`'s look found it.
        fileprivate func listed(at key: String, by folder: FolderIdentity) {
            self.key = key
            isListed = true
            volume = folder.key.volume
            mount = folder.volumeRootPath
            look = FolderAncestry.latest(look, folder.looks.of(key))
        }

        /// What a window tells the store of this folder leaving `key`: its inode, when it was
        /// last seen there, when the note that told it left was read, what its last look told,
        /// and whether it was deleted (`deleted`, else as its kqueue told: `wasDeleted`, not
        /// when it was found in a Trash). It is told once: let go of after this, it is not told
        /// again (`release`), unless it is held at a place again.
        func departure(from key: FolderKey, mount: String, deleted: Bool? = nil) -> FolderSettingsStore.Departure {
            toldLeft = true
            return FolderSettingsStore.Departure(
                key: key, inode: inode, mount: mount, seenThereAt: seenThereAt, toldAt: toldAt, look: look,
                deleted: deleted ?? wasDeleted, birth: birth, offset: birthOffset)
        }

        fileprivate init?(_ path: String, on queue: Int32) {
            descriptor = open(path, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
            var info = stat()
            let read = fstat(descriptor, &info) == 0
            inode = read ? UInt64(info.st_ino) : 0
            birth = read ? FolderIdentity.birth(info, at: path) : nil
            birthOffset = FolderIdentity.utcOffsetNow()
            self.path = path
            var change = kevent(
                ident: UInt(descriptor), filter: Int16(EVFILT_VNODE), flags: UInt16(EV_ADD | EV_CLEAR),
                fflags: UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE), data: 0, udata: nil)
            if queue >= 0 { _ = kevent(queue, &change, 1, nil, 0, nil) }
        }

        deinit { close(descriptor) }
    }

    nonisolated struct Stamp: Hashable, Sendable {
        let device: Int64
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int

        /// The birth time in seconds since 1970, as a row's `made_for_birth` keeps it.
        var birth: Double { Double(birthSeconds) + Double(birthNanoseconds) / 1_000_000_000 }
    }

    /// The shown folder's.
    private(set) var shown: Held?
    /// On a volume keyed by path, the folders above it, nearest first.
    private(set) var above: [Held] = []
    /// The folders held are on a FAT or exFAT volume: the `keyedByListing` of the folder
    /// `holdAbove` was last given (the window's own). Only there does `read` wait for the second
    /// half of a respelling and empty the spelling table.
    private(set) var isOnListedVolume = false
    /// Folders let go of away from their places, their leaving untold (`release`).
    private var leaving: [Held] = []
    private let queue = kqueue()
    private var source: DispatchSourceRead?
    private let onNote: @MainActor () -> Void

    /// `onNote` takes a look, once the kqueue has something to tell.
    init(onNote: @escaping @MainActor () -> Void) {
        self.onNote = onNote
        guard queue >= 0 else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: queue, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.read()
                onNote()
            }
        }
        source.setCancelHandler { [queue] in close(queue) }
        source.resume()
        self.source = source
    }

    isolated deinit { source?.cancel() }

    /// Holds the folder at `path` as the shown one, or keeps the one held, followed to `path`.
    func holdShown(_ path: String, keeping: Bool) {
        if keeping, let shown { return shown.seenThere(at: path) }
        let before = shown
        shown = Held(path, on: queue)
        release([before].compactMap { $0 })
    }

    /// Holds the folders above `folder` as they are now, on a volume keyed by path: one held
    /// already and there now is kept (with what its kqueue told), the others are opened.
    ///
    /// `folder` is the shown one, as the window's look found it: on a FAT or exFAT volume each
    /// folder held, the shown one too when it is held at `folder`'s path, takes what that look's
    /// listing pass told of it (`Held.look`).
    func holdAbove(_ folder: FolderIdentity) {
        isOnListedVolume = folder.keyedByListing && !folder.supportsPersistentIDs
        if folder.keyedByListing {
            if let shown, shown.path.utf8.elementsEqual(folder.path.utf8) { shown.listed(at: folder.key.path, by: folder) }
            return holdAboveListed(folder)
        }
        let before = above
        defer { release(before.filter { held in !above.contains { $0 === held } }) }
        let held = above.map { ($0, place(of: $0)) }
        above = []
        var current = folder.key.path
        while !folder.supportsPersistentIDs, let key = FolderPath.parent(of: current) {
            let path = folder.absolutePath(forRelative: key)
            if let kept = held.first(where: { $0.1?.utf8.elementsEqual(path.utf8) == true })?.0 ?? Held(path, on: queue) {
                kept.seenThere(at: path)
                kept.key = key
                above.append(kept)
            }
            current = key
        }
    }

    /// `holdAbove` on a FAT or exFAT volume. A folder held already is the one above when it is
    /// not gone and `lstat` of the place gives the stamp `fstat` gives for its descriptor,
    /// whatever its descriptor says of its path: the kernel's spelling there is not the key's,
    /// and changes within a mount session. Compared with the key's by bytes, a folder held was
    /// let go and opened again at each look, with whatever its kqueue had yet to tell.
    ///
    /// Two paths are walked up in step. The key's (the listings' spelling) gives each folder's
    /// key. The path as `realpath` gave it (`foundPath`, when it differs) gives the place the
    /// folder is opened at and held under, so that `read` goes on comparing what the
    /// descriptor says with a path of the kernel's own spelling. One `fstat` for each folder
    /// held and one `lstat` for each folder above: no `F_GETPATH`, no listing.
    private func holdAboveListed(_ folder: FolderIdentity) {
        let before = above
        defer { release(before.filter { held in !above.contains { $0 === held } }) }
        let held = above.compactMap { held in held.isGone ? nil : stamp(of: held).map { (held, $0) } }
        above = []
        var currentKey = folder.key.path
        var currentFound = folder.foundPath ?? folder.key.path
        while !folder.supportsPersistentIDs, let key = FolderPath.parent(of: currentKey),
            let found = FolderPath.parent(of: currentFound)
        {
            let path = folder.absolutePath(forRelative: found)
            let there = stamp(at: path)
            if let kept = held.first(where: { $0.1 == there })?.0 ?? Held(path, on: queue) {
                kept.seenThere(at: path)
                kept.listed(at: key, by: folder)
                above.append(kept)
            }
            currentKey = key
            currentFound = found
        }
    }

    /// The later of two looks (rule B15k): what a held folder's last look saw is not replaced
    /// by what an older look saw. Nil, a look no pass told, replaces it.
    static func latest(_ held: FolderSpelling.Look?, _ given: FolderSpelling.Look?) -> FolderSpelling.Look? {
        guard let held, let given, given.at < held.at else { return given }
        return held
    }

    func letGo() {
        let before = [shown].compactMap { $0 } + above
        shown = nil
        above = []
        release(before)
        isOnListedVolume = false
    }

    /// Lets go of `dropped`. On a FAT or exFAT volume a folder held is never let go of with its
    /// leaving untold (rule B15m): one that is not at its place, whose leaving no window told
    /// the store, is kept for `takeLeaving`. A window that shows a subfolder of one of two
    /// folders listed alike, deleted with it, read the subfolder's note, found the other one's
    /// subfolder at the path and held the folders above that: the deleted folder's note had
    /// not come yet, and its leaving was never told [re3-sticks F1, real exFAT, 6 of 6]. The
    /// kqueue is read first, for what it has to tell of such a folder (deleted, revoked); when
    /// that read told something of a folder still held, a look is asked for, since the kqueue
    /// will not wake the window for it again.
    private func release(_ dropped: [Held]) {
        let untold = dropped.filter { !$0.toldLeft && !$0.toldGone && !$0.wasRevoked && Self.isTellable($0) }
        guard untold.contains(where: { !holds($0, at: $0.path) }) else { return }
        if read(also: untold) { Task { [weak self] in self?.onNote() } }
        for held in untold where !held.wasRevoked && !held.toldGone && !holds(held, at: held.path) {
            if !leaving.contains(where: { $0 === held }) { leaving.append(held) }
        }
    }

    /// A folder held on a FAT or exFAT volume below its root, with an inode: a row can be named
    /// by it.
    private static func isTellable(_ held: Held) -> Bool {
        held.isListed && !held.key.isEmpty && held.inode != 0
    }

    /// The folders let go of away from their places with their leaving untold (`release`), each
    /// once, as the store takes them: those their kqueue told deleted as seen gone
    /// (`FolderSettingsStore.foldersGone`), the others as having left by a way not seen
    /// (`foldersLeft`). Those nowhere their descriptor proves are taken for deleted then (rule
    /// B15i): a loss at most, a folder put back from a Trash no window saw.
    func takeLeaving() -> (gone: [FolderSettingsStore.Departure], left: [FolderSettingsStore.Departure]) {
        var gone: [FolderSettingsStore.Departure] = []
        var left: [FolderSettingsStore.Departure] = []
        for held in leaving where !held.toldLeft && !held.toldGone {
            let key = FolderKey(volume: held.volume, path: held.key)
            if held.wasDeleted {
                held.toldGone = true
                gone.append(held.departure(from: key, mount: held.mount))
            } else {
                left.append(held.departure(from: key, mount: held.mount, deleted: place(of: held) == nil))
            }
        }
        leaving = []
        return (gone, left)
    }

    /// Takes all the kqueue told since it was last read: each held folder told deleted, other
    /// than by a rename to another spelling of its own name, is gone, and one told deleted and
    /// nothing else was deleted (`Held.wasDeleted`).
    ///
    /// On a FAT or exFAT volume (`isOnListedVolume`) a deletion told alone may be the first half
    /// of a respelling: the kqueue is then read once more, within 2 ms, and what comes is taken
    /// with it. That wait is spent once for each look that saw a real deletion. And any note
    /// read empties the table of the names remembered for keys (`FolderSpelling.forgetAll`).
    /// Neither is done on other volumes, as before the listed spelling: on APFS and HFS+ the
    /// second reading waited on the main thread at every deletion seen, for nothing [APFS check
    /// F2], and no name is remembered for their keys.
    ///
    /// `extra`: folders being let go of (`release`), read with those held. True when the kqueue
    /// told something of a folder held.
    @discardableResult
    func read(also extra: [Held] = []) -> Bool {
        let current = [shown].compactMap { $0 } + above
        let holding = current + extra
        let isListed = isOnListedVolume || extra.contains { $0.isListed }
        var told: [Int32: UInt32] = [:]
        var readAny = false
        func take(within wait: timespec) {
            for note in notes(within: wait, room: holding.count) {
                told[note.descriptor, default: 0] |= note.flags
                readAny = true
            }
        }
        take(within: timespec())
        if isListed, holding.contains(where: { told[$0.descriptor].map(Self.isDeletionAlone) == true }) {
            #if DEBUG
                secondReadsForTesting += 1
            #endif
            take(within: timespec(tv_sec: 0, tv_nsec: 2_000_000))
        }
        if readAny, isListed {
            #if DEBUG
                spellingsForgottenForTesting += 1
            #endif
            FolderSpelling.forgetAll()
        }
        let now = Date().timeIntervalSince1970
        for held in holding {
            if told[held.descriptor] != nil {
                held.toldAt = now
            } else if held.toldAt == nil {
                held.seenThereAt = now
            }
            guard let flags = told[held.descriptor], flags & UInt32(NOTE_DELETE | NOTE_REVOKE) != 0 else { continue }
            held.isGone =
                flags & UInt32(NOTE_RENAME | NOTE_REVOKE) != UInt32(NOTE_RENAME)
                || place(of: held).map { $0.lowercased() != held.path.lowercased() } ?? true
            if Self.isDeletionAlone(flags) { held.wasDeleted = true }
            if flags & UInt32(NOTE_REVOKE) != 0 { held.wasRevoked = true }
            #if DEBUG
                if !seesDeletionsForTesting {
                    held.isGone = false
                    held.wasDeleted = false
                }
            #endif
        }
        return current.contains { told[$0.descriptor] != nil }
    }

    /// NOTE_DELETE without NOTE_RENAME (a respelling, or a rename before the deletion) and
    /// without NOTE_REVOKE (the volume taken away, its folders as they were).
    private static func isDeletionAlone(_ flags: UInt32) -> Bool {
        flags & UInt32(NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE) == UInt32(NOTE_DELETE)
    }

    /// One reading of the kqueue: what it has to tell now, or what comes within `wait`, with
    /// room for a note of each of `room` folders.
    private func notes(within wait: timespec, room: Int) -> [(descriptor: Int32, flags: UInt32)] {
        #if DEBUG
            if let deliveries = deliveriesForTesting {
                deliveriesForTesting = Array(deliveries.dropFirst())
                return deliveries.first ?? []
            }
        #endif
        guard queue >= 0 else { return [] }
        var events: [kevent] = Array(repeating: kevent(), count: max(room, 1))
        var wait = wait
        let count = Int(kevent(queue, nil, 0, &events, Int32(events.count), &wait))
        return events.prefix(max(count, 0)).map { (Int32($0.ident), $0.fflags) }
    }

    /// The held folders seen gone and not yet told, for `FolderSettingsStore.foldersGone`: those
    /// their kqueue told deleted (`Held.wasDeleted`), and those the window found in a Trash
    /// (`trashed`). Each is given by the key it was held at (`shownKey` for the shown one) and
    /// its inode, with its folder as the window held it (`Held`): when it was last seen there,
    /// when the note that told it left was read, what its last look told, and whether it was
    /// deleted rather than put in a Trash. Each is told once. One held at the volume's root (the
    /// empty key), or whose inode could not be read, is not told: no row is named so.
    func takeGone(shownKey: String, trashed: [Held]) -> [(path: String, inode: UInt64, held: Held)] {
        var gone: [(path: String, inode: UInt64, held: Held)] = []
        for (held, key) in [shown].compactMap({ $0 }).map({ ($0, shownKey) }) + above.map({ ($0, $0.key) }) {
            guard !held.toldGone, held.wasDeleted || trashed.contains(where: { $0 === held }) else { continue }
            held.toldGone = true
            if !key.isEmpty, held.inode != 0 { gone.append((key, held.inode, held)) }
        }
        return gone
    }

    /// Where `held`'s folder is now: where its descriptor says, or else its last place, when it is
    /// there (`holds`); nil when it is gone or nowhere to be found so.
    func place(of held: Held?) -> String? {
        guard let held else { return nil }
        return [descriptorPath(of: held), held.path].lazy.compactMap { $0 }.first { self.holds(held, at: $0) }
    }

    /// `held`'s folder is at `path`: its kqueue has not told it gone, and `lstat` there gives the
    /// device, inode and birth time `fstat` gives for its descriptor.
    func holds(_ held: Held?, at path: String) -> Bool {
        guard let held, !held.isGone, let stamp = stamp(of: held) else { return false }
        return self.stamp(at: path) == stamp
    }

    /// Where each folder held above `folder` is now, by key, from the key it was held at (the
    /// same key when it stayed), each with the folder held. On a FAT or exFAT volume the key of
    /// the place is spelled as the listings spell it (`FolderSpelling.keyPath`), as the key the
    /// folder was held at is: the place itself is in the kernel's spelling.
    func placed(above folder: FolderIdentity) -> [(held: Held, move: Move)] {
        func identity(_ key: String) -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: folder.key.volume, path: key),
                url: URL(fileURLWithPath: folder.absolutePath(forRelative: key), isDirectory: true), inode: 0,
                volumeRootPath: folder.volumeRootPath, supportsPersistentIDs: false)
        }
        return above.compactMap { held in
            guard let place = place(of: held), var key = folder.relativePath(ofAbsolute: place), !key.isEmpty else {
                return nil
            }
            if folder.keyedByListing { key = FolderSpelling.keyPath(ofRelative: key, belowMount: folder.volumeRootPath) }
            return (held, (identity(held.key), identity(key)))
        }
    }

    /// What `held`'s descriptor says of where its folder is (`F_GETPATH`), unchecked.
    func descriptorPath(of held: Held?) -> String? {
        guard let held else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var path =
            fcntl(held.descriptor, F_GETPATH, &buffer) != -1 ? buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } : nil
        #if DEBUG
            if let model = descriptorPathForTesting { path = model(path) }
            if let path { onDescriptorPathReadForTesting?(path) }
        #endif
        return path
    }

    /// What stands at `path`, as this window reads it (`stamp(at:)`).
    func stamp(at path: String) -> Stamp? {
        let stamp = Self.stamp(at: path)
        #if DEBUG
            if let model = stampsForTesting { return stamp.map(model) }
        #endif
        return stamp
    }

    private func stamp(of held: Held) -> Stamp? {
        var info = stat()
        let stamp = fstat(held.descriptor, &info) == 0 ? Stamp(info) : nil
        #if DEBUG
            if let model = stampsForTesting { return stamp.map(model) ?? deletedFolderStampForTesting }
        #endif
        return stamp
    }

    #if DEBUG
        /// Tests: the volume as a test models it. Every stamp read goes through `stampsForTesting`
        /// (FAT gives a folder made after one deleted that one's inode, and within its 2 s step its
        /// birth time); a descriptor `fstat` no longer answers for (its folder deleted) answers
        /// `deletedFolderStampForTesting`, as FAT's does; `seesDeletionsForTesting` false hides the
        /// kqueue's word (a folder deleted from another computer); `descriptorPathForTesting`
        /// stands for what `F_GETPATH` says (nil: a volume whose descriptors cannot tell), and
        /// `onDescriptorPathReadForTesting` runs once it has said it. `deliveriesForTesting`,
        /// when set, stands for the kqueue: each reading of it in `read` takes the next element
        /// (nothing once they are used up) and the kqueue itself is left unread.
        var stampsForTesting: ((Stamp) -> Stamp)?
        var deletedFolderStampForTesting: Stamp?
        var seesDeletionsForTesting = true
        var descriptorPathForTesting: ((String?) -> String?)?
        var onDescriptorPathReadForTesting: ((String) -> Void)?
        var deliveriesForTesting: [[(descriptor: Int32, flags: UInt32)]]?
        /// Tests: the second readings of the kqueue `read` made (a deletion told alone), and the
        /// times it emptied the spelling table, since this object was made.
        private(set) var secondReadsForTesting = 0
        private(set) var spellingsForgottenForTesting = 0
    #endif

    /// The moves the windows on a volume saw at one time, to be told together: each window's own
    /// folder (to its own place when it stayed: it then keeps its rows when a folder above it moves
    /// away around it), then each folder above them, once. A folder above that a window's own
    /// folder places elsewhere, or that two windows place in two places (one of them held another
    /// folder there), is left to the windows' own: what is not proven is not moved.
    static func gathered(own: [Move], above: [Move]) -> [Move] {
        let shown = Set(own.map(\.old.key))
        var places: [FolderKey: Set<FolderKey>] = [:]
        for move in above where !shown.contains(move.old.key) {
            places[move.old.key, default: []].insert(move.new.key)
        }
        var told: Set<FolderKey> = []
        var moves = own
        for move in above where places[move.old.key]?.count == 1 && told.insert(move.old.key).inserted {
            moves.append(move)
        }
        return moves
    }

    /// The folder at `path` itself (a link there is not followed), when it is a folder.
    nonisolated static func stamp(at path: String) -> Stamp? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return Stamp(info)
    }
}

extension FolderAncestry.Stamp {
    /// What `stat`, `lstat` or `fstat` gave.
    nonisolated init(_ info: stat) {
        self.init(
            device: Int64(info.st_dev), inode: UInt64(info.st_ino), birthSeconds: Int(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int(info.st_birthtimespec.tv_nsec))
    }
}
