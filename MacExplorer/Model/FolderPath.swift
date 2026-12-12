import Foundation

/// Absolute paths as plain strings: built, normalised and compared without touching the file
/// system. Root-aware so a child of "/" is "/Users", never "//Users".
nonisolated enum FolderPath {
    private static let dataVolume = "/System/Volumes/Data"
    /// Top-level components firmlinked between `/` and `/System/Volumes/Data` on macOS.
    private static let firmlinkedRoots: Set<String> = [
        "applications", "library", "opt", "private", "users", "volumes", "etc", "tmp", "var",
    ]

    /// Root-aware join: `child("/", "Users") == "/Users"`, `child("/a", "b") == "/a/b"`.
    static func child(_ parent: String, _ name: String) -> String {
        parent.hasSuffix("/") ? parent + name : parent + "/" + name
    }

    /// Collapses repeated "/" and drops a trailing "/" (except for "/" itself).
    /// Strips a leading `/System/Volumes/Data` prefix only when followed by a known macOS
    /// firmlinked root (e.g., `/Users`, `/Library`, `/Applications`, `/private`), never collapsing
    /// `/System/Volumes/Data` itself onto `/` or redirecting `/System/Volumes/Data/System`.
    static func normalised(_ path: String) -> String {
        let slash = UInt8(ascii: "/")
        var bytes: [UInt8] = []
        bytes.reserveCapacity(path.utf8.count)
        for byte in path.utf8 where !(byte == slash && bytes.last == slash) {
            bytes.append(byte)
        }
        if bytes.count > 1, bytes.last == slash { bytes.removeLast() }

        let prefix = Array(dataVolume.utf8)
        if bytes.count > prefix.count,
            bytes[prefix.count] == slash,
            zip(bytes, prefix).allSatisfy({ asciiLowercased($0) == asciiLowercased($1) })
        {
            let tail = bytes.dropFirst(prefix.count + 1)
            let firstComponentBytes = tail.prefix { $0 != slash }
            let firstComponent = String(decoding: firstComponentBytes.map(asciiLowercased), as: UTF8.self)
            if firmlinkedRoots.contains(firstComponent) {
                bytes.removeFirst(prefix.count)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
    }

    /// The folder holding `path`: "/a" for "/a/b", "/" for "/a", nil for "/".
    static func parent(of path: String) -> String? {
        guard path != "/", let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return nil }
        if slash == path.utf8.startIndex { return "/" }
        return String(path[..<slash])
    }

    /// The last component, byte for byte, preserving exact case and Unicode normalisation.
    static func lastComponent(of path: String) -> String {
        String(decoding: path.utf8.split(separator: UInt8(ascii: "/")).last ?? [], as: UTF8.self)
    }

    /// Every folder above `path`, nearest first, up to "/".
    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var current = path
        while let parent = parent(of: current) {
            result.append(parent)
            current = parent
        }
        return result
    }

    /// True if `path` is inside a Trash directory.
    static func isInTrash(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// `path` is `ancestor` or below it, byte for byte and by whole path components.
    static func isAtOrInside(_ path: String, _ ancestor: String) -> Bool {
        let pathBytes = path.utf8
        let ancestorBytes = ancestor.utf8
        guard pathBytes.starts(with: ancestorBytes) else { return false }
        if pathBytes.count == ancestorBytes.count { return true }
        if ancestorBytes.last == UInt8(ascii: "/") { return true }
        return pathBytes.dropFirst(ancestorBytes.count).first == UInt8(ascii: "/")
    }

    /// Case-insensitive whole-component containment check (for privacy paths on APFS).
    static func isAtOrInsideCaseInsensitive(_ path: String, _ ancestor: String) -> Bool {
        isAtOrInside(normalised(path).lowercased(), normalised(ancestor).lowercased())
    }
}
