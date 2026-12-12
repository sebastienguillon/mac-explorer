import Darwin
import Foundation

/// The storage key for a folder's view settings: volume identifier plus volume-relative path.
nonisolated struct FolderKey: Hashable, Sendable, CustomStringConvertible {
    var volume: String
    var path: String

    var description: String { "\(volume):/\(path)" }
}

/// Canonical folder identity used for view-settings storage and browsing.
///
/// On volumes with persistent IDs (APFS, HFS+), settings follow the folder by `(volume, inode)`.
/// On other volumes (FAT, exFAT, network shares), settings are keyed cleanly by `(volume, path)`.
nonisolated struct FolderIdentity: Hashable, Sendable {
    let key: FolderKey
    /// Canonical filesystem location: real case, symlinks resolved, verified firmlinks folded.
    let url: URL
    let inode: UInt64
    /// Mount root `key.path` is relative to ("/" for the startup disk).
    let volumeRootPath: String
    /// True on volumes where an inode stably identifies a folder (APFS, HFS+).
    let supportsPersistentIDs: Bool

    var path: String { Self.fileSystemPath(url) }

    /// Resolves `url` to its canonical identity, or nil if it does not exist.
    static func resolve(_ url: URL) -> FolderIdentity? {
        guard let canonical = canonicalPath(of: url) else { return nil }
        var info = stat()
        guard stat(canonical, &info) == 0 else { return nil }

        let canonicalURL = URL(fileURLWithPath: canonical, isDirectory: (info.st_mode & S_IFMT) == S_IFDIR)
        let values = try? canonicalURL.resourceValues(forKeys: [
            .volumeURLKey, .volumeIsRootFileSystemKey, .volumeUUIDStringKey,
            .volumeURLForRemountingKey, .volumeSupportsPersistentIDsKey,
        ])
        let isStartupDisk = values?.volumeIsRootFileSystem == true
        let volumeRoot = isStartupDisk ? "/" : values?.volume.map(fileSystemPath) ?? "/"
        let persistent = values?.volumeSupportsPersistentIDs ?? false

        let volume: String
        let relative: String
        if let tail = relativePath(canonical, under: volumeRoot) {
            if isStartupDisk {
                volume = "boot"
            } else if let uuid = values?.volumeUUIDString {
                volume = uuid
            } else if let remount = values?.volumeURLForRemounting {
                volume = "net:" + remount.absoluteString
            } else {
                volume = "path:" + volumeRoot
            }
            relative = tail
        } else {
            volume = "path:/"
            relative = String(canonical.dropFirst())
        }

        return FolderIdentity(
            key: FolderKey(volume: volume, path: relative),
            url: canonicalURL,
            inode: UInt64(info.st_ino),
            volumeRootPath: volumeRoot,
            supportsPersistentIDs: persistent)
    }

    /// Resolves symlinks and case via `realpath(3)`, folding `/System/Volumes/Data/...` onto
    /// its firmlinked root path only when `stat` confirms both refer to the exact same object.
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

    func absolutePath(forRelative relative: String) -> String {
        if relative.isEmpty { return volumeRootPath }
        return volumeRootPath == "/" ? "/" + relative : volumeRootPath + "/" + relative
    }

    func relativePath(ofAbsolute path: String) -> String? {
        Self.relativePath(path, under: volumeRootPath)
    }

    static func fileSystemPath(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? url.path(percentEncoded: false)
    }

    /// Cuts `path` relative to `root` byte-for-byte, falling back to component-wise Unicode
    /// equality on the mount point prefix when mount spelling differs in normalisation.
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

nonisolated enum FolderLocation: Equatable {
    case at(String)
    case gone
    case inTrash
    case unknown

    var isGone: Bool { self == .gone || self == .inTrash }
}

extension FolderIdentity {
    /// Looks up where `inode` on this folder's persistent-ID volume currently lives via `fsgetpath`.
    nonisolated func locationOfFolder(withInode inode: UInt64) -> FolderLocation {
        guard supportsPersistentIDs else { return .unknown }
        var volume = statfs()
        var place = path
        while statfs(place, &volume) != 0 {
            guard place != volumeRootPath, let parent = FolderPath.parent(of: place), parent != "/" else { return .unknown }
            place = parent
        }
        var fsid = volume.f_fsid
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fsgetpath(&buffer, buffer.count, &fsid, inode) >= 0 else {
            return errno == ENOENT ? .gone : .unknown
        }
        let found = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        var here = stat()
        var there = stat()
        guard stat(place, &here) == 0 else { return .unknown }
        let isNotThere =
            lstat(found, &there) == 0
            ? there.st_dev != here.st_dev || there.st_ino != inode : errno == ENOENT || errno == ENOTDIR
        if isNotThere {
            let byID = "/.vol/\(UInt32(bitPattern: fsid.val.0))/\(inode)"
            return stat(byID, &there) != 0 && errno == ENOENT ? .gone : .unknown
        }
        if FolderPath.isInTrash(found) { return .inTrash }
        return .at(found)
    }

    nonisolated var isInPlace: Bool {
        var info = stat()
        return stat(path, &info) == 0 && UInt64(info.st_ino) == inode
    }

    /// Resolves this folder's current location on persistent-ID volumes if it was renamed/moved.
    nonisolated func locatedNow() -> FolderIdentity? {
        guard supportsPersistentIDs else { return self }
        guard !isInPlace else { return self }
        switch locationOfFolder(withInode: inode) {
        case .gone: return nil
        case .inTrash, .unknown: return self
        case .at(let path):
            guard let found = FolderIdentity.resolve(URL(fileURLWithPath: path, isDirectory: true)),
                found.key.volume == key.volume, found.inode == inode
            else { return nil }
            return found
        }
    }
}
