import Foundation

/// Absolute paths as plain strings: built, normalised and compared without touching the file
/// system. The walkers, the subfolder scanner, the file-system event mapper and the privacy
/// rules build and compare paths only through these, so a folder at the root of the startup
/// disk is "/Users", never "//Users", wherever the path comes from.
nonisolated enum FolderPath {
    private static let dataVolume = "/System/Volumes/Data"

    /// Root-aware join: `child("/", "Users") == "/Users"`, `child("/a", "b") == "/a/b"`.
    static func child(_ parent: String, _ name: String) -> String {
        parent.hasSuffix("/") ? parent + name : parent + "/" + name
    }

    /// Runs of "/" collapse to one, a trailing "/" is dropped (except for "/" itself), and a
    /// leading "/System/Volumes/Data" is stripped, so a path through the Data volume and its
    /// firmlinked form ("/Users/…") compare equal, and so do event paths such as "…/Desktop/".
    static func normalised(_ path: String) -> String {
        let slash = UInt8(ascii: "/")
        var bytes: [UInt8] = []
        bytes.reserveCapacity(path.utf8.count)
        for byte in path.utf8 where !(byte == slash && bytes.last == slash) {
            bytes.append(byte)
        }
        if bytes.count > 1, bytes.last == slash { bytes.removeLast() }
        // The Data volume's prefix, in any case: /System is the system's own, never a user folder.
        let prefix = Array(dataVolume.utf8)
        if bytes.count >= prefix.count, zip(bytes, prefix).allSatisfy({ asciiLowercased($0) == asciiLowercased($1) }) {
            if bytes.count == prefix.count { return "/" }
            if bytes[prefix.count] == slash { bytes.removeFirst(prefix.count) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
    }

    /// The folder holding `path`: "/a" for "/a/b", "/" for "/a", nil for "/" (and for a path
    /// without a "/"). `path` is expected to be normalised.
    static func parent(of path: String) -> String? {
        guard path != "/", let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return nil }
        if slash == path.utf8.startIndex { return "/" }
        return String(path[..<slash])
    }

    /// The last component, byte for byte: "c" for "/a/b/c" and for the volume-relative "b/c",
    /// "" for "/" and for "" (a volume's root). Never normalised: a name differing only in case
    /// or Unicode normalisation stays as it is.
    static func lastComponent(of path: String) -> String {
        String(decoding: path.utf8.split(separator: UInt8(ascii: "/")).last ?? [], as: UTF8.self)
    }

    /// Every folder above `path`, nearest first, up to "/": ["/a/b", "/a", "/"] for "/a/b/c".
    static func ancestors(of path: String) -> [String] {
        var result: [String] = []
        var current = path
        while let parent = parent(of: current) {
            result.append(parent)
            current = parent
        }
        return result
    }

    /// Inside a Trash: the home Trash, a volume's .Trashes, iCloud Drive's .Trash. Also for the
    /// settings store's volume-relative paths: the windows and the feed both leave a folder put
    /// in a Trash to the rules of Put Back.
    static func isInTrash(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == ".Trash" || $0 == ".Trashes" }
    }

    /// `path` is `ancestor` or below it, byte for byte and by whole components: "/a/bc" is not
    /// inside "/a/b". Both are expected to be normalised. Also used for the settings store's
    /// volume-relative paths ("a/b", "" for the volume's root), which never end in "/".
    static func isAtOrInside(_ path: String, _ ancestor: String) -> Bool {
        let pathBytes = path.utf8
        let ancestorBytes = ancestor.utf8
        guard pathBytes.starts(with: ancestorBytes) else { return false }
        if pathBytes.count == ancestorBytes.count { return true }
        // "/" holds every absolute path.
        if ancestorBytes.last == UInt8(ascii: "/") { return true }
        return pathBytes.dropFirst(ancestorBytes.count).first == UInt8(ascii: "/")
    }

    /// Where `path` goes when the folders in `moves` (each from its `old` path to its `new` one,
    /// seen together) move as one: along with the innermost of them at or above it, so two
    /// folders that swapped names each go to the other's place. Nil when none of them holds it.
    /// The settings store moves the rows of volumes keyed by path by this rule, and anything
    /// that kept such a path follows them by it.
    static func moved(_ path: String, by moves: [(old: String, new: String)]) -> String? {
        var holder: (old: String, new: String)?
        for move in moves where isAtOrInside(path, move.old) {
            if holder.map({ move.old.utf8.count > $0.old.utf8.count }) ?? true { holder = move }
        }
        guard let holder else { return nil }
        return holder.new + String(decoding: path.utf8.dropFirst(holder.old.utf8.count), as: UTF8.self)
    }

    /// Where something that stood at `path` stands after each batch of `moved(_:by:)` in turn.
    static func following(_ path: String, through batches: [[(old: String, new: String)]]) -> String {
        batches.reduce(path) { moved($0, by: $1) ?? $0 }
    }
}
