import Foundation

/// App-wide user preferences (distinct from per-folder view settings in `FolderSettingsStore`).
final class AppPreferences {
    static let showHiddenFilesDidChange = Notification.Name("MXShowHiddenFilesDidChange")
    static let defaultTerminalDidChange = Notification.Name("MXDefaultTerminalDidChange")

    private static let showHiddenFilesKey = "ShowHiddenFiles"
    private static let defaultTerminalPathKey = "DefaultTerminalPath"

    private let defaults: UserDefaults
    private var volatileShowHiddenFiles: Bool?
    private var volatileTerminalPath: String??

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Self.showHiddenFilesKey: Self.finderShowsHiddenFiles()])
    }

    var showHiddenFiles: Bool {
        get { volatileShowHiddenFiles ?? defaults.bool(forKey: Self.showHiddenFilesKey) }
        set {
            if AppEnvironment.isScripted {
                volatileShowHiddenFiles = newValue
            } else {
                defaults.set(newValue, forKey: Self.showHiddenFilesKey)
            }
            NotificationCenter.default.post(name: Self.showHiddenFilesDidChange, object: self)
        }
    }

    /// Filesystem path to the user's chosen Terminal `.app` bundle, or nil to use macOS Terminal.app.
    var defaultTerminalPath: String? {
        get {
            if let volatileTerminalPath { return volatileTerminalPath }
            return defaults.string(forKey: Self.defaultTerminalPathKey)
        }
        set {
            if AppEnvironment.isScripted {
                volatileTerminalPath = .some(newValue)
            } else if let newValue, !newValue.isEmpty {
                defaults.set(newValue, forKey: Self.defaultTerminalPathKey)
            } else {
                defaults.removeObject(forKey: Self.defaultTerminalPathKey)
            }
            NotificationCenter.default.post(name: Self.defaultTerminalDidChange, object: self)
        }
    }

    private static func finderShowsHiddenFiles() -> Bool {
        let value = CFPreferencesCopyAppValue("AppleShowAllFiles" as CFString, "com.apple.finder" as CFString)
        switch value {
        case let number as NSNumber: return number.boolValue
        case let string as String: return ["1", "yes", "true"].contains(string.lowercased())
        default: return false
        }
    }
}
