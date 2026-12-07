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
/// A network share's kqueue tells only what this Mac does, and a folder renamed or deleted from
/// another computer keeps naming its last place. It is followed only where a rename made here
/// takes it, and only where `lstat` gives its device, inode and birth time: a folder above
/// renamed remotely is not followed (its rows stay where they are, never given to another).
final class FolderAncestry {
    typealias Move = (old: FolderIdentity, new: FolderIdentity)

    /// A folder held, and its last place (absolute; for a folder above, its key too).
    final class Held {
        let descriptor: Int32
        fileprivate(set) var path: String
        fileprivate(set) var key = ""
        fileprivate(set) var isGone = false

        fileprivate init?(_ path: String, on queue: Int32) {
            descriptor = open(path, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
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
    }

    /// The shown folder's.
    private(set) var shown: Held?
    /// On a volume keyed by path, the folders above it, nearest first.
    private(set) var above: [Held] = []
    private let queue = kqueue()
    private var source: DispatchSourceRead?

    /// `onNote` takes a look, once the kqueue has something to tell.
    init(onNote: @escaping @MainActor () -> Void) {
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
        if keeping, let shown { shown.path = path } else { shown = Held(path, on: queue) }
    }

    /// Holds the folders above `folder` as they are now, on a volume keyed by path: one held
    /// already and there now is kept (with what its kqueue told), the others are opened.
    func holdAbove(_ folder: FolderIdentity) {
        let held = above.map { ($0, place(of: $0)) }
        above = []
        var current = folder.key.path
        while !folder.supportsPersistentIDs, let key = FolderPath.parent(of: current) {
            let path = folder.absolutePath(forRelative: key)
            if let kept = held.first(where: { $0.1?.utf8.elementsEqual(path.utf8) == true })?.0 ?? Held(path, on: queue) {
                kept.path = path
                kept.key = key
                above.append(kept)
            }
            current = key
        }
    }

    func letGo() {
        shown = nil
        above = []
    }

    /// Takes all the kqueue told since it was last read: each held folder told deleted, other
    /// than by a rename to another spelling of its own name, is gone.
    func read() {
        var events: [kevent] = Array(repeating: kevent(), count: above.count + 1)
        var now = timespec()
        let count = queue < 0 ? 0 : Int(kevent(queue, nil, 0, &events, Int32(events.count), &now))
        for event in events.prefix(max(count, 0)) where event.fflags & UInt32(NOTE_DELETE | NOTE_REVOKE) != 0 {
            guard let held = ([shown].compactMap { $0 } + above).first(where: { $0.descriptor == Int32(event.ident) }) else {
                continue
            }
            held.isGone =
                event.fflags & UInt32(NOTE_RENAME | NOTE_REVOKE) != UInt32(NOTE_RENAME)
                || place(of: held).map { $0.lowercased() != held.path.lowercased() } ?? true
            #if DEBUG
                if !seesDeletionsForTesting { held.isGone = false }
            #endif
        }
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

    /// Where each folder held above `folder` is now, by key, from the key it was held at: the
    /// same key when it stayed.
    func placesAbove(of folder: FolderIdentity) -> [Move] {
        func identity(_ key: String) -> FolderIdentity {
            FolderIdentity(
                key: FolderKey(volume: folder.key.volume, path: key),
                url: URL(fileURLWithPath: folder.absolutePath(forRelative: key), isDirectory: true), inode: 0,
                volumeRootPath: folder.volumeRootPath, supportsPersistentIDs: false)
        }
        return above.compactMap { held in
            guard let place = place(of: held), let key = folder.relativePath(ofAbsolute: place), !key.isEmpty else {
                return nil
            }
            return (identity(held.key), identity(key))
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
        /// `onDescriptorPathReadForTesting` runs once it has said it.
        var stampsForTesting: ((Stamp) -> Stamp)?
        var deletedFolderStampForTesting: Stamp?
        var seesDeletionsForTesting = true
        var descriptorPathForTesting: ((String?) -> String?)?
        var onDescriptorPathReadForTesting: ((String) -> Void)?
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
