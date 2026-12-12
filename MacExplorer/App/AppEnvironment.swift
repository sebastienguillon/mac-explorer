import Foundation
import os

/// Launch configuration and well-known storage paths.
///
/// Security: All test/automation CLI flags (`-MXScript`, `-MXDataDirectory`, `-MXProtectedHome`,
/// etc.) and `XCTestConfigurationFilePath` detection are compiled strictly in `#if DEBUG` builds
/// so Release binaries cannot be steered headlessly or redirected by external callers.
nonisolated enum AppEnvironment {
    #if DEBUG
        static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        static let script: String? = argument("MXScript")
        static let openFolder: String? = argument("MXOpenFolder")
        static let dataDirectoryOverride: String? = argument("MXDataDirectory")
        static let finderViewDefaultsOverride: String? = argument("MXFinderViewDefaults")
        static let protectedHomeOverride: String? = argument("MXProtectedHome")
        static var isScripted: Bool { script != nil }

        private static func argument(_ key: String) -> String? {
            UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] as? String
        }
    #else
        static let isRunningTests = false
        static let script: String? = nil
        static let openFolder: String? = nil
        static let dataDirectoryOverride: String? = nil
        static let finderViewDefaultsOverride: String? = nil
        static let protectedHomeOverride: String? = nil
        static let isScripted = false
    #endif

    static func finderViewDefaults() -> ViewDefaults {
        finderViewDefaultsOverride == "none" ? ViewDefaults() : FinderViewDefaults.read()
    }

    static func protectedHome() -> String {
        if isScripted, let protectedHomeOverride { return canonical(protectedHomeOverride) }
        return canonical(NSHomeDirectory())
    }

    static func browsingHome() -> URL? {
        browsingHome(isScripted: isScripted, protectedHomeOverride: protectedHomeOverride)
    }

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
