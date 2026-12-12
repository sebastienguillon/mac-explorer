import AppKit
import os

/// Discovers installed macOS terminal apps and opens folders in the user's preferred terminal
/// using standard `NSWorkspace` APIs (no shell scripts or AppleScript).
@MainActor enum TerminalLauncher {
    struct AppChoice: Equatable, Sendable {
        let name: String
        let bundleIdentifier: String?
        let url: URL
    }

    /// Well-known macOS terminal emulators checked via Launch Services.
    static let knownBundleIdentifiers: [String] = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable",
        "com.github.wez.wezterm",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "co.zeit.hyper",
        "com.raphaelamorim.rio",
    ]

    /// Returns installed terminal applications in preference order, plus any custom terminal
    /// currently configured in `preferences` if it exists on disk.
    static func availableTerminals(preferences: AppPreferences) -> [AppChoice] {
        var choices: [AppChoice] = []
        var seenPaths: Set<String> = []

        for bundleID in knownBundleIdentifiers {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { continue }
            let path = url.standardizedFileURL.path
            guard seenPaths.insert(path).inserted else { continue }
            choices.append(AppChoice(name: appDisplayName(for: url), bundleIdentifier: bundleID, url: url))
        }

        if let customPath = preferences.defaultTerminalPath, !customPath.isEmpty {
            let url = URL(fileURLWithPath: customPath).standardizedFileURL
            if FileManager.default.fileExists(atPath: url.path), seenPaths.insert(url.path).inserted {
                let bundleID = Bundle(url: url)?.bundleIdentifier
                choices.append(AppChoice(name: appDisplayName(for: url), bundleIdentifier: bundleID, url: url))
            }
        }

        return choices
    }

    /// Resolves the currently configured terminal `.app` URL, falling back to macOS Terminal.app.
    static func resolvedTerminalURL(preferences: AppPreferences) -> URL? {
        if let customPath = preferences.defaultTerminalPath, !customPath.isEmpty {
            let url = URL(fileURLWithPath: customPath)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
    }

    /// Opens `folderURL` in the configured terminal via `NSWorkspace.shared.open`.
    static func openFolder(_ folderURL: URL, preferences: AppPreferences, completion: (@MainActor (Error?) -> Void)? = nil) {
        guard let appURL = resolvedTerminalURL(preferences: preferences) else {
            NSSound.beep()
            completion?(CocoaError(.fileNoSuchFile))
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([folderURL], withApplicationAt: appURL, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error {
                    Log.app.error("Failed to open terminal \(appURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                completion?(error)
            }
        }
    }

    static func appDisplayName(for url: URL) -> String {
        let name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { return String(name.dropLast(4)) }
        return name
    }
}
