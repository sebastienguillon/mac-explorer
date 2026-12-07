import Darwin
import Foundation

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
        // The startup disk's System and Data volumes share one device and one inode space, and
        // Foundation reports /System/Volumes/Data as a volume root of its own. Keying both
        // against "/" keeps that folder from sharing the key of "/" itself.
        let isStartupDisk = values?.volumeIsRootFileSystem == true
        let volumeRoot = isStartupDisk ? "/" : values?.volume.map(fileSystemPath) ?? "/"

        let volume: String
        let relative: String
        if let tail = relativePath(canonical, under: volumeRoot) {
            relative = tail
            if isStartupDisk {
                volume = "boot"
            } else if let uuid = values?.volumeUUIDString {
                volume = uuid
            } else if let remount = values?.volumeURLForRemounting {
                volume = "net:" + remount.absoluteString
            } else {
                volume = "path:" + volumeRoot
            }
        } else {
            // Not under its own volume root (should not happen); fall back to the full path.
            volume = "path:/"
            relative = String(canonical.dropFirst())
        }

        return FolderIdentity(
            key: FolderKey(volume: volume, path: relative),
            url: canonicalURL,
            inode: UInt64(info.st_ino),
            volumeRootPath: volumeRoot,
            supportsPersistentIDs: values?.volumeSupportsPersistentIDs ?? false)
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

    private static func relativePath(_ path: String, under root: String) -> String? {
        if path == root { return "" }
        if root == "/" { return path.hasPrefix("/") ? String(path.dropFirst()) : nil }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : nil
    }

    private static func sameFile(_ a: String, _ b: String) -> Bool {
        var sa = stat()
        var sb = stat()
        return stat(a, &sa) == 0 && stat(b, &sb) == 0 && sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino
    }
}
