import Foundation

/// The places macOS guards with privacy prompts or Full Disk Access, as plain path strings.
///
/// Background work (folder sizes, Apply to Subfolders, attribute reads) asks this table before
/// it opens anything, so it never makes macOS ask the user for access the user did not ask
/// for. Pure string logic: nothing here reads the disk, because looking inside a protected
/// folder (even for its display name) is what triggers the prompt.
///
/// The table needs a review at each macOS release.
nonisolated struct ProtectedLocations: Sendable {
    nonisolated enum Kind: Sendable {
        /// macOS asks the user (Desktop, Documents, Downloads, iCloud Drive, cloud providers).
        case prompting
        /// Other apps' containers: macOS asks once per app.
        case appData
        /// Full Disk Access class: reading fails with EPERM, without a prompt.
        case silent
        /// Not protected itself, but holding every app-data and Full Disk Access class, and new
        /// ones arrive with nearly every macOS release: entered only after the user opens it.
        case guarded
    }

    nonisolated struct Root: Sendable, Hashable {
        let path: String
        let kind: Kind
        let displayName: String
    }

    /// The places in the table, their components lowercased (paths compare case-insensitively:
    /// matching too much only skips more).
    private let fixed: [(components: [String], root: Root)]
    /// Folders each of whose children is a root of its own (one prompt per cloud provider,
    /// one per app container).
    private let parents: [(components: [String], path: String, kind: Kind)]
    /// Lowercased prefixes outside which no root lies, for a quick answer on most paths.
    private let prefixes: [String]

    private static let photosLibrarySuffix = ".photoslibrary"

    /// The table for the user whose home folder is `home` (scripted runs pass a fake one).
    static let current = ProtectedLocations(home: AppEnvironment.protectedHome())

    init(home: String) {
        let home = FolderPath.normalised(home)
        let realHome = NSHomeDirectory()

        func root(_ path: String, _ kind: Kind) -> Root {
            Root(path: path, kind: kind, displayName: Self.displayName(of: path, home: home, realHome: realHome))
        }
        func inHome(_ relative: String) -> String { FolderPath.child(home, relative) }

        var roots: [Root] = []
        for relative in ["Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"] {
            roots.append(root(inHome(relative), .prompting))
        }
        let containerFolders = ["Library/Containers", "Library/Group Containers", "Library/Daemon Containers"]
        for relative in containerFolders {
            roots.append(root(inHome(relative), .appData))
        }
        let silentInLibrary = [
            "Mail", "Messages", "Safari", "Cookies", "HomeKit", "Suggestions", "IdentityServices", "Biome",
            "Metadata/CoreSpotlight", "PersonalizationPortrait", "Calendars", "Reminders",
        ]
        for relative in silentInLibrary {
            roots.append(root(inHome("Library/" + relative), .silent))
        }
        let silentInApplicationSupport = [
            "AddressBook", "CallHistoryDB", "com.apple.TCC", "Knowledge", "com.apple.sharedfilelist", "FileProvider",
            "MobileSync",
        ]
        for relative in silentInApplicationSupport {
            roots.append(root(inHome("Library/Application Support/" + relative), .silent))
        }
        roots.append(root(inHome(".Trash"), .silent))
        roots.append(root("/Library/Application Support/com.apple.TCC", .silent))
        roots.append(root(inHome("Library"), .guarded))
        roots.append(root("/private/var/folders", .guarded))
        fixed = roots.map { (Self.lowercasedComponents($0.path), $0) }

        let parentFolders =
            [(inHome("Library/CloudStorage"), Kind.prompting)] + containerFolders.map { (inHome($0), Kind.appData) }
        parents = parentFolders.map { (Self.lowercasedComponents($0.0), $0.0, $0.1) }

        prefixes = [home.lowercased(), "/private/var/folders", "/library/application support/com.apple.tcc"]
    }

    /// The protected place that is `path` or holds it, the most specific one (a container
    /// rather than `~/Library`), or nil. `path` is normalised first, so firmlinked and Data
    /// volume paths, doubled slashes and a trailing slash all match.
    func root(containing path: String) -> Root? {
        let normal = FolderPath.normalised(path)
        let lowered = normal.lowercased()
        guard prefixes.contains(where: { FolderPath.isAtOrInside(lowered, $0) })
            || lowered.contains(Self.photosLibrarySuffix)
        else { return nil }

        let components = normal.split(separator: "/", omittingEmptySubsequences: true)
        let loweredComponents = components.map { $0.lowercased() }
        var best: Root?
        var bestDepth = 0
        func consider(_ root: Root, depth: Int) {
            if depth > bestDepth {
                best = root
                bestDepth = depth
            }
        }

        for entry in fixed where loweredComponents.starts(with: entry.components) {
            consider(entry.root, depth: entry.components.count)
        }
        for parent in parents
        where loweredComponents.count > parent.components.count && loweredComponents.starts(with: parent.components) {
            let child = FolderPath.child(parent.path, String(components[parent.components.count]))
            consider(
                Root(path: child, kind: parent.kind, displayName: String(components[parent.components.count])),
                depth: parent.components.count + 1)
        }
        // A Photos library anywhere is the package itself.
        if let index = loweredComponents.lastIndex(where: { $0.hasSuffix(Self.photosLibrarySuffix) }) {
            let package = "/" + components[...index].joined(separator: "/")
            consider(Root(path: package, kind: .silent, displayName: String(components[index])), depth: index + 1)
        }
        return best
    }

    /// The places of the table strictly inside `path`: for `~/Library`, the app-data, Full Disk
    /// Access and cloud places it holds. Pure string logic, case-insensitive like
    /// `root(containing:)`. (Each app's container is a place of its own too, but only once a
    /// path names it: those are not listed.)
    func roots(inside path: String) -> [Root] {
        let components = Self.lowercasedComponents(FolderPath.normalised(path))
        return fixed.filter { $0.components.count > components.count && $0.components.starts(with: components) }
            .map(\.root)
    }

    private static func lowercasedComponents(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map { $0.lowercased() }
    }

    /// Finder's name for the folder ("Bibliothèque" for Library in French) from our own table,
    /// which never looks inside the folder. A fake home's folders take the names of the real
    /// home's, so scripted runs read as the app would.
    private static func displayName(of path: String, home: String, realHome: String) -> String {
        if let name = DisplayNames.name(forPath: path) { return name }
        if FolderPath.isAtOrInside(path, home), path != home {
            let relative = String(decoding: path.utf8.dropFirst(home.utf8.count), as: UTF8.self)
            if let name = DisplayNames.name(forPath: realHome + relative) { return name }
        }
        return (path as NSString).lastPathComponent
    }
}
