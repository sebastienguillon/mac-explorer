import Foundation
import os

/// Launch options and well-known paths.
///
/// Options use the standard `-Key value` argument form. They are read from the argument
/// domain only, so nothing is ever written to the preferences file.
///
/// Not tied to the main actor: background work (the protected-locations table, folder sizes)
/// reads it too, and `UserDefaults` and `ProcessInfo` are safe from any thread.
nonisolated enum AppEnvironment {
    static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// `-MXScript "open /a; layout thumbnails; snap /x/a.png; quit"` drives offscreen windows
    /// for verification runs. Nothing appears on screen and nothing is persisted outside
    /// `-MXDataDirectory`. See `ScriptRunner`.
    static let script: String? = argument("MXScript")

    /// `-MXOpenFolder /path` opens the first window on that folder instead of the home folder
    /// (not in scripted runs, whose script opens its folders).
    static let openFolder: String? = argument("MXOpenFolder")

    /// `-MXDataDirectory /path` keeps the settings database somewhere else (tests, scripts).
    static let dataDirectoryOverride: String? = argument("MXDataDirectory")

    /// `-MXFinderViewDefaults none` ignores Finder's default view options, so a verification
    /// run's output does not depend on the Mac it runs on.
    static let finderViewDefaultsOverride: String? = argument("MXFinderViewDefaults")

    /// `-MXProtectedHome /path` (scripted runs only): the home folder the protected-locations
    /// table is built for, so privacy checks run against a fake home, never the real one.
    static let protectedHomeOverride: String? = argument("MXProtectedHome")

    /// `-MXFeedRoot /path` (scripted runs): the feed (rule B18) follows only volumes mounted
    /// inside it. A scripted run without it follows none, so it never streams a volume it did
    /// not make.
    static let feedRoot: String? = argument("MXFeedRoot")

    static var isScripted: Bool { script != nil }

    /// Finder's default view options, read-only, as the fallback below the app's own defaults.
    static func finderViewDefaults() -> ViewDefaults {
        finderViewDefaultsOverride == "none" ? ViewDefaults() : FinderViewDefaults.read()
    }

    /// The canonical home folder privacy rules apply to.
    static func protectedHome() -> String {
        if isScripted, let protectedHomeOverride { return canonical(protectedHomeOverride) }
        return canonical(NSHomeDirectory())
    }

    /// The home folder windows open on, fall back to when the folder asked for cannot be shown,
    /// and show for Go ▸ Home. A scripted run never lists the real one: its home is the fake
    /// home given with `-MXProtectedHome`, and without one it has none, so a window lists
    /// nothing until the script opens a folder. Nil only then.
    static func browsingHome() -> URL? {
        browsingHome(isScripted: isScripted, protectedHomeOverride: protectedHomeOverride)
    }

    /// `browsingHome()` for the given launch options (tests check the scripted rule with them).
    static func browsingHome(isScripted: Bool, protectedHomeOverride: String?) -> URL? {
        guard isScripted else { return FileManager.default.homeDirectoryForCurrentUser }
        return protectedHomeOverride.map { URL(fileURLWithPath: canonical($0), isDirectory: true) }
    }

    static func dataDirectory() throws -> URL {
        if let dataDirectoryOverride {
            return URL(fileURLWithPath: dataDirectoryOverride, isDirectory: true)
        }
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return support.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "com.sebastienguillon.MacExplorer", isDirectory: true)
    }

    /// Where the folder-size cache is kept: the data directory override (tests, scripts), else
    /// `~/Library/Caches/<bundle id>` (a cache: purgeable, never backed up). Nil for a scripted
    /// run given no data directory: its sizes are kept in memory, never next to the user's own.
    static func cacheDirectory() -> URL? {
        if let dataDirectoryOverride { return URL(fileURLWithPath: dataDirectoryOverride, isDirectory: true) }
        if isScripted { return nil }
        guard
            let caches = try? FileManager.default.url(
                for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        else { return nil }
        return caches.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "com.sebastienguillon.MacExplorer", isDirectory: true)
    }

    private static func argument(_ key: String) -> String? {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? String
    }

    /// `realpath(3)`: real case, links resolved (/tmp → /private/tmp). A path that does not
    /// exist is only normalised.
    private static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return FolderPath.normalised(path) }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

nonisolated enum Log {
    static let app = Logger(subsystem: "com.sebastienguillon.MacExplorer", category: "app")
    static let settings = Logger(subsystem: "com.sebastienguillon.MacExplorer", category: "settings")
    static let files = Logger(subsystem: "com.sebastienguillon.MacExplorer", category: "files")
}
