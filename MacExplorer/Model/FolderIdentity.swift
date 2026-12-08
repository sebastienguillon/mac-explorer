import Darwin
import Foundation
import os

/// The key a folder's settings are stored under: the volume it lives on, and its path
/// relative to that volume's root (empty for the root itself, no leading slash).
nonisolated struct FolderKey: Hashable, Sendable, CustomStringConvertible {
    var volume: String
    var path: String

    var description: String { "\(volume):/\(path)" }
}

/// Everything needed to find a folder's settings, and to find them again after it moves.
nonisolated struct FolderIdentity: Hashable, Sendable {
    let key: FolderKey
    /// The canonical location: real case, symbolic links resolved, firmlinks normalised.
    let url: URL
    let inode: UInt64
    /// The root `key.path` is relative to: "/" for the startup disk (its System and Data
    /// volumes form one tree), otherwise the volume's mount point.
    let volumeRootPath: String
    /// True where an inode identifies one folder for its lifetime (APFS, HFS+), so a folder
    /// that moved can be recognised by it.
    let supportsPersistentIDs: Bool
    /// True for a folder found on a listed volume (FAT, exFAT: rows are keyed by path, and an
    /// inode tells a folder from another one at the same path). Its row remembers the folder it
    /// was made for (`madeFor`), and the store looks at what stands at its path before it
    /// writes (`standing`). False for an identity built without looking at the folder, and on
    /// every other volume: there a row keyed by path is given by path alone.
    var keyedByListing = false
    /// The folder's path below the volume's root as `realpath` gave it, byte for byte, when
    /// `key.path` is spelled otherwise (nil when they are the same bytes, and off listed
    /// volumes). Never stored and never a key: it is the spelling the kernel holds now, and
    /// names where a build from before the listed spelling may have left this folder's row
    /// (`FolderSettingsStore.legacyRow`).
    var foundPath: String? = nil
    /// The kernel's UUID of the volume, when it is not `key.volume`: the second mounted of two
    /// FAT volumes with one serial is keyed by the UUID made from that serial (`volumeKey`).
    var mountVolume: String? = nil
    /// On a listed volume, what the listing pass behind each name of the key told of it (whether
    /// it was listed alike, and when): the window keeps it on the folders it holds, for rule
    /// B15h (`FolderAncestry.Held.look`). Taken from the passes that spelled the key, so it costs
    /// nothing. Empty elsewhere. Not part of the identity: two finds of one folder are equal.
    var looks = FolderSpelling.Looks()

    var path: String { Self.fileSystemPath(url) }

    /// What the size service knows the volume by: the kernel's UUID, as before `volumeKey`
    /// replaced it in the key. Two mounted FAT volumes with one serial share a key and its
    /// settings, and keep one size state each, made for their own mount.
    var sizeVolume: String { mountVolume ?? key.volume }

    /// What a row keyed by path records, and is compared with, to stay this folder's own (the
    /// column `made_for`). Nil: nothing is compared (the row is keyed by the inode itself, or
    /// this identity proves nothing about the folder). 0: the inode identifies nothing, so this
    /// folder is given only a row made for no folder, and records none. Else the inode.
    var madeFor: Int64? {
        if supportsPersistentIDs || !keyedByListing { return nil }
        return Self.isRealInode(inode) ? Int64(inode) : 0
    }

    /// A real inode is 1 to 4,294,967,295. On FAT and exFAT a folder's inode is its first
    /// cluster, a 32-bit number. An exFAT folder without a cluster gets a made-up one, counted
    /// down from 2^64 - 1 in the order folders are looked at: it changes between two mounts and
    /// at a rename, and two such folders exchanged theirs [measured: known/stamps,
    /// `02z-exempty.sh`]. Such an inode identifies nothing.
    static func isRealInode(_ inode: UInt64) -> Bool {
        inode >= 1 && inode <= UInt64(UInt32.max)
    }

    /// What is at this folder's path now.
    enum Standing {
        /// This folder. When this one's inode identifies nothing: a folder whose inode identifies
        /// nothing too (it changes at a rename and between two mounts).
        case itself
        /// A folder with another inode: this one was replaced.
        case another
        /// No folder (also when the path cannot be looked at): this one is away, in a Trash for
        /// instance, or gone.
        case nothing
    }

    /// One `lstat` of `path`. The store asks before it writes through an identity kept since
    /// the folder was found (an undo, a window size settling, a click made just after the
    /// folder was replaced): see `FolderSettingsStore.set`.
    ///
    /// A folder whose inode identifies nothing (an exFAT folder without a cluster) cannot be
    /// told from another such folder. A folder with a real inode at its path is another one
    /// (rule B16a): taken for this one, a write kept for it replaced that folder's own row, and
    /// that folder showed this one's choices [review F2]. It may be this very folder, given a
    /// cluster with its first item: a window that sees it then shows it anew, through its new
    /// identity (`BrowserWindowController.replacement`, rule B16b).
    var standing: Standing {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return .nothing }
        let there = Self.inode(info, at: path)
        return there == inode || (madeFor == 0 && !Self.isRealInode(there)) ? .itself : .another
    }

    /// Whether this folder is listed alike: a name on its path is carried by more than one
    /// folder entry of its parent's listing (`FolderSpelling.isListedAlike`). Two such folders
    /// can have one key, each in its own mount sessions, so a row without a mark at that key
    /// cannot be shown to be this folder's (`FolderSettingsStore.pathOnlyRow`). False for an
    /// identity nothing is compared for (`madeFor` nil).
    ///
    /// One listing pass per name of the path, never remembered: asked only when a row without
    /// a mark is about to be given, or removed, through this identity, and once by Apply to
    /// Subfolders' scan for its source.
    var isListedAlike: Bool {
        guard madeFor != nil else { return false }
        // Not below its volume's root (should not happen): it cannot be shown otherwise.
        guard let relative = relativePath(ofAbsolute: path) else { return true }
        return FolderSpelling.isListedAlike(relative: relative, belowMount: volumeRootPath)
    }

    /// Resolves `url` to its canonical identity, or nil if it does not exist.
    ///
    /// On a FAT or exFAT volume (a listed volume) the key's path is spelled as the listings
    /// spell it, one name at a time (`FolderSpelling.keyPath`): there `realpath` spells a folder
    /// as the mount session's first lookup did, in any case and normalisation, and a key made
    /// of that changed from one session to the next. `url` and `path` keep `realpath`'s
    /// spelling, the one file operations are given, as on every other volume.
    static func resolve(_ url: URL) -> FolderIdentity? {
        resolve(url, forced: false)
    }

    #if DEBUG
        /// Tests: when `forced`, the folder's volume is taken as a listed one, which the test
        /// machine's volumes are not: keyed by path, the key spelled by the listings.
        static func resolve(_ url: URL, keyedByPath forced: Bool) -> FolderIdentity? {
            resolve(url, forced: forced)
        }
    #endif

    private static func resolve(_ url: URL, forced: Bool) -> FolderIdentity? {
        guard let canonical = canonicalPath(of: url) else { return nil }
        var info = stat()
        guard stat(canonical, &info) == 0 else { return nil }

        let canonicalURL = URL(fileURLWithPath: canonical, isDirectory: (info.st_mode & S_IFMT) == S_IFDIR)
        let values = try? canonicalURL.resourceValues(forKeys: [
            .volumeURLKey, .volumeIsRootFileSystemKey, .volumeUUIDStringKey,
            .volumeURLForRemountingKey, .volumeSupportsPersistentIDsKey, .volumeTypeNameKey,
        ])
        // The startup disk's System and Data volumes share one device and one inode space, and
        // Foundation reports /System/Volumes/Data as a volume root of its own. Keying both
        // against "/" keeps that folder from sharing the key of "/" itself.
        let isStartupDisk = values?.volumeIsRootFileSystem == true
        let volumeRoot = isStartupDisk ? "/" : values?.volume.map(fileSystemPath) ?? "/"
        let persistent = forced ? false : values?.volumeSupportsPersistentIDs ?? false
        let typeName = values?.volumeTypeName

        let volume: String
        let relative: String
        var listed = false
        var foundPath: String?
        var mountVolume: String?
        var looks = FolderSpelling.Looks()
        if let tail = relativePath(canonical, under: volumeRoot) {
            // FAT16 and FAT32 are "msdos" [measured: known/volumes]. Other volumes keyed by path
            // (network shares, UDF) keep `realpath`'s spelling: nothing was measured there.
            listed = forced || (!persistent && (typeName == "msdos" || typeName == "exfat"))
            if isStartupDisk {
                volume = "boot"
            } else if let uuid = values?.volumeUUIDString {
                volume = volumeKey(kernelUUID: uuid, typeName: typeName, mountPoint: volumeRoot)
                if volume != uuid { mountVolume = uuid }
            } else if let remount = values?.volumeURLForRemounting {
                volume = "net:" + remount.absoluteString
            } else {
                volume = "path:" + volumeRoot
            }
            if listed, !tail.isEmpty {
                let spelled = FolderSpelling.spelling(ofRelative: tail, belowMount: volumeRoot)
                relative = spelled.key
                looks = spelled.looks
            } else {
                relative = tail
            }
            // By bytes: Strings call a composed and a decomposed name equal.
            if listed, !relative.utf8.elementsEqual(tail.utf8) { foundPath = tail }
        } else {
            // Not under its own volume root (should not happen); fall back to the full path.
            volume = "path:/"
            relative = String(canonical.dropFirst())
        }

        return FolderIdentity(
            key: FolderKey(volume: volume, path: relative),
            url: canonicalURL,
            inode: inode(info, at: canonical),
            volumeRootPath: volumeRoot,
            supportsPersistentIDs: persistent,
            keyedByListing: listed, foundPath: foundPath, mountVolume: mountVolume, looks: looks)
    }

    /// The volume key of a volume the kernel knows as `kernelUUID`, of file system `typeName`
    /// (`volumeTypeName`), mounted at `mountPoint`.
    ///
    /// A FAT volume (`msdos`) with a random UUID was mounted while another volume with its
    /// serial was: it is keyed by the UUID DiskArbitration gives it, made from the serial, so
    /// that it finds its settings again at every mount (`VolumeUUIDSource`). Every other volume
    /// keeps the kernel's UUID and DiskArbitration is not asked: exFAT volumes with one serial
    /// get one UUID from the kernel, and an APFS volume's own UUID is of version 4 too.
    static func volumeKey(kernelUUID: String, typeName: String?, mountPoint: String) -> String {
        volumeKey(kernelUUID: kernelUUID, typeName: typeName, mountPoint: mountPoint, asking: .shared)
    }

    #if DEBUG
        /// Tests: `source` stands for DiskArbitration.
        static func volumeKey(kernelUUID: String, typeName: String?, mountPoint: String, source: VolumeUUIDSource) -> String {
            volumeKey(kernelUUID: kernelUUID, typeName: typeName, mountPoint: mountPoint, asking: source)
        }
    #endif

    private static func volumeKey(
        kernelUUID: String, typeName: String?, mountPoint: String, asking source: VolumeUUIDSource
    ) -> String {
        guard typeName == "msdos", VolumeUUIDSource.isRandom(kernelUUID) else { return kernelUUID }
        return source.key(forKernelUUID: kernelUUID, mountPoint: mountPoint)
    }

    /// `realpath(3)` fixes the case of every component and resolves symbolic links
    /// (including /tmp → /private/tmp). Paths through /System/Volumes/Data are folded onto
    /// their firmlinked form (/Users/…) when both name the same folder.
    static func canonicalPath(of url: URL) -> String? {
        let resolved: String? = url.withUnsafeFileSystemRepresentation { raw in
            guard let raw, let real = realpath(raw, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        }
        guard var path = resolved else { return nil }

        let dataVolume = "/System/Volumes/Data"
        if path.hasPrefix(dataVolume + "/") {
            let firmlinked = String(path.dropFirst(dataVolume.count))
            if sameFile(path, firmlinked) { path = firmlinked }
        }
        return path
    }

    /// The inode `stat` or `lstat` gave for the item at `path`.
    private static func inode(_ info: stat, at path: String) -> UInt64 {
        #if DEBUG
            if let modelled = inodesForTesting.withLock({ $0[path] }) { return modelled }
        #endif
        return UInt64(info.st_ino)
    }

    #if DEBUG
        /// Tests: the inode `stat` and `lstat` give for these paths (as `resolve` and `standing`
        /// read them), whatever the volume says: an exFAT folder without a cluster, whose inode
        /// identifies nothing, on a test machine whose volumes give every folder a real one. By
        /// path and behind a lock: tests run side by side.
        nonisolated static let inodesForTesting = OSAllocatedUnfairLock(initialState: [String: UInt64]())
    #endif

    /// The absolute path of a stored relative path on this identity's volume.
    func absolutePath(forRelative relative: String) -> String {
        if relative.isEmpty { return volumeRootPath }
        return volumeRootPath == "/" ? "/" + relative : volumeRootPath + "/" + relative
    }

    /// The stored relative path of an absolute path on this identity's volume, worked out
    /// without touching the file system; nil when the path is not under the volume's root.
    func relativePath(ofAbsolute path: String) -> String? {
        Self.relativePath(path, under: volumeRootPath)
    }

    static func fileSystemPath(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? url.path(percentEncoded: false)
    }

    /// Compared and cut by UTF-8 bytes, as keys are. By Characters, a first name below the
    /// mount point that starts with a combining mark or a joiner (U+0301, U+200D) made one
    /// Character with the slash before it: the folder was not below its own mount point, and
    /// `resolve` keyed it "path:/" with its whole path [review F6].
    ///
    /// The mount point itself may be spelled in another normalisation than `root`: with the
    /// mount point folder stored composed, `F_GETPATH` spells it composed while the volume's URL
    /// and `realpath` spell it decomposed [measured: fix2/b, `mxspike-mountname`, FAT32 and
    /// exFAT images]. The startup disk takes the two for one folder, so the names of `root`
    /// are then compared one by one as text, and what is below them is still cut by bytes.
    private static func relativePath(_ path: String, under root: String) -> String? {
        let slash = UInt8(ascii: "/")
        let bytes = Array(path.utf8)
        let rootBytes = Array(root.utf8)
        if bytes == rootBytes { return "" }
        if rootBytes == [slash] { return bytes.first == slash ? String(decoding: bytes.dropFirst(), as: UTF8.self) : nil }
        if bytes.count > rootBytes.count, bytes[rootBytes.count] == slash, bytes.starts(with: rootBytes) {
            return String(decoding: bytes[(rootBytes.count + 1)...], as: UTF8.self)
        }
        let rootNames = rootBytes.split(separator: slash, omittingEmptySubsequences: false)
        let names = bytes.split(separator: slash, omittingEmptySubsequences: false)
        guard names.count >= rootNames.count,
            zip(rootNames, names).allSatisfy({ String(decoding: $0, as: UTF8.self) == String(decoding: $1, as: UTF8.self) })
        else { return nil }
        return String(decoding: Array(names[rootNames.count...].joined(separator: [slash])), as: UTF8.self)
    }

    private static func sameFile(_ a: String, _ b: String) -> Bool {
        var sa = stat()
        var sb = stat()
        return stat(a, &sa) == 0 && stat(b, &sb) == 0 && sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino
    }
}
