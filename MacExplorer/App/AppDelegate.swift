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
    /// Where the settings database is; nil while it is kept in memory.
    private(set) var storeURL: URL?
    private(set) var windowControllers: [BrowserWindowController] = []
    private var scriptRunner: ScriptRunner?
    /// View ▸ Show View Options, made the first time it is asked for.
    private(set) var loadedViewOptions: ViewOptionsPanelController?
    /// Folder sizes, shared by every window (two windows on one folder share its walk). None
    /// while running tests: they make their own.
    private(set) var sizes: FolderSizeService?
    /// Settings follow folders renamed on FAT and exFAT volumes (rule B18). None in tests, and
    /// none with a store kept in memory.
    private(set) var feeds: ListedVolumeFeeds?

    // MARK: Launch

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before any folder is found. One observer for the app: a volume can go and another
        // come with no window on either.
        for notice in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(volumesDidChange(_:)), name: notice, object: nil)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(volumeDidRename(_:)), name: NSWorkspace.didRenameVolumeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        NSApp.mainMenu = MainMenu.build()
        if AppEnvironment.isRunningTests || AppEnvironment.isScripted {
            NSApp.setActivationPolicy(.accessory)
        }
        if !AppEnvironment.isRunningTests {
            store = openStore()
            Self.raiseDescriptorLimit()
            sizes = FolderSizeService(
                cache: SQLiteSizeCache.open(in: AppEnvironment.cacheDirectory()), volatileCache: MemorySizeCache(),
                feed: FSEventsChangeFeed())
            startFeeds()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeMain(_:)), name: NSWindow.didBecomeMainNotification, object: nil)
    }

    /// A volume was mounted or unmounted: the names remembered for the folders of FAT and
    /// exFAT volumes are forgotten (`FolderSpelling`). They are remembered by device number and
    /// inode, and another volume, with other names, gets the device number of one that left
    /// and has the same small inodes [measured: known/volumes, known/stamps]. Both notices come
    /// for a volume the Finder does not show too, to an app with no window [measured:
    /// known/critic-cost-and-simplicity, `05-vfs.out`].
    @objc private func volumesDidChange(_ notification: Notification) {
        FolderSpelling.forgetAll()
        // Then the feeds: a new volume gets one, a volume gone stops its own.
        if notification.name == NSWorkspace.didMountNotification {
            feeds?.volumeMounted()
        } else {
            let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            feeds?.volumeUnmounted(at: url.map(FolderIdentity.fileSystemPath))
        }
    }

    /// A renamed volume has a new mount point: its feed starts again (from its history).
    @objc private func volumeDidRename(_ notification: Notification) {
        let old = notification.userInfo?[NSWorkspace.oldVolumeURLUserInfoKey] as? URL
        let new = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
        feeds?.volumeRenamed(from: old.map(FolderIdentity.fileSystemPath), to: new.map(FolderIdentity.fileSystemPath))
    }

    /// After a sleep a volume may have gone and come back as another device.
    @objc private func didWake(_ notification: Notification) {
        feeds?.woke()
    }

    /// Rule B18, with a store kept in a file. A scripted run follows only the volumes inside
    /// `-MXFeedRoot`, and none without it.
    private func startFeeds() {
        guard let store, store.databaseFile != nil else { return }
        let scripted = AppEnvironment.isScripted
        let root = AppEnvironment.feedRoot
        let feeds = ListedVolumeFeeds(
            store: store, admits: { ListedVolumeFeeds.admits($0, scripted: scripted, feedRoot: root) },
            flushWindows: { [weak store] volume, mount in
                guard let store else { return }
                BrowserWindowController.followNow(on: volume, mount: mount, in: store)
            })
        self.feeds = feeds
        feeds.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if AppEnvironment.isRunningTests { return }
        if let script = AppEnvironment.script {
            let runner = ScriptRunner(script: script, app: self)
            scriptRunner = runner
            runner.start()
            return
        }
        // Opening a folder from the Dock or `open -a` may already have made a window.
        if windowControllers.isEmpty {
            let folder = AppEnvironment.openFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            openWindow(at: folder ?? Self.homeURL)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// How far each watched folder was watched, so the next launch replays only what happened
    /// after (§4.6), and the last-used dates still waiting for their batch.
    func applicationWillTerminate(_ notification: Notification) {
        sizes?.flush()
        // Pending events are dropped: nothing about them is stored.
        feeds?.stop()
    }

    /// Size walks keep one descriptor per level of the folder being listed, several walks at a
    /// time: the default soft limit of 256 is raised to `min(hard, 8192)`. On failure walks that
    /// run out end as `.retryLater` and are tried again, never shown with a wrong total (D22).
    private static func raiseDescriptorLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            Log.files.error("Cannot read the descriptor limit: \(errno)")
            return
        }
        let wanted = min(limit.rlim_max, 8192)
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        if setrlimit(RLIMIT_NOFILE, &limit) != 0 {
            Log.files.error("Cannot raise the descriptor limit to \(wanted): \(errno)")
        }
    }

    /// Apply to Subfolders (or its undo) writes in one transaction, and the choices the user
    /// makes meanwhile are kept in memory until it commits. Quitting then would roll it back and
    /// lose those choices, shown as made: the app quits once it is done, a few seconds at most,
    /// while the window shows "Applying view options…".
    ///
    /// The wait runs on the main actor inside the loop AppKit runs for `.terminateLater`, so
    /// `terminate(_:)` must come from the run loop (the Quit menu item, a quit Apple event), not
    /// from inside a main-queue item such as a main-actor task: that loop cannot run main-actor
    /// work then, and the app would hang (see `ScriptRunner.quit`).
    ///
    /// The feeds of FAT and exFAT volumes keep in memory the rows windows' moves displaced, and
    /// the renames not yet planned: the app quits once they are placed, at most
    /// `ListedVolumeFeeds.quitWait` seconds later (follow re-check R6). Their streams first hand
    /// over the events fseventsd still holds.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let batch = store?.isWritingBatch == true
        let feedWork = feeds?.flushForQuit() == true
        guard batch || feedWork else { return .terminateNow }
        if batch, AppEnvironment.isScripted { ScriptRunner.say("quit: waiting for the settings batch to end") }
        Task {
            if batch, let store {
                await store.waitUntilBatchesEnd()
                if AppEnvironment.isScripted { ScriptRunner.say("quit: settings batch ended, queued choices written") }
            }
            if let feeds {
                await feeds.finish(within: ListedVolumeFeeds.quitWait)
                if AppEnvironment.isScripted { ScriptRunner.say("quit: feeds finished") }
            }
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

    /// Items opened from the Dock, Finder or `open -a`: each folder (or link or alias to one)
    /// gets a window; other items are shown selected in their folder, one window per folder
    /// whatever their number, as in Finder.
    func openItems(_ urls: [URL]) {
        for window in Self.windowsToOpen(for: urls) {
            openWindow(at: window.folder, selecting: window.selection)
        }
    }

    /// The windows `openItems` opens, in the order the items came.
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

    // MARK: Windows

    /// The home folder. In a scripted run, its fake home, or none: a script never lists the real
    /// one (see `AppEnvironment.browsingHome()`).
    static var homeURL: URL? { AppEnvironment.browsingHome() }
    static let applicationsURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    static let utilitiesURL = URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true)

    /// Desktop, Documents, Downloads (each right inside the home folder). A scripted run finds
    /// them under the same name in its fake home, and has none without one: they are
    /// privacy-protected, and a script must never list the real ones.
    static func standardFolder(_ directory: FileManager.SearchPathDirectory) -> URL? {
        let folder = FileManager.default.urls(for: directory, in: .userDomainMask).first
        guard AppEnvironment.isScripted else { return folder ?? homeURL }
        guard let folder, let home = homeURL else { return nil }
        return home.appendingPathComponent(folder.lastPathComponent, isDirectory: true)
    }

    /// Scripted runs never put a window on screen. With no folder, or one that cannot be shown,
    /// the window opens on the home folder; a scripted run without a fake home has none, and its
    /// window then lists nothing.
    @discardableResult
    func openWindow(at folder: URL?, selecting names: Set<String> = [], offscreen: Bool = AppEnvironment.isScripted)
        -> BrowserWindowController?
    {
        guard let store else { return nil }
        let controller = BrowserWindowController(store: store, preferences: preferences, offscreen: offscreen)
        controller.sizes = sizes
        controller.onClose = { [weak self] closed in
            guard let self else { return }
            windowControllers.removeAll { $0 === closed }
            // The next main window takes the panel (`windowDidBecomeMain`); until then, and
            // when no browser window is left, the panel shows nothing.
            if loadedViewOptions?.target === closed { loadedViewOptions?.target = nil }
        }
        windowControllers.append(controller)
        let cascadeFrom = offscreen ? nil : (NSApp.keyWindow ?? NSApp.mainWindow)
        controller.open(folder: folder, selecting: names, cascadingFrom: cascadeFrom)
        return controller
    }

    /// File > New Window (⌘N). Like Finder, a new window starts at the default folder.
    @objc func newWindow(_ sender: Any?) {
        openWindow(at: Self.homeURL)
    }

    // MARK: Go menu without a browser window

    // With no browser window to take them, Go menu commands open a window at that place, as
    // in Finder. A browser window, when there is one, comes first in the responder chain.

    @objc func goHome(_ sender: Any?) { openWindow(at: Self.homeURL) }
    @objc func goDesktop(_ sender: Any?) { openWindow(at: Self.standardFolder(.desktopDirectory)) }
    @objc func goDocuments(_ sender: Any?) { openWindow(at: Self.standardFolder(.documentDirectory)) }
    @objc func goDownloads(_ sender: Any?) { openWindow(at: Self.standardFolder(.downloadsDirectory)) }
    @objc func goApplications(_ sender: Any?) { openWindow(at: Self.applicationsURL) }
    @objc func goUtilities(_ sender: Any?) { openWindow(at: Self.utilitiesURL) }

    /// Go to Folder… (⇧⌘G) opens a window on the home folder, ready for a path.
    @objc func goToFolder(_ sender: Any?) {
        openWindow(at: Self.homeURL)?.goToFolder(sender)
    }

    /// View > Show/Hide Hidden Files (⇧⌘.), one choice for every window as in Finder.
    @objc func toggleHiddenFiles(_ sender: Any?) {
        preferences.showHiddenFiles.toggle()
    }

    // MARK: View Options

    /// The View Options panel, made (and pointed at the main browser window) on first use.
    var viewOptions: ViewOptionsPanelController {
        if let loadedViewOptions { return loadedViewOptions }
        let panel = ViewOptionsPanelController()
        panel.target = NSApp.mainWindow?.windowController as? BrowserWindowController
        loadedViewOptions = panel
        return panel
    }

    /// View > Show/Hide View Options (⌘J). Scripted runs never put the panel on screen.
    @objc func toggleViewOptions(_ sender: Any?) {
        viewOptions.toggle()
    }

    /// The panel shows the main browser window's folder, as Finder's does.
    @objc private func windowDidBecomeMain(_ notification: Notification) {
        guard let loadedViewOptions,
            let controller = (notification.object as? NSWindow)?.windowController as? BrowserWindowController
        else { return }
        loadedViewOptions.target = controller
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
        // Finder's defaults, read now and never copied: the fallback below the app's own.
        let finderDefaults = AppEnvironment.finderViewDefaults()
        // A scripted run given nowhere to keep settings must not touch the user's own.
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
            if AppEnvironment.isScripted {
                ScriptRunner.say("Cannot open the folder settings database: \(error.localizedDescription)")
            } else {
                let alert = NSAlert()
                alert.messageText = String(localized: "Folder view settings can’t be saved")
                alert.informativeText = String(
                    localized: "Choices you make in folders will be forgotten when you quit. \(error.localizedDescription)")
                alert.runModal()
            }
            // An in-memory database cannot fail to open; the app stays usable for this session.
            return try! FolderSettingsStore(databaseURL: nil, finderDefaults: finderDefaults)
        }
    }
}
