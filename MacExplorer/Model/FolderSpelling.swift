import Darwin
import Foundation
import Synchronization

/// How a folder's key is spelled on a FAT or exFAT volume: each name below the mount point as
/// its parent's listing spells it.
///
/// Why not the path the kernel gives: on these volumes `realpath` and `F_GETPATH` spell a folder
/// as the first lookup of the mount session spelled it, in any case and normalisation, and that
/// lookup is often another process's. One folder got up to four spellings, the kernel forgot one
/// in the middle of a session, and choices stored under one were not found under the next
/// [measured: known/names, `m2.py`, `casekey.sh`, `applynfc4.sh`]. The parent's listing gave one
/// spelling per folder in every history and every session [`listkey.py`].
///
/// The entry is chosen by inode, never by comparing names: no folding matches what these volumes
/// take for one name (on FAT "фото" and "ФОТО" are two folders), and where two entries stand for
/// one name the inode names the right one [`cmp.py`, `foreign.py`]. A listed name is used only
/// if it opens this very folder; otherwise, and whenever the listing does not name the folder
/// exactly once, the folder keeps the bytes given, as before. The listed bytes are not standard
/// decomposed form: they go to the key unchanged.
///
/// A listing pass reads the whole parent (about 60 ms over 50,000 entries on FAT32), so what a
/// pass found is remembered, in memory only, for one folder in one parent on one device, and
/// for the spelling it was given under: when the kernel spells the folder otherwise, it is
/// listed again. The table is emptied (`forgetAll`) at any kqueue note read by a window on a
/// listed volume, at any mount or unmount, and when it holds 4,096 names. Until then a name can
/// be stale, only one way: a folder respelled by another process into the very spelling given
/// keeps its old key. That loses its choices; it never gives it another folder's, since a
/// remembered name is used only while the path given leads to the same inode in the same parent.
///
/// The same listings tell whether two folders are listed alike (`isListedAlike`): a question
/// of its own, which shares nothing with the names remembered here. A pass also notes whether
/// the folder's name is carried by another folder entry, and when it began (`Look`): a window
/// keeps that on each folder it holds, for rule B15h, at no cost of its own.
///
/// Safe on any thread. The lock is never held during a pass: two threads missing the same name
/// each make their own.
nonisolated enum FolderSpelling {
    /// One folder in its parent, on one mounted volume.
    private struct Entry: Hashable, Sendable {
        let device: Int32
        let parent: UInt64
        let child: UInt64
    }

    /// What a pass found: the name listed (nil: the folder keeps the bytes given), the bytes it
    /// was given under, and what it told of the name (nil: nothing, see `listedName`).
    private struct Value: Sendable {
        let asGiven: [UInt8]
        let listed: [UInt8]?
        let look: Look?
    }

    /// What the listing pass that spelled a folder's name told of it (rule B15h): whether a name
    /// its parent lists for it is carried by another folder entry too (listed alike), and when
    /// the pass began, in seconds since 1970. A window keeps the latest it was given on each
    /// folder it holds (`FolderAncestry.Held.look`). When a folder leaves its key and another
    /// folder entry then carries the name, the two shared the key if this one was listed alike
    /// at that pass. If it was not, they never shared it (rule B15n): the other came under the
    /// name by a rename since (a swap, a rotation, a folder replaced by a copy), or was made
    /// after this one left. A second folder listed alike cannot be made after the pass: on exFAT
    /// none could be made once the name was looked up in the mount session (the pass looks it up
    /// first), and on FAT one can be, but the listed name opens the first only, so the second
    /// keeps the bytes given as its key [measured: fix4, `mxspike-b15n.py`, exFAT, FAT32, FAT16].
    ///
    /// The time is the pass's own, not the look's: a look that found the name in the table made
    /// no pass.
    nonisolated struct Look: Sendable {
        let listedAlike: Bool
        let at: Double
    }

    /// The looks of the names of a key's path, the outermost first (`FolderIdentity.looks`).
    /// Not part of what a folder is: two finds of one folder are equal whatever their passes
    /// told, and when.
    nonisolated struct Looks: Hashable, Sendable {
        fileprivate(set) var levels: [Look?] = []

        /// The look of the folder at `key`, a path at or above the one these looks were taken
        /// for: the level of its last name. Nil when no pass told it.
        func of(_ key: String) -> Look? {
            let level = key.utf8.split(separator: UInt8(ascii: "/")).count - 1
            return levels.indices.contains(level) ? levels[level] : nil
        }

        static func == (_: Looks, _: Looks) -> Bool { true }
        func hash(into _: inout Hasher) {}
    }

    private struct State: Sendable {
        var table: [Entry: Value] = [:]
        /// Counts `forgetAll`: what a pass begun before one found is not remembered after it.
        var generation: UInt64 = 0
        #if DEBUG
            var passCount = 0
            var alikePassCount = 0
            var leftPassCount = 0
            var listing: Listing?
        #endif
    }

    private static let state = Mutex(State())
    private static let capacity = 4096
    private static let slash = UInt8(ascii: "/")

    /// `relative` (a path below `root` that resolves now, as `realpath` or `F_GETPATH` spell it,
    /// no leading slash) with each name as its parent lists it. From the first name that is not
    /// a folder of `root`'s volume on, the bytes given.
    static func keyPath(ofRelative relative: String, belowMount root: String) -> String {
        spelling(ofRelative: relative, belowMount: root).key
    }

    /// `keyPath`, with each parent read at most once per `memo`: a feed's plan or early marking
    /// asks for many folders of one parent, and a pass per folder made a plan of 3,000
    /// subfolders of one folder take 26 s on FAT32 [measured: `mxspike-fm-plantime.sh`]. A
    /// folder the memo's listing does not name exactly once is asked as `keyPath` asks it, with
    /// its second pass. Nothing is remembered in the table: the memo lives for one plan. Nil
    /// `memo`: `keyPath(ofRelative:belowMount:)`.
    static func keyPath(ofRelative relative: String, belowMount root: String, memo: ListingMemo?) -> String {
        guard let memo else { return keyPath(ofRelative: relative, belowMount: root) }
        if relative.isEmpty { return "" }
        // As in `spelling`, one more name at each turn.
        var path = Array(root.utf8) + [0]
        guard let mount = status(at: path) else { return relative }
        let given = Array(relative.utf8)
        var parent = UInt64(mount.st_ino)
        var key: [UInt8] = []
        key.reserveCapacity(given.count)

        for component in given.split(separator: slash, omittingEmptySubsequences: false) {
            if component.startIndex > given.startIndex { key.append(slash) }
            if component.isEmpty { continue }
            let parentLength = path.count - 1
            path.removeLast()
            if path.last != slash { path.append(slash) }
            path.append(contentsOf: component)
            path.append(0)
            guard let info = status(at: path), info.st_mode & S_IFMT == S_IFDIR, info.st_dev == mount.st_dev else {
                key.append(contentsOf: given[component.startIndex...])
                break
            }
            let child = UInt64(info.st_ino)
            let entry = Entry(device: mount.st_dev, parent: parent, child: child)
            let directory = Array(path[..<parentLength]) + [0]
            var listed: [UInt8]?
            if !FolderIdentity.isRealInode(child) {
                listed = nil
            } else if let names = memo.folderNames(of: child, in: directory), names.count == 1 {
                // The rule of `listedName`: a name other than the bytes given, that opens this folder.
                let candidate = names[0]
                listed = candidate.elementsEqual(component) || !isUsable(candidate, in: directory, for: entry) ? nil : candidate
            } else {
                listed = listedName(of: entry, givenAs: component, in: path[..<parentLength]).name
            }
            if let listed { key.append(contentsOf: listed) } else { key.append(contentsOf: component) }
            parent = child
        }
        return String(decoding: key, as: UTF8.self)
    }

    /// `keyPath`, with what the pass behind each name told of it (`Looks`, one level per name,
    /// none from the first name that is not a folder of `root`'s volume on): what a window
    /// keeps on the folders it holds. The same passes, remembered the same way.
    static func spelling(ofRelative relative: String, belowMount root: String) -> (key: String, looks: Looks) {
        var looks = Looks()
        if relative.isEmpty { return ("", looks) }
        // The path as given, one more name at each turn, ending with the zero `lstat` reads up to.
        var path = Array(root.utf8) + [0]
        guard let mount = status(at: path) else { return (relative, looks) }
        let given = Array(relative.utf8)
        var parent = UInt64(mount.st_ino)
        var key: [UInt8] = []
        key.reserveCapacity(given.count)

        for component in given.split(separator: slash, omittingEmptySubsequences: false) {
            if component.startIndex > given.startIndex { key.append(slash) }
            // Slashes in a row name no folder between them.
            if component.isEmpty { continue }
            let parentLength = path.count - 1
            path.removeLast()
            if path.last != slash { path.append(slash) }
            path.append(contentsOf: component)
            path.append(0)
            // Gone, not a folder, or another volume mounted there (its inodes are its own).
            guard let info = status(at: path), info.st_mode & S_IFMT == S_IFDIR, info.st_dev == mount.st_dev else {
                key.append(contentsOf: given[component.startIndex...])
                break
            }
            let child = UInt64(info.st_ino)
            let (listed, look) = listedName(
                of: Entry(device: mount.st_dev, parent: parent, child: child), givenAs: component, in: path[..<parentLength])
            if let listed { key.append(contentsOf: listed) } else { key.append(contentsOf: component) }
            looks.levels.append(look)
            // The path goes on as given: that is the spelling the kernel holds.
            parent = child
        }
        return (String(decoding: key, as: UTF8.self), looks)
    }

    /// Forgets every name. A pass under way stores nothing: what it read may be older than
    /// whatever made the caller forget.
    static func forgetAll() {
        state.withLock { state in
            state.table.removeAll()
            state.generation &+= 1
        }
    }

    /// Whether a name of `relative` (a path below `root`, as for `keyPath`) is carried by more
    /// than one folder entry of its parent's listing, bytes identical, "." and ".." left out.
    ///
    /// Why it is asked: on exFAT two folders of one parent can be listed alike ("\u{3AC}x", then,
    /// in another mount session, "\u{1F71}x"). Every spelling reaches the second in the session
    /// it is made in, and the first in later sessions, so the two have one key. A row with a
    /// mark is kept from the other folder by its mark. A row without one was given to whichever
    /// was opened first: the newer folder showed the older one's choices [measured:
    /// known/impl/wp7, `mxspike-wp7-twins.sh old`]. Such a folder is never given a row without
    /// a mark (`FolderSettingsStore.pathOnlyRow`).
    ///
    /// A parent that cannot be read to its end counts as yes: the part not read could hold the
    /// second entry. So does a mount point that cannot be looked at (the volume going away
    /// between `resolve` and a read): nothing can be told [review F7]. That loses choices; it
    /// never gives another folder's. A name that is gone, not a folder, or on another volume
    /// ends the walk with what the names above it gave. The volume's root (`relative` empty)
    /// has no name, and is never listed alike.
    ///
    /// One pass per name, at every call. Nothing is remembered, and `keyPath`'s names are
    /// neither used nor changed: a wrong "no" kept in memory would give the wrong folder's
    /// choices, and the question is asked only when a row without a mark is about to be given.
    static func isListedAlike(relative: String, belowMount root: String) -> Bool {
        isListedAlike(relative: relative, belowMount: root) { listsAlike($0, in: $1) }
    }

    /// `isListedAlike`, with each parent read at most once per `memo`: early marking (rule B17)
    /// asks for every row of a volume, many in one parent. Only this question uses the memo;
    /// `keyPath` stays the one function that spells keys (rule A5). Nil `memo`: one pass per
    /// name, as `isListedAlike(relative:belowMount:)`.
    static func isListedAlike(relative: String, belowMount root: String, memo: ListingMemo?) -> Bool {
        guard let memo else { return isListedAlike(relative: relative, belowMount: root) }
        return isListedAlike(relative: relative, belowMount: root) { memo.listsAlike($0, in: $1) }
    }

    private static func isListedAlike(
        relative: String, belowMount root: String, alike: (UInt64, [UInt8]) -> Bool
    ) -> Bool {
        let names = Array(relative.utf8).split(separator: slash)
        if names.isEmpty { return false }
        // The path as given, one more name at each turn, as in `keyPath`.
        var path = Array(root.utf8) + [0]
        guard let mount = status(at: path) else { return true }
        for component in names {
            let parentLength = path.count - 1
            path.removeLast()
            if path.last != slash { path.append(slash) }
            path.append(contentsOf: component)
            path.append(0)
            guard let info = status(at: path), info.st_mode & S_IFMT == S_IFDIR, info.st_dev == mount.st_dev else {
                return false
            }
            if alike(UInt64(info.st_ino), Array(path[..<parentLength]) + [0]) { return true }
        }
        return false
    }

    /// The name `directory` lists for the folder `entry`, given as `component` (nil when the
    /// folder keeps the bytes given), and what the pass told of it (`Look`; nil when no pass
    /// could tell: an inode that identifies nothing, a parent that cannot be read, a folder its
    /// parent does not list).
    private static func listedName(
        of entry: Entry, givenAs component: ArraySlice<UInt8>, in directory: ArraySlice<UInt8>
    ) -> (name: [UInt8]?, look: Look?) {
        // An inode that identifies nothing (an exFAT folder without a cluster) is never looked for.
        guard FolderIdentity.isRealInode(entry.child) else { return (nil, nil) }
        let (known, generation) = state.withLock { ($0.table[entry], $0.generation) }
        if let known, known.asGiven.elementsEqual(component) { return (known.listed, known.look) }

        let directory = Array(directory) + [0]
        var began = Date().timeIntervalSince1970
        var found = pass(over: directory, for: entry.child)
        // No entry or several: the folder may be in the middle of a rename. Once more, at once;
        // then never the first match.
        if let names = found?.names, names.count != 1 {
            began = Date().timeIntervalSince1970
            found = pass(over: directory, for: entry.child)
        }
        // A parent that cannot be read tells nothing: nothing is remembered.
        guard let found else { return (nil, nil) }
        let names = found.names

        var listed = names.count == 1 ? names[0] : nil
        if let candidate = listed, candidate.elementsEqual(component) || !isUsable(candidate, in: directory, for: entry) {
            listed = nil
        }
        // A folder its parent does not list cannot be told listed alike or not.
        let look = names.isEmpty ? nil : Look(listedAlike: found.alike, at: began)
        state.withLock { state in
            guard state.generation == generation else { return }
            if state.table.count >= capacity, state.table[entry] == nil { state.table.removeAll() }
            state.table[entry] = Value(asGiven: Array(component), listed: listed, look: look)
        }
        return (listed, look)
    }

    /// A listed name that differs from the bytes given is a key only if it is text, one name,
    /// and opens this very folder: two FAT folders can be listed under identical bytes, of which
    /// the listed name opens one, and FAT lists names it cannot open [known/names, `cmp.py`].
    private static func isUsable(_ name: [UInt8], in directory: [UInt8], for entry: Entry) -> Bool {
        guard String(validating: name, as: UTF8.self) != nil, !name.contains(slash), !name.contains(0) else {
            return false
        }
        var path = directory
        path.removeLast()
        if path.last != slash { path.append(slash) }
        path.append(contentsOf: name)
        path.append(0)
        guard let info = status(at: path) else { return false }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_dev == entry.device && UInt64(info.st_ino) == entry.child
    }

    /// One reading of all of `directory` (bytes ending with a zero): the names of its entries
    /// that are folders with this inode, "." and ".." left out, and whether one of those names
    /// is also carried by an entry with another inode that is a folder, or of no known type
    /// (the folder is listed alike, as `listsAlike` tells it). Nil when it cannot be read to its
    /// end: part of a listing could show one entry where there are two.
    ///
    /// The other entries' names are kept as hashes of their bytes, not copied: the pass reads
    /// every entry of a parent that can hold 50,000. Two names with one hash (one chance in
    /// 2^64) take the folder for listed alike: a loss at most (`FolderSettingsStore.brokenPairs`),
    /// never another folder's choices.
    private static func pass(over directory: [UInt8], for child: UInt64) -> (names: [[UInt8]], alike: Bool)? {
        #if DEBUG
            let model = state.withLock { state in
                state.passCount += 1
                return state.listing
            }
            if let entries = model?(String(decoding: directory.dropLast(), as: UTF8.self)) {
                let names = entries.filter { $0.inode == child && $0.isDirectory && !isDot($0.name) }.map(\.name)
                let alike = entries.contains { $0.inode != child && $0.isDirectory && names.contains($0.name) }
                return (names, alike)
            }
        #endif
        let stream = directory.withUnsafeBufferPointer { bytes in
            bytes.withMemoryRebound(to: CChar.self) { opendir($0.baseAddress) }
        }
        guard let stream else { return nil }
        defer { closedir(stream) }
        // A record is only as long as its name: the name is read where it is, by its length (up
        // to 1,023 bytes; a FAT name of 255 characters lists as 765 and more).
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else { return nil }
        var names: [[UInt8]] = []
        var others: Set<Int> = []
        while true {
            errno = 0
            guard let record = readdir(stream) else {
                guard errno == 0 else { return nil }
                return (names, names.contains { name in name.withUnsafeBytes { others.contains(hash(of: $0)) } })
            }
            let type = record.pointee.d_type
            guard type == UInt8(DT_DIR) || type == UInt8(DT_UNKNOWN) else { continue }
            let name = UnsafeRawBufferPointer(start: UnsafeRawPointer(record) + nameOffset, count: Int(record.pointee.d_namlen))
            if isDot(name) { continue }
            if record.pointee.d_ino != child {
                others.insert(hash(of: name))
            } else if type == UInt8(DT_DIR) {
                names.append(Array(name))
            }
        }
    }

    /// A hash of a name's bytes, for `pass`.
    private static func hash(of name: UnsafeRawBufferPointer) -> Int {
        var hasher = Hasher()
        hasher.combine(bytes: name)
        return hasher.finalize()
    }

    /// One reading of all of `directory` (bytes ending with a zero): whether a name it lists
    /// for the folder with this inode is the name of more than one of its folder entries, "."
    /// and ".." left out. True when it cannot be read to its end.
    ///
    /// Where the folder's names cannot be picked out, any name listed twice may be its own:
    /// - its inode identifies nothing (an exFAT folder without a cluster): the listing gives
    ///   its entry another number, and may give this one to another folder's
    ///   [known/stamps, `02z-exempty.sh`];
    /// - no folder entry has its inode: the listing was read while the folder was renamed or
    ///   moved, or the volume numbers its entries otherwise.
    private static func listsAlike(_ child: UInt64, in directory: [UInt8]) -> Bool {
        #if DEBUG
            state.withLock { state in
                if pthread_main_np() != 0 { state.alikePassCount += 1 }
            }
        #endif
        var names: [(name: [UInt8], inode: UInt64)] = []
        guard eachFolderEntry(in: directory, { name, inode, _ in names.append((name, inode)) }) else { return true }
        return listsAlike(child, among: names)
    }

    /// `listsAlike`, on a parent's folder entries already read.
    fileprivate static func listsAlike(_ child: UInt64, among entries: [(name: [UInt8], inode: UInt64)]) -> Bool {
        let identifies = FolderIdentity.isRealInode(child)
        var own: Set<[UInt8]> = []
        var once: Set<[UInt8]> = []
        var twice: Set<[UInt8]> = []
        for (name, inode) in entries where !isDot(name) {
            if inode == child { own.insert(name) }
            if !once.insert(name).inserted { twice.insert(name) }
        }
        return identifies && !own.isEmpty ? own.contains(where: twice.contains) : !twice.isEmpty
    }

    /// Reads all of `directory` (bytes ending with a zero) and gives each entry that is or may
    /// be a folder: one of no known type could be (`isDirectory` false). False when it cannot be
    /// read to its end.
    fileprivate static func eachFolderEntry(
        in directory: [UInt8], _ body: (_ name: [UInt8], _ inode: UInt64, _ isDirectory: Bool) -> Void
    ) -> Bool {
        #if DEBUG
            let model = state.withLock { $0.listing }
            if let entries = model?(String(decoding: directory.dropLast(), as: UTF8.self)) {
                for entry in entries where entry.isDirectory { body(entry.name, entry.inode, true) }
                return true
            }
        #endif
        let stream = directory.withUnsafeBufferPointer { bytes in
            bytes.withMemoryRebound(to: CChar.self) { opendir($0.baseAddress) }
        }
        guard let stream else { return false }
        defer { closedir(stream) }
        // The name is read where it is, by its length, as in `pass`.
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else { return false }
        while true {
            errno = 0
            guard let record = readdir(stream) else { return errno == 0 }
            let type = record.pointee.d_type
            guard type == UInt8(DT_DIR) || type == UInt8(DT_UNKNOWN) else { continue }
            let length = Int(record.pointee.d_namlen)
            body(
                Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(record) + nameOffset, count: length)), record.pointee.d_ino,
                type == UInt8(DT_DIR))
        }
    }

    /// Whether another folder entry of its parent's listing carries the last name of `relative`
    /// (a path below `root`, as for `keyPath`), byte for byte, now that the folder with `inode`
    /// has left it: renamed, moved, deleted or put in a Trash, as a window saw. If so, the two
    /// were listed alike (rule B15): one key for two folders, so a row without a mark there, or
    /// below it, cannot be shown to be either one's (`FolderSettingsStore.foldersMoved`,
    /// `foldersGone`).
    ///
    /// - The entry with `inode` is the folder itself, when that inode identifies something.
    ///   When it identifies nothing, any entry carrying the name may be another folder, as in
    ///   `listsAlike`.
    /// - This folder listed alike at the window's last look (`look`, rule B15h): yes, whatever
    ///   carries the name now. It leaves a key it shared with another folder.
    /// - Two other entries carry the name: yes. They are listed alike now, and nothing tells
    ///   whose rows were whose.
    /// - Not listed alike at that look: no (rule B15n). The one other entry came under the name
    ///   by a rename since (a swap, a rotation whose notes were read late, a folder replaced by
    ///   a copy made while it was shown), or was made after this one left; no folder listed
    ///   alike can be made after the look (`Look`). Taken for a pair, those lost the rows
    ///   without a mark of both folders [re-sticks F2, re3-sticks F3 and F4].
    /// - Without a look (none told, an inode that identifies nothing), as in the first build of
    ///   B15: an entry made after this one left is no folder listed alike with it (`mv X Y;
    ///   mkdir X`, or `rm -r X; mkdir X`, before the window looked); every other one is. Without
    ///   that, B9 could not give a folder made again its choices on exFAT, which gives it
    ///   another inode. This one left after `seenThereAt`, when the window last saw it there,
    ///   and at most `noteDelay` before `toldAt`, when the window read the note that told it
    ///   (seconds since 1970). The other entry was made since when `lstat` of the name gives its
    ///   inode and a birth time from the later of the two bounds on, less the volume's step
    ///   (`birthTimeStep`). A birth time in the future (a device whose clock is ahead) tells
    ///   nothing: yes. Nil `seenThereAt`: no entry is taken for one made since. One made again
    ///   more than `noteDelay` before a slow window read the note is taken for a twin: a loss,
    ///   accepted.
    /// - The parent gone (moved or deleted itself): no. Nothing can be listed there, and two
    ///   folders listed alike that moved with it are listed alike still.
    /// - The parent there but not readable to its end: yes. The part not read could hold the
    ///   other entry: that loses choices, never gives another folder's.
    ///
    /// One pass over the parent at every call, asked only when a window tells such a move or
    /// deletion. Nothing is remembered.
    static func isNameLeftToAnother(
        relative: String, belowMount root: String, leftBy inode: UInt64, seenThereAt: Double?, toldAt: Double?,
        look: Look? = nil
    ) -> Bool {
        #if DEBUG
            if pthread_main_np() != 0 { state.withLock { $0.leftPassCount += 1 } }
        #endif
        let given = Array(relative.utf8)
        var parent = Array(root.utf8)
        var name = given
        if let cut = given.lastIndex(of: slash) {
            if parent.last != slash { parent.append(slash) }
            parent.append(contentsOf: given[..<cut])
            name = Array(given[(cut + 1)...])
        }
        guard !name.isEmpty, !isDot(name) else { return false }
        parent.append(0)
        guard let folder = status(at: parent) else { return errno != ENOENT && errno != ENOTDIR }
        guard folder.st_mode & S_IFMT == S_IFDIR else { return false }

        guard let carrying = entries(named: name, in: parent) else { return true }
        if look?.listedAlike == true { return true }
        let identifies = FolderIdentity.isRealInode(inode)
        let others = carrying.filter { !identifies || $0 != inode }
        guard let other = others.first else { return false }
        guard others.count == 1 else { return true }
        // Not listed alike at the look: never shared the key.
        if look != nil { return false }
        guard let seenThereAt else { return true }

        // When was the one other entry made?
        var path = parent
        path.removeLast()
        if path.last != slash { path.append(slash) }
        path.append(contentsOf: name)
        path.append(0)
        guard let made = status(at: path), made.st_mode & S_IFMT == S_IFDIR, made.st_dev == folder.st_dev,
            UInt64(made.st_ino) == other
        else { return true }
        let birth = Double(made.st_birthtimespec.tv_sec) + Double(made.st_birthtimespec.tv_nsec) / 1_000_000_000
        let step = birthTimeStep(of: parent)
        guard birth <= Date().timeIntervalSince1970 + step else { return true }
        // Made since this folder left.
        let leftAfter = max(seenThereAt, toldAt.map { $0 - noteDelay } ?? seenThereAt)
        return birth < leftAfter - step
    }

    /// How long a window may take to read the note that tells it a folder it holds left. The
    /// kqueue wakes it at once; the main thread may be busy for a moment. A folder made again
    /// later than this after the departure, before the window looked, is refused the choices:
    /// a loss, never another folder's choices.
    static let noteDelay = 1.0

    /// How coarse the birth times of the volume holding `directory` (bytes ending with a zero)
    /// are, in seconds. They are cut down to the step: on FAT a folder's birth time was up to
    /// 1.98 s before the clock read just before `mkdir`, on exFAT up to 9 ms [measured: fix2,
    /// `mxspike-birth.sh`, FAT16, FAT32 and exFAT images]. When the volume cannot be asked,
    /// FAT's step: it may be FAT, where the fine step takes a folder made again for one made
    /// before the folder left.
    static func birthTimeStep(of directory: [UInt8]) -> Double {
        var volume = statfs()
        let read = directory.withUnsafeBufferPointer { bytes in
            bytes.withMemoryRebound(to: CChar.self) { statfs($0.baseAddress, &volume) }
        }
        guard read == 0 else { return 2 }
        let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "msdos" ? 2 : 0.02
    }

    /// One reading of all of `directory` (bytes ending with a zero): the inodes of its folder
    /// entries named `name`, byte for byte. An entry of no known type could be a folder. Nil
    /// when it cannot be read to its end.
    private static func entries(named name: [UInt8], in directory: [UInt8]) -> [UInt64]? {
        #if DEBUG
            let model = state.withLock { $0.listing }
            if let entries = model?(String(decoding: directory.dropLast(), as: UTF8.self)) {
                return entries.filter { $0.isDirectory && $0.name == name }.map(\.inode)
            }
        #endif
        let stream = directory.withUnsafeBufferPointer { bytes in
            bytes.withMemoryRebound(to: CChar.self) { opendir($0.baseAddress) }
        }
        guard let stream else { return nil }
        defer { closedir(stream) }
        // The name is read where it is, by its length, as in `pass`.
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else { return nil }
        var found: [UInt64] = []
        while true {
            errno = 0
            guard let record = readdir(stream) else { return errno == 0 ? found : nil }
            let type = record.pointee.d_type
            guard type == UInt8(DT_DIR) || type == UInt8(DT_UNKNOWN), Int(record.pointee.d_namlen) == name.count else { continue }
            let listed = UnsafeRawBufferPointer(start: UnsafeRawPointer(record) + nameOffset, count: name.count)
            if listed.elementsEqual(name) { found.append(record.pointee.d_ino) }
        }
    }

    fileprivate static func isDot<Name: Collection<UInt8>>(_ name: Name) -> Bool {
        name.elementsEqual([UInt8(ascii: ".")]) || name.elementsEqual([UInt8(ascii: "."), UInt8(ascii: ".")])
    }

    /// `lstat` of `path`, bytes ending with a zero.
    private static func status(at path: [UInt8]) -> stat? {
        var info = stat()
        let result = path.withUnsafeBufferPointer { bytes in
            bytes.withMemoryRebound(to: CChar.self) { lstat($0.baseAddress, &info) }
        }
        return result == 0 ? info : nil
    }

    #if DEBUG
        /// Tests: what a listing pass reads, by the directory's path as given. Nil for a directory
        /// the model does not know: that one is read from the volume.
        typealias Listing = @Sendable (_ directory: String) -> [(inode: UInt64, isDirectory: Bool, name: [UInt8])]?

        /// Tests: the listing passes made since the process started, each second pass counted.
        static var passCountForTesting: Int { state.withLock { $0.passCount } }

        /// Tests: the passes `isListedAlike` made on the main thread since the process started.
        /// Counted apart from `passCountForTesting`, and not on other threads: a scan asks from
        /// its own thread at any time, and would move a count a test on the main actor is reading.
        static var alikePassCountForTesting: Int { state.withLock { $0.alikePassCount } }

        /// Tests: the passes `isNameLeftToAnother` made on the main thread since the process
        /// started (each call counts one, also when the parent is gone).
        static var leftPassCountForTesting: Int { state.withLock { $0.leftPassCount } }

        static func setListingForTesting(_ model: Listing?) {
            state.withLock { $0.listing = model }
        }

        /// Tests: `birthTimeStep` of the volume holding `path`.
        static func birthTimeStepForTesting(of path: String) -> Double { birthTimeStep(of: Array(path.utf8) + [0]) }
    #endif
}

