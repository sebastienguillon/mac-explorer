import Foundation
import UniformTypeIdentifiers

/// One item in a folder listing, read in the background. A value type so it can cross threads.
nonisolated struct FileEntry: Equatable, Sendable {
    let url: URL
    /// The absolute path, worked out once. Every per-row value (sizes, sort values, attributes)
    /// is keyed by it, never by the name, which repeats across folders. Root-aware: a row of
    /// "/" is "/Users", never "//Users".
    let path: String
    /// The name on disk.
    let name: String
    /// The name shown, as Finder shows it: system folders translated (Desktop → Bureau in
    /// French), a volume's root under the volume's name, and ':' on disk shown as '/'.
    let displayName: String
    /// True for folders and packages.
    let isDirectory: Bool
    let isPackage: Bool
    let isHidden: Bool
    let isSymbolicLink: Bool
    let isAlias: Bool
    /// A mount point, such as the items of /Volumes.
    let isVolume: Bool
    let modified: Date?
    let created: Date?
    /// When the item was put in this folder (nil where the volume does not record it, as FAT).
    let added: Date?
    /// The inode change time. Extended attributes (comments, last-opened dates) change it but
    /// not the modification date, so it stamps values read from them.
    let attributeModified: Date?
    /// The file-system object's identifier, to check a cached value belongs to this item.
    let fileID: UInt64?
    /// Logical size, like Finder. Nil for folders and packages ("--").
    let size: Int64?
    /// Finder's Kind column: the Launch Services kind ("Folder", "PNG image", "Alias").
    let kind: String
    /// The type Launch Services gives the item, the one Quick Look picks its thumbnailer by.
    /// It comes from the extension, and for some well-known names without one from the name:
    /// LICENSE and README are plain text, Makefile is Make source. Nil if it could not be read.
    let contentType: UTType?

    init(url: URL, values: URLResourceValues?) {
        var kinds: [String: String] = [:]
        self.init(url: url, values: values, kinds: &kinds)
    }

    /// `kinds` remembers the kind of each type of plain file, for a listing of many items.
    init(url: URL, values: URLResourceValues?, kinds: inout [String: String]) {
        self.url = url
        path = FolderIdentity.fileSystemPath(url)
        name = url.lastPathComponent
        displayName = Self.displayName(of: url, path: path, values: values)
        isDirectory = values?.isDirectory ?? false
        isPackage = values?.isPackage ?? false
        isHidden = values?.isHidden ?? url.lastPathComponent.hasPrefix(".")
        isSymbolicLink = values?.isSymbolicLink ?? false
        isAlias = (values?.isAliasFile ?? false) && !(values?.isSymbolicLink ?? false)
        isVolume = values?.isVolume ?? false
        modified = values?.contentModificationDate
        created = values?.creationDate
        added = values?.addedToDirectoryDate
        attributeModified = values?.attributeModificationDate
        fileID = values?.fileIdentifier
        size = isDirectory ? nil : values?.totalFileSize.map(Int64.init)
        kind = Self.kind(of: url, values: values, kinds: &kinds)
        contentType = values?.contentType
    }

    /// Fetched for every item whichever columns are shown (about 4 ms per 10,000 items per key).
    static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey, .isAliasFileKey, .isVolumeKey,
        .contentModificationDateKey, .creationDateKey, .totalFileSizeKey, .contentTypeKey,
        .addedToDirectoryDateKey, .attributeModificationDateKey, .fileIdentifierKey,
    ]

    /// A folder rather than a package or a file: double-clicking it browses into it.
    var isFolder: Bool { isDirectory && !isPackage }

    private static func displayName(of url: URL, path: String, values: URLResourceValues?) -> String {
        if let name = DisplayNames.name(forPath: path) { return name }
        if values?.isVolume == true,
            let name = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
        {
            return name
        }
        // Finder lets names contain '/', which is stored on disk as ':'.
        return url.lastPathComponent.replacingOccurrences(of: ":", with: "/")
    }

    /// The type's own description differs from Finder's ("text" for "Plain Text Document",
    /// "symbolic link" for "Alias"), so ask Launch Services, as Finder does. It costs more than
    /// the type, so plain files and plain folders of one type ask once (about 15 µs each, which
    /// adds up in a folder of 100,000 subfolders); packages and links can differ one by one.
    private static func kind(of url: URL, values: URLResourceValues?, kinds: inout [String: String]) -> String {
        let sharesItsTypesKind =
            values?.isPackage == false && values?.isSymbolicLink == false && values?.isAliasFile == false
        guard sharesItsTypesKind, let type = values?.contentType?.identifier else { return typeDescription(of: url) }
        if let known = kinds[type] { return known }
        let kind = typeDescription(of: url)
        kinds[type] = kind
        return kind
    }

    private static func typeDescription(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]))?.localizedTypeDescription ?? ""
    }
}

/// Names Finder shows translated for well-known folders. Our own table, so that showing a
/// name never asks the system to look inside a privacy-protected folder.
nonisolated enum DisplayNames {
    static func name(forPath path: String) -> String? {
        table[path]
    }

    private static let table: [String: String] = {
        let home = NSHomeDirectory()
        return [
            home + "/Desktop": String(localized: "Desktop"),
            home + "/Documents": String(localized: "Documents"),
            home + "/Downloads": String(localized: "Downloads"),
            home + "/Movies": String(localized: "Movies"),
            home + "/Music": String(localized: "Music"),
            home + "/Pictures": String(localized: "Pictures"),
            home + "/Public": String(localized: "Public"),
            home + "/Public/Drop Box": String(localized: "Drop Box"),
            home + "/Library": String(localized: "Library"),
            home + "/Applications": String(localized: "Applications"),
            "/Applications": String(localized: "Applications"),
            "/Applications/Utilities": String(localized: "Utilities"),
            "/Library": String(localized: "Library"),
            "/System": String(localized: "System"),
            "/Users": String(localized: "Users"),
            "/Users/Shared": String(localized: "Shared"),
        ]
    }()
}
