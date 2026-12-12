import AppKit
import os

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    let preferences = AppPreferences()
    private(set) var store: FolderSettingsStore?
    private(set) var storeURL: URL?
    private(set) var windowControllers: [BrowserWindowController] = []
    private(set) var loadedViewOptions: ViewOptionsPanelController?
    private(set) var settingsWindow: SettingsWindowController?
    private(set) var sizes: FolderSizeService?
    private(set) var operations: FileOperations?
    #if DEBUG
        private var scriptRunner: ScriptRunner?
    #endif

    // MARK: Launch

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.build()
        if AppEnvironment.isRunningTests || AppEnvironment.isScripted {
            NSApp.setActivationPolicy(.accessory)
        }
        if !AppEnvironment.isRunningTests {
            store = openStore()
            Self.raiseDescriptorLimit()
            sizes = FolderSizeService()
            operations = FileOperations()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeMain(_:)), name: NSWindow.didBecomeMainNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(fileOperationsDidChange(_:)), name: FileOperations.didChangeNotification, object: nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if AppEnvironment.isRunningTests { return }
        #if DEBUG
            if let script = AppEnvironment.script {
                let runner = ScriptRunner(script: script, app: self)
                scriptRunner = runner
                runner.start()
                return
            }
        #endif
        if windowControllers.isEmpty {
            let folder = AppEnvironment.openFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            openWindow(at: folder ?? Self.homeURL)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        sizes?.flush()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store, store.isWritingBatch else { return .terminateNow }
        Task {
            await store.waitUntilBatchesEnd()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag && !AppEnvironment.isScripted { openWindow(at: Self.homeURL) }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !AppEnvironment.isRunningTests, !AppEnvironment.isScripted else { return }
        openItems(urls)
    }

    private static func raiseDescriptorLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(limit.rlim_max, 8192)
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        _ = setrlimit(RLIMIT_NOFILE, &limit)
    }

    func openItems(_ urls: [URL]) {
        for window in Self.windowsToOpen(for: urls) {
            openWindow(at: window.folder, selecting: window.selection)
        }
    }

    static func windowsToOpen(for urls: [URL]) -> [(folder: URL, selection: Set<String>)] {
        var windows: [(folder: URL, selection: Set<String>)] = []
        var revealIndex: [String: Int] = [:]
        for url in urls {
            let destination =
                BrowserWindowController.destination(of: url)
                ?? .item(in: url.deletingLastPathComponent(), named: url.lastPathComponent)
            switch destination {
            case .folder(let folder):
                windows.append((folder, []))
            case .item(let folder, let name):
                let key = FolderIdentity.canonicalPath(of: folder) ?? FolderIdentity.fileSystemPath(folder)
                if let index = revealIndex[key] {
                    windows[index].selection.insert(name)
                } else {
                    revealIndex[key] = windows.count
                    windows.append((folder, [name]))
                }
            }
        }
        return windows
    }

    // MARK: Windows & Settings

    static var homeURL: URL? { AppEnvironment.browsingHome() }
    static let applicationsURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    static let utilitiesURL = URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true)

    static func standardFolder(_ directory: FileManager.SearchPathDirectory) -> URL? {
        let folder = FileManager.default.urls(for: directory, in: .userDomainMask).first
        guard AppEnvironment.isScripted else { return folder ?? homeURL }
        guard let folder, let home = homeURL else { return nil }
        return home.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
    }

    @discardableResult
    func openWindow(at folder: URL?, selecting names: Set<String> = [], offscreen: Bool = AppEnvironment.isScripted)
        -> BrowserWindowController?
    {
        guard let store else { return nil }
        let controller = BrowserWindowController(store: store, preferences: preferences, offscreen: offscreen)
        controller.sizes = sizes
        controller.operations = operations
        controller.onClose = { [weak self] closed in
            guard let self else { return }
            windowControllers.removeAll { $0 === closed }
            if loadedViewOptions?.target === closed { loadedViewOptions?.target = nil }
        }
        windowControllers.append(controller)
        let cascadeFrom = offscreen ? nil : (NSApp.keyWindow ?? NSApp.mainWindow)
        controller.open(folder: folder, selecting: names, cascadingFrom: cascadeFrom)
        return controller
    }

    @objc func newWindow(_ sender: Any?) {
        openWindow(at: Self.homeURL)
    }

    @objc func openSettings(_ sender: Any?) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(preferences: preferences)
        }
        settingsWindow?.show()
    }

    // MARK: Go menu without an open window

    @objc func goHome(_ sender: Any?) { openWindow(at: Self.homeURL) }
    @objc func goDesktop(_ sender: Any?) { openWindow(at: Self.standardFolder(.desktopDirectory)) }
    @objc func goDocuments(_ sender: Any?) { openWindow(at: Self.standardFolder(.documentDirectory)) }
    @objc func goDownloads(_ sender: Any?) { openWindow(at: Self.standardFolder(.downloadsDirectory)) }
    @objc func goApplications(_ sender: Any?) { openWindow(at: Self.applicationsURL) }
    @objc func goUtilities(_ sender: Any?) { openWindow(at: Self.utilitiesURL) }

    @objc func goToFolder(_ sender: Any?) {
        openWindow(at: Self.homeURL)?.goToFolder(sender)
    }

    @objc func toggleHiddenFiles(_ sender: Any?) {
        preferences.showHiddenFiles.toggle()
    }

    // MARK: View Options

    var viewOptions: ViewOptionsPanelController {
        if let loadedViewOptions { return loadedViewOptions }
        let panel = ViewOptionsPanelController()
        panel.target = NSApp.mainWindow?.windowController as? BrowserWindowController
        loadedViewOptions = panel
        return panel
    }

    @objc func toggleViewOptions(_ sender: Any?) {
        viewOptions.toggle()
    }

    @objc private func windowDidBecomeMain(_ notification: Notification) {
        guard let loadedViewOptions,
            let controller = (notification.object as? NSWindow)?.windowController as? BrowserWindowController
        else { return }
        loadedViewOptions.target = controller
    }

    @objc private func fileOperationsDidChange(_ notification: Notification) {
        guard let folders = notification.userInfo?["folders"] as? [String] else { return }
        for folder in folders {
            sizes?.invalidateSubtree(at: folder)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleHiddenFiles(_:)) {
            menuItem.title =
                preferences.showHiddenFiles
                ? String(localized: "Hide Hidden Files") : String(localized: "Show Hidden Files")
        }
        if menuItem.action == #selector(toggleViewOptions(_:)) {
            menuItem.title =
                loadedViewOptions?.isShown == true
                ? String(localized: "Hide View Options") : String(localized: "Show View Options")
        }
        return true
    }

    // MARK: Settings store

    private func openStore() -> FolderSettingsStore {
        let finderDefaults = AppEnvironment.finderViewDefaults()
        if AppEnvironment.isScripted && AppEnvironment.dataDirectoryOverride == nil {
            return try! FolderSettingsStore(databaseURL: nil, finderDefaults: finderDefaults)
        }
        do {
            let url = try AppEnvironment.dataDirectory().appendingPathComponent("FolderSettings.sqlite")
            let store = try FolderSettingsStore(databaseURL: url, finderDefaults: finderDefaults)
            storeURL = url
            return store
        } catch {
            Log.settings.error("Cannot open the folder settings database: \(error.localizedDescription, privacy: .public)")
            if !AppEnvironment.isScripted {
                let alert = NSAlert()
                alert.messageText = String(localized: "Folder view settings can’t be saved")
                alert.informativeText = String(
                    localized: "Choices you make in folders will be forgotten when you quit. \(error.localizedDescription)")
                alert.runModal()
            }
            return try! FolderSettingsStore(databaseURL: nil, finderDefaults: finderDefaults)
        }
    }
}