/// The parents a plan or early marking has read (rules B17, B18): each parent's folder entries,
/// read once per run instead of once per folder, kept by inode with the names listed twice. Used
/// on one queue at a time. A parent that cannot be read to its end is remembered as such: every
/// folder in it counts as listed alike, and its names are asked with a pass of their own.
nonisolated final class ListingMemo: @unchecked Sendable {
    private struct Listing {
        /// The names of the entries with each inode, folders or of no known type, "." and ".." left out.
        var names: [UInt64: [[UInt8]]] = [:]
        /// The same, folders only: the names `keyPath` can give.
        var folders: [UInt64: [[UInt8]]] = [:]
        /// The names more than one entry carries.
        var twice: Set<[UInt8]> = []
    }

    private var parents: [[UInt8]: Listing?] = [:]
    #if DEBUG
        /// Tests: the parents read so far.
        private(set) var readsForTesting = 0
    #endif

    init() {}

    private func listing(of directory: [UInt8]) -> Listing? {
        if let known = parents[directory] { return known }
        #if DEBUG
            readsForTesting += 1
        #endif
        var listing = Listing()
        var once: Set<[UInt8]> = []
        let read = FolderSpelling.eachFolderEntry(in: directory) { name, inode, isDirectory in
            if FolderSpelling.isDot(name) { return }
            listing.names[inode, default: []].append(name)
            if isDirectory { listing.folders[inode, default: []].append(name) }
            if !once.insert(name).inserted { listing.twice.insert(name) }
        }
        parents[directory] = .some(read ? listing : nil)
        return read ? listing : nil
    }

    /// `FolderSpelling.listsAlike`, the parent read at most once: the same answer from the same
    /// entries, without going over them again for each folder.
    func listsAlike(_ child: UInt64, in directory: [UInt8]) -> Bool {
        guard let listing = listing(of: directory) else { return true }
        let own = listing.names[child] ?? []
        return FolderIdentity.isRealInode(child) && !own.isEmpty ? own.contains(where: listing.twice.contains) : !listing.twice.isEmpty
    }

    /// The names `directory` lists for the folder with this inode (nil: it cannot be read to its end).
    func folderNames(of child: UInt64, in directory: [UInt8]) -> [[UInt8]]? {
        listing(of: directory).map { $0.folders[child] ?? [] }
    }
}
