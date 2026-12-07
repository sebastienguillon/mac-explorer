import Foundation

/// App-wide preferences, as opposed to per-folder view settings (`FolderSettingsStore`).
final class AppPreferences {
    static let showHiddenFilesDidChange = Notification.Name("MXShowHiddenFilesDidChange")

    private static let showHiddenFilesKey = "ShowHiddenFiles"

    /// Scripted runs keep changes in memory so they never touch the user's preferences file.
    private var volatileShowHiddenFiles: Bool?

    init() {
        // Until the user toggles it here, follow Finder's own Show Hidden Files choice.
        UserDefaults.standard.register(defaults: [Self.showHiddenFilesKey: Self.finderShowsHiddenFiles()])
    }

    /// Like Finder's ⇧⌘. this is one choice for the whole app, not a per-folder setting.
    var showHiddenFiles: Bool {
        get { volatileShowHiddenFiles ?? UserDefaults.standard.bool(forKey: Self.showHiddenFilesKey) }
        set {
            if AppEnvironment.isScripted {
                volatileShowHiddenFiles = newValue
            } else {
                UserDefaults.standard.set(newValue, forKey: Self.showHiddenFilesKey)
            }
            NotificationCenter.default.post(name: Self.showHiddenFilesDidChange, object: self)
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
