import Foundation

/// Locations macOS guards with TCC privacy prompts or Full Disk Access, matched purely by path
/// string so background work (folder sizes, Apply to Subfolders, metadata reads) never opens a
/// protected folder behind the user's back.
nonisolated struct ProtectedLocations: Sendable {
    nonisolated enum Kind: Sendable {
        /// macOS asks the user once per location (Desktop, Documents, Downloads, cloud providers).
        case prompting
        /// Other apps' containers or per-app data under ~/Library: macOS asks per app.
        case appData
        /// Full Disk Access class: reading fails with EPERM without prompting.
        case silent
        /// Broad system/user container directories entered only when the user explicitly browses them.
        case guarded
    }

    nonisolated struct Root: Sendable, Hashable {
        let path: String
        let kind: Kind
        let displayName: String

        /// Lowercased normalised key used for case-insensitive matching across APFS/HFS+.
        var matchKey: String { FolderPath.normalised(path).lowercased() }
    }

    private let fixed: [(components: [String], root: Root)]
    private let parents: [(components: [String], path: String, kind: Kind)]
    private let prefixes: [String]

    private static let photosLibrarySuffix = ".photoslibrary"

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

        // Per-app data directories protected by App Data TCC on modern macOS.
        let appDataParents = [
            "Library/Containers",
            "Library/Group Containers",
            "Library/Daemon Containers",
            "Library/Application Support",
            "Library/Caches",
            "Library/HTTPStorages",
            "Library/Saved Application State",
            "Library/WebKit",
        ]
        for relative in appDataParents {
            roots.append(root(inHome(relative), .appData))
        }
        roots.append(root(inHome("Library/Preferences"), .appData))

        let silentInLibrary = [
            "Accounts", "Assistant", "Biome", "Calendars", "Cookies", "CoreKnowledge", "DoNotDisturb",
            "HomeKit", "IdentityServices", "IntelligencePlatform", "Mail", "Messages",
            "Metadata/CoreSpotlight", "PersonalizationPortrait", "Reminders", "Safari",
            "ScreenTime", "StatusKit", "Suggestions", "Weather",
        ]
        for relative in silentInLibrary {
            roots.append(root(inHome("Library/" + relative), .silent))
        }
        let silentInApplicationSupport = [
            "AddressBook", "CallHistoryDB", "CloudDocs", "FaceTime", "FileProvider",
            "Knowledge", "MobileSync", "com.apple.TCC", "com.apple.sharedfilelist",
        ]
        for relative in silentInApplicationSupport {
            roots.append(root(inHome("Library/Application Support/" + relative), .silent))
        }

        roots.append(root(inHome(".Trash"), .silent))
        roots.append(root("/Library/Application Support/com.apple.TCC", .silent))
        roots.append(root(inHome("Library"), .guarded))
        let varFolders = root("/private/var/folders", .guarded)
        roots.append(varFolders)

        var fixedEntries = roots.map { (Self.lowercasedComponents($0.path), $0) }
        // `/var` is a symlink to `/private/var`: map `/var/folders` to the exact same canonical root.
        fixedEntries.append((["var", "folders"], varFolders))
        fixed = fixedEntries

        let parentFolders =
            [(inHome("Library/CloudStorage"), Kind.prompting)] + appDataParents.map { (inHome($0), Kind.appData) }
        parents = parentFolders.map { (Self.lowercasedComponents($0.0), $0.0, $0.1) }

        prefixes = [
            home.lowercased(),
            "/private/var/folders",
            "/var/folders",
            "/library/application support/com.apple.tcc",
        ]
    }

    /// The most specific protected root that is `path` or contains it, or nil.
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
            let childName = String(components[parent.components.count])
            let child = FolderPath.child(parent.path, childName)
            consider(Root(path: child, kind: parent.kind, displayName: childName), depth: parent.components.count + 1)
        }
        if let index = loweredComponents.lastIndex(where: { $0.hasSuffix(Self.photosLibrarySuffix) }) {
            let package = "/" + components[...index].joined(separator: "/")
            consider(Root(path: package, kind: .silent, displayName: String(components[index])), depth: index + 1)
        }
        return best
    }

    func roots(inside path: String) -> [Root] {
        let components = Self.lowercasedComponents(FolderPath.normalised(path))
        return fixed.filter { $0.components.count > components.count && $0.components.starts(with: components) }
            .map(\.root)
    }

    private static func lowercasedComponents(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map { $0.lowercased() }
    }

    private static func displayName(of path: String, home: String, realHome: String) -> String {
        if let name = DisplayNames.name(forPath: path) { return name }
        if FolderPath.isAtOrInside(path, home), path != home {
            let relative = String(decoding: path.utf8.dropFirst(home.utf8.count), as: UTF8.self)
            if let name = DisplayNames.name(forPath: realHome + relative) { return name }
        }
        return (path as NSString).lastPathComponent
    }
}
