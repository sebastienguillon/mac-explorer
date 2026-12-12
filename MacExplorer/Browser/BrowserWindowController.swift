import AppKit

final class BrowserWindow: NSWindow {
    /// Scripted verification windows live far off screen.
    var allowsOffscreen = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        allowsOffscreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

/// A browser window in Finder's arrangement: the sidebar runs full height; the toolbar and
/// the path row sit to its right, above the file view and the preview pane.
///
/// The window has no layout of its own. Each folder it shows brings its own view settings
/// from `FolderSettingsStore`, and what the user changes is saved for that folder only.
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation, FileAreaDelegate {
    /// What the window shows changed: its folder, that folder's settings, its rows, or an
    /// Apply to Subfolders starting or ending. The View Options panel follows it.
    static let viewStateDidChangeNotification = Notification.Name("MXBrowserViewStateDidChange")

    let store: FolderSettingsStore
    private let preferences: AppPreferences
    let isOffscreen: Bool

    let outerSplit = NSSplitViewController()
    let innerSplit = NSSplitViewController()
    let sidebar: SidebarViewController
    let fileArea: FileAreaViewController
    let preview: PreviewViewController
    let pathRow: PathRowViewController
    let sidebarItem: NSSplitViewItem
    let previewItem: NSSplitViewItem
    private var toolbarController: BrowserToolbar?
    /// True until the user has a saved preview width (checked before autosave can write one).
    private var needsDefaultPreviewWidth = true
    private var previewCollapseObservation: NSKeyValueObservation?
    private var sidebarCollapseObservation: NSKeyValueObservation?

    /// The app's folder sizes, handed to the file area (which observes its rows' sizes there).
    var sizes: FolderSizeService? {
        didSet { fileArea.sizes = sizes }
    }

    private(set) var folder: FolderIdentity?
    /// The descriptors on the shown folder and, on a volume keyed by path, on the folders above
    /// it: they follow them when they are renamed or moved. The window keeps the shown folder's
    /// when it follows it: opened again by path, it would miss a folder that moved on meanwhile.
    /// Let go with the watcher, so a volume about to be unmounted is never kept busy.
    private lazy var held = FolderAncestry { [weak self] in self?.folderContentsChanged() }
    private var history = NavigationHistory()
    private var watcher: FolderWatcher?
    /// The next look at where the shown folder is, while it seems to be on its way somewhere
    /// (`checkShownFolder`), and how many were made since the watcher last reported.
    private var folderCheck: Task<Void, Never>?
    private var folderChecks = 0
    /// A folder renamed away and straight back (`mv X X.bak; mv X.bak X`, about 1 ms) is seen
    /// in between: its watcher reports at once. It is looked at again after this long, at most
    /// `folderCheckLimit` times, before it is taken as it then appears.
    static let folderCheckDelay: Duration = .milliseconds(50)
    static let folderCheckLimit = 5
    private var isClosed = false
    var onClose: ((BrowserWindowController) -> Void)?

    /// Set while the window is given a frame for the folder it opens on: that is not a size
    /// the user chose.
    private var isPlacingWindow = false
    private var isChangingFullScreen = false
    /// A size given without a live resize (Zoom, Fill, tiling), recorded once it settles
    /// (`recordPendingSize`), and the store's `pathKeyedMoveMark` then.
    private var pendingSizeRecord: (folder: FolderIdentity, mark: Int, task: Task<Void, Never>)?
    /// Until then, size changes are AppKit's, not the user's: it fits windows to the screens
    /// when displays change.
    private var ignoreResizesUntil: ContinuousClock.Instant?
    /// A pane being shown: AppKit may widen the window to make room for it. Until the moment
    /// passes, a resize that keeps the window's height is taken for that. Zoom, Fill and tiling
    /// change the height too, and are recorded as usual.
    private var paneExpansion: (height: CGFloat, until: ContinuousClock.Instant)?

    /// Every browser window, so that windows on a volume whose settings are keyed by path can
    /// follow a rename together (`followNow`).
    private static let openControllers = NSHashTable<BrowserWindowController>.weakObjects()

    /// What a scripted run would have shown in an alert (offscreen windows show none).
    private(set) var lastAlertMessage: String?

    /// Apply to Subfolders is under way, from the click to its end: finding the subfolders, the
    /// confirmation, the write. A second one is refused all that time: View Options floats
    /// above the window's sheets, so its button could otherwise start another during the
    /// confirmation.
    private(set) var isRunningApplyToSubfolders = false {
        didSet { postViewStateChange() }
    }
    /// Batches of Apply to Subfolders (or their undo and redo) still writing.
    private var runningSubfolderBatches = 0 {
        didSet { postViewStateChange() }
    }
    var isApplyingSubfolders: Bool { runningSubfolderBatches > 0 }
    /// The scan in progress, stopped by the progress sheet's Cancel, the window closing, or its
    /// volume about to be unmounted.
    private var subfolderScan: (cancel: CancelFlag, volumeRootPath: String)?
    #if DEBUG
        /// Tests: answers the confirmation in place of the sheet, when they choose to.
        var confirmationStandIn: (@MainActor () async -> Bool)?
    #endif
    /// The last scan's result (scripts print it).
    private(set) var lastSubfolderScan: SubfolderScan?

    static let defaultFrameSize = NSSize(width: 1200, height: 740)
    private static let defaultPreviewWidth: CGFloat = 280
    private static let offscreenOrigin = NSPoint(x: -30000, y: -30000)

    init(store: FolderSettingsStore, preferences: AppPreferences, offscreen: Bool) {
        self.store = store
        self.preferences = preferences
        isOffscreen = offscreen
        let sidebar = SidebarViewController()
        let fileArea = FileAreaViewController()
        let preview = PreviewViewController()
        self.sidebar = sidebar
        self.fileArea = fileArea
        self.preview = preview
        pathRow = PathRowViewController()
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        previewItem = NSSplitViewItem(viewController: preview)

        let window = BrowserWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultFrameSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true)
        window.allowsOffscreen = offscreen
        // Never on screen, but standing in for a window the user sees: its rows are sized.
        if offscreen { fileArea.countsWindowAsSeen = true }
        super.init(window: window)
        build(window)
        Self.openControllers.add(self)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func build(_ window: NSWindow) {
        window.delegate = self
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 520, height: 320)
        window.tabbingIdentifier = "MacExplorerBrowser"

        sidebarItem.minimumThickness = 140
        sidebarItem.maximumThickness = 420
        // Keep the width the user gave it; the automatic fraction would shrink it in full screen.
        sidebarItem.preferredThicknessFraction = NSSplitViewItem.unspecifiedDimension
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)

        let fileItem = NSSplitViewItem(viewController: fileArea)
        fileItem.minimumThickness = 320
        fileItem.holdingPriority = NSLayoutConstraint.Priority(250)
        previewItem.minimumThickness = 200
        previewItem.canCollapse = true
        previewItem.holdingPriority = NSLayoutConstraint.Priority(255)
        innerSplit.addSplitViewItem(fileItem)
        innerSplit.addSplitViewItem(previewItem)

        let contentItem = NSSplitViewItem(viewController: innerSplit)
        contentItem.addTopAlignedAccessoryViewController(pathRow)
        outerSplit.addSplitViewItem(sidebarItem)
        outerSplit.addSplitViewItem(contentItem)
        if !isOffscreen {
            needsDefaultPreviewWidth =
                UserDefaults.standard.object(forKey: "NSSplitView Subview Frames BrowserPreviewSplit") == nil
            outerSplit.splitView.autosaveName = "BrowserSidebarSplit"
            innerSplit.splitView.autosaveName = "BrowserPreviewSplit"
        }
        window.contentViewController = outerSplit

        let toolbar = BrowserToolbar(owner: self, savesConfiguration: !isOffscreen)
        toolbarController = toolbar
        window.toolbar = toolbar.toolbar

        fileArea.delegate = self
        fileArea.showHiddenFiles = preferences.showHiddenFiles
        fileArea.onDisplayChange = { [weak self] in self?.postViewStateChange() }
        sidebar.onSelect = { [weak self] url in self?.sidebarChose(url) }
        pathRow.onSubmit = { [weak self] text in self?.goToTypedPath(text) }
        pathRow.onCancel = { [weak self] in self?.focusFiles() }
        // The pane can also be opened by dragging or double-clicking its divider; while it was
        // collapsed it did not follow the selection.
        previewCollapseObservation = previewItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            MainActor.assumeIsolated {
                if change.newValue == false { self?.paneWillExpand() }
                self?.updatePreview()
            }
        }
        sidebarCollapseObservation = sidebarItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            MainActor.assumeIsolated { if change.newValue == false { self?.paneWillExpand() } }
        }

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(folderSettingsDidChange(_:)), name: FolderSettingsStore.didChangeNotification,
            object: store)
        center.addObserver(
            self, selector: #selector(viewDefaultsDidChange(_:)),
            name: FolderSettingsStore.defaultsDidChangeNotification, object: store)
        center.addObserver(
            self, selector: #selector(showHiddenFilesDidChange(_:)), name: AppPreferences.showHiddenFilesDidChange,
            object: nil)
        center.addObserver(
            self, selector: #selector(screensDidChange(_:)), name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self, selector: #selector(volumeDidRename(_:)), name: NSWorkspace.didRenameVolumeNotification, object: nil)
        workspace.addObserver(
            self, selector: #selector(volumeWillUnmount(_:)), name: NSWorkspace.willUnmountNotification, object: nil)
        workspace.addObserver(
            self, selector: #selector(volumeDidUnmount(_:)), name: NSWorkspace.didUnmountNotification, object: nil)
    }

    // MARK: Opening and navigating

    /// Shows the window on `url`, at the size last used for that folder. Without a folder, or
    /// with one that does not resolve, it shows `fallback`: the home folder, which in a scripted
    /// run is the fake home or none (the window then lists nothing), never the real one.
    func open(
        folder url: URL?, selecting names: Set<String>, cascadingFrom other: NSWindow?,
        fallback: URL? = AppDelegate.homeURL
    ) {
        guard let window else { return }
        isPlacingWindow = true
        defer { isPlacingWindow = false }
        let target = url.flatMap(resolve) ?? fallback.flatMap(resolve)
        var size = Self.defaultFrameSize
        if let target {
            let saved = store.overrides(for: target)
            if let width = saved.windowWidth, let height = saved.windowHeight {
                size = NSSize(width: width, height: height)
            }
        }
        if isOffscreen {
            window.setFrame(NSRect(origin: Self.offscreenOrigin, size: size), display: false)
        } else {
            let visible = (other?.screen ?? NSScreen.main)?.visibleFrame
            if let visible {
                size.width = min(size.width, visible.width)
                size.height = min(size.height, visible.height)
            }
            window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
            if let other {
                window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: other.frame.minX, y: other.frame.maxY)))
                if let visible { window.setFrame(Self.frame(window.frame, keptInside: visible), display: false) }
            } else {
                window.center()
            }
        }
        applyDefaultPreviewWidth()
        if let target { navigate(to: target.url, selecting: names, recordHistory: false) }
        // Constraints may still adjust the frame; that is not the user's choice either.
        window.layoutIfNeeded()
        if isOffscreen {
            window.orderFrontRegardless()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        focusFiles()
    }

    /// A cascaded window that would no longer fit on the screen starts again at its top left
    /// corner, so no part of it (the status bar, the preview pane) ends up off screen.
    static func frame(_ frame: NSRect, keptInside visible: NSRect) -> NSRect {
        if visible.contains(frame) { return frame }
        return NSRect(x: visible.minX, y: visible.maxY - frame.height, width: frame.width, height: frame.height)
    }

    /// Shows `url` in this window. The folder's own settings apply before its items appear.
    @discardableResult
    func navigate(to url: URL, selecting names: Set<String> = [], recordHistory: Bool = true) -> Bool {
        guard let identity = resolve(url), Self.isDirectory(identity.url) else {
            NSSound.beep()
            return false
        }
        if recordHistory, let current = currentEntry, current.url != identity.url {
            history.visit(leaving: current)
        }
        folderChecks = 0
        show(identity, selecting: names)
        return true
    }

    /// `followingDescriptor`: `identity` is where the descriptor says the shown folder is now.
    private func show(_ identity: FolderIdentity, selecting names: Set<String>, followingDescriptor: Bool = false) {
        folder = identity
        watch(identity, keepingDescriptor: followingDescriptor)
        let settings = store.settings(for: identity)
        fileArea.show(folder: identity, settings: settings, selecting: names)
        pathRow.path = identity.path
        window?.title = identity.path
        sidebar.highlight(path: identity.path)
        updateToolbar()
        updatePreview()
        postViewStateChange()
    }

    #if DEBUG
        /// Tests: shows `identity` as given, as a window shows a folder on a volume keyed by path
        /// (FAT, exFAT, network shares), which the test machine's volumes are not.
        func show(identityForTesting identity: FolderIdentity) {
            show(identity, selecting: [])
        }

        /// Tests: what the folder's watcher reporting does.
        func folderMayHaveChangedForTesting() { folderContentsChanged() }

        /// Tests: run as the window starts watching a folder, standing in for a rename made then.
        var onWatchForTesting: ((FolderIdentity) -> Void)?

        /// Tests: every folder this window finds is taken as on a FAT or exFAT volume (keyed by
        /// path, the key spelled by the listings: `FolderIdentity.resolve(_:keyedByPath:)`), so
        /// that its renames and moves are followed as there, and what it stores is kept for its
        /// folder as there. One window's choice: tests run side by side.
        var findsFoldersKeyedByPathForTesting = false

        /// Tests: what the window holds, and the volume it reads through it as a test models it.
        var heldForTesting: FolderAncestry { held }

        /// Tests: the shown folder's volume about to be unmounted, the unmount refused for `delay`.
        func volumeWillUnmountForTesting(refusedFor delay: Duration) { letGoOfVolume(watchingAgainAfter: delay) }
    #endif

    /// The folder at `url`, as this window takes it.
    private func resolve(_ url: URL) -> FolderIdentity? {
        #if DEBUG
            return FolderIdentity.resolve(url, keyedByPath: findsFoldersKeyedByPathForTesting)
        #else
            return FolderIdentity.resolve(url)
        #endif
    }

    /// The window has a descriptor and a watcher on its folder.
    var isWatchingFolder: Bool { watcher != nil && held.shown != nil }

    /// Holds the shown folder (a folder followed to where its descriptor says keeps that
    /// descriptor) and the folders above it, and watches it. The folder is then looked at again
    /// if it is not in place: if it moved on between being found and being watched (renamed
    /// straight back, say), the watcher is on a path it has left, and only its descriptor tells.
    private func watch(_ identity: FolderIdentity, keepingDescriptor: Bool = false) {
        #if DEBUG
            onWatchForTesting?(identity)
        #endif
        folderCheck?.cancel()
        folderCheck = nil
        watcher?.stop()
        watcher = nil
        held.holdShown(identity.path, keeping: keepingDescriptor)
        held.holdAbove(identity)
        tellLetGo()
        watcher = FolderWatcher(folder: identity.url) { [weak self] in self?.folderContentsChanged() }
        if !isInPlace(identity) { scheduleFolderCheck() }
    }

    private func stopWatching() {
        folderCheck?.cancel()
        folderCheck = nil
        watcher?.stop()
        watcher = nil
        held.letGo()
        tellLetGo()
    }

    /// A sidebar click shows the place and leaves the keyboard with the files, as in Finder.
    private func sidebarChose(_ url: URL) {
        if navigate(to: url) {
            focusFiles()
        } else if let folder {
            sidebar.highlight(path: folder.path)
        }
    }

    /// Until the user resizes the preview pane (its width is then autosaved), it starts narrow
    /// so the list keeps room for its columns.
    private func applyDefaultPreviewWidth() {
        guard needsDefaultPreviewWidth else { return }
        window?.layoutIfNeeded()
        let split = innerSplit.splitView
        split.setPosition(split.bounds.width - Self.defaultPreviewWidth - split.dividerThickness, ofDividerAt: 0)
    }

    private var currentEntry: NavigationHistory.Entry? {
        folder.map { NavigationHistory.Entry(url: $0.url, selection: currentSelection) }
    }

    private var currentSelection: Set<String> { Set(fileArea.selectedNodes.map(\.name)) }

    /// The folder's watcher reported (or its volume was renamed).
    private func folderContentsChanged() {
        folderChecks = 0
        checkShownFolder()
    }

    /// Where the shown folder is now. Renamed or moved while shown, it is followed, as Finder
    /// does; deleted or moved to a Trash, the window shows the nearest enclosing folder.
    ///
    /// The watcher reports at once, also while a rename is under way: a folder renamed away and
    /// straight back (`mv X X.bak; mv X.bak X`, about 1 ms, or a folder above it) is seen gone
    /// from its path, and its descriptor names the place it is about to leave. So a place is
    /// believed only when the descriptor's folder is there (`FolderAncestry.place`), and when it
    /// is nowhere the folder is looked at again shortly before it is taken for gone. A single
    /// look left the window on the folder's parent, or on the vanished temporary path with an
    /// empty list and no watcher [review round 3, `stuck.sh` and `wabove-debug.sh`].
    private func checkShownFolder() {
        folderCheck?.cancel()
        folderCheck = nil
        guard let folder else { return }
        held.read()
        let seen = pathKeyedPlaces()
        tellGone(seen?.trashed ?? [])
        if let seen,
            seen.own.map({ !Self.sameKey($0, folder) }) == true
                || seen.above.contains(where: { !Self.sameKey($0.move.old, $0.move.new) })
        {
            Self.followNow(on: folder.key.volume, mount: folder.volumeRootPath, in: store)
            if self.folder != folder { return }
        }
        if Self.isDirectory(folder.url) { return showFolderAtItsPath(folder) }
        if let path = held.place(of: held.shown) {
            // Moved to a Trash, it is gone as far as this window is concerned.
            if FolderPath.isInTrash(path) && !FolderPath.isInTrash(folder.path) { return showNearestEnclosingFolder(of: folder) }
            if let identity = resolve(URL(fileURLWithPath: path, isDirectory: true)) {
                // Back at its path since it was looked for there, or moved.
                if Self.sameKey(identity, folder) { return showFolderAtItsPath(folder) }
                return show(identity, selecting: currentSelection, followingDescriptor: true)
            }
        }
        if scheduleFolderCheck() { return }
        // Looked for long enough: the folder as it appears now, as a single look took it.
        if let path = held.descriptorPath(of: held.shown), !FolderPath.isInTrash(path) || FolderPath.isInTrash(folder.path),
            let identity = resolve(URL(fileURLWithPath: path, isDirectory: true)),
            Self.isDirectory(identity.url)
        {
            show(identity, selecting: currentSelection)
        } else {
            showNearestEnclosingFolder(of: folder)
        }
    }

    /// The shown folder's path names a folder: the shown one, whose items may have changed, or
    /// another one (made again, swapped, or renamed with only a change of case), shown then so
    /// choices are stored for it. On a volume keyed by path nothing tells another folder there
    /// from the shown one: the descriptor is then opened on it, as on the shown folder found back
    /// with no descriptor. Left on a folder deleted there, it could follow no later rename: `rm -r
    /// X; mkdir X`, then X renamed W, left the window on X's parent and W's rows at X [fatfix
    /// round 1, `WindowFollowsItsFolderTests`; on FAT, where the new X has the deleted one's
    /// inode, fatfix round 2, `u11.sh fat`]. The watcher needs nothing: it watches the path,
    /// and goes on reporting for whatever folder is there. The folders above are held again, as
    /// they are now.
    ///
    /// The folder found again is held through what this look found (`FolderIdentity.looks`): on a
    /// FAT or exFAT volume each folder held keeps what the listing pass of its name told now.
    private func showFolderAtItsPath(_ folder: FolderIdentity) {
        let found = resolve(folder.url)
        if let identity = replacement(found, of: folder) { return show(identity, selecting: currentSelection) }
        // The same folder, by key and inode (and birth, on a FAT or exFAT volume): equal to
        // `folder`, with this look's passes.
        let looked = found ?? folder
        if held.stamp(at: folder.path) != nil && !held.holds(held.shown, at: folder.path) {
            watch(looked)
        } else {
            held.holdAbove(looked)
            tellLetGo()
        }
        fileArea.reload()
    }

    /// The folder is gone: the nearest enclosing folder that still exists.
    private func showNearestEnclosingFolder(of folder: FolderIdentity) {
        var parent = folder.url.deletingLastPathComponent()
        while !Self.isDirectory(parent), FolderIdentity.fileSystemPath(parent) != "/" {
            parent = parent.deletingLastPathComponent()
        }
        navigate(to: parent, recordHistory: false)
    }

    /// Looks at the shown folder again after `folderCheckDelay`. False when that was done
    /// `folderCheckLimit` times since the watcher last reported.
    @discardableResult
    private func scheduleFolderCheck() -> Bool {
        guard folderChecks < Self.folderCheckLimit else { return false }
        folderChecks += 1
        folderCheck?.cancel()
        folderCheck = Task { [weak self] in
            try? await Task.sleep(for: Self.folderCheckDelay)
            guard !Task.isCancelled, let self, !self.isClosed else { return }
            self.folderCheck = nil
            self.checkShownFolder()
        }
        return true
    }

    /// The folder `identity` names is at its path, and it is the one the descriptor follows.
    private func isInPlace(_ identity: FolderIdentity) -> Bool {
        guard held.shown != nil else { return Self.isDirectory(identity.url) }
        return held.holds(held.shown, at: identity.path)
            && (!identity.supportsPersistentIDs || held.stamp(at: identity.path)?.inode == identity.inode)
    }

    /// On a volume keyed by path, where the shown folder is now (nil: nowhere its descriptor
    /// proves, or in a Trash), and each folder held above it (`FolderAncestry.placed`), but
    /// one moved to a Trash: like the shown folder, it is gone, and its rows (with those of all it
    /// holds) stay at its path for Put Back. Told its move, the store sent them into the Trash,
    /// where Put Back left them [fatfix round 3 check, `trash.sh`]. The folders held that were
    /// found in a Trash so (the shown one, or one above it) are given as `trashed`: they are
    /// seen gone (`tellGone`).
    private func pathKeyedPlaces() -> (
        own: FolderIdentity?, above: [(held: FolderAncestry.Held, move: FolderAncestry.Move)], trashed: [FolderAncestry.Held]
    )? {
        guard let folder, !folder.supportsPersistentIDs else { return nil }
        var own: FolderIdentity?
        var above: [(held: FolderAncestry.Held, move: FolderAncestry.Move)] = []
        var trashed: [FolderAncestry.Held] = []
        if let shown = held.shown, let path = held.place(of: shown) {
            if !FolderPath.isInTrash(path) || FolderPath.isInTrash(folder.path) {
                own = resolve(URL(fileURLWithPath: path, isDirectory: true)).flatMap { $0.key.volume == folder.key.volume ? $0 : nil }
            } else {
                trashed.append(shown)
            }
        }
        for placed in held.placed(above: folder) {
            if !FolderPath.isInTrash(placed.move.new.path) || FolderPath.isInTrash(placed.move.old.path) {
                above.append(placed)
            } else {
                trashed.append(placed.held)
            }
        }
        return (own, above, trashed)
    }

    /// Tells the store which folders this window saw go, on a FAT or exFAT volume: those the
    /// kqueue of the descriptor held on them told deleted, and those just found in a Trash
    /// (`trashed`, from `pathKeyedPlaces`). There a row is kept for the folder it was made for,
    /// and a folder made where one was deleted, or put back from a Trash, is to the user the
    /// same folder: the store then gives the rows at and under the gone folder's key by path
    /// again (`FolderSettingsStore.foldersGone`). Not told, the folder made again was refused
    /// them as another folder, and showed the defaults. A folder replaced while no window held
    /// it is not seen gone, and is refused them: nothing proves what happened to the first one.
    /// Each folder is told once, after every read of the kqueue and before any move seen with it
    /// is told.
    private func tellGone(_ trashed: [FolderAncestry.Held]) {
        guard let folder, folder.keyedByListing, !folder.supportsPersistentIDs else { return }
        let gone = held.takeGone(shownKey: folder.key.path, trashed: trashed)
        guard !gone.isEmpty else { return }
        store.foldersGone(
            gone.map { $0.held.departure(from: FolderKey(volume: folder.key.volume, path: $0.path), mount: folder.volumeRootPath) })
    }

    /// Tells the store of the folders this window let go of on a FAT or exFAT volume away from
    /// their places, whose leaving it had not told (rule B15m, `FolderAncestry.takeLeaving`):
    /// B15's check then runs for their keys. Told at once, before the window reads the settings
    /// of what it holds now: the other of two folders listed alike was given the rows.
    private func tellLetGo() {
        let (gone, left) = held.takeLeaving()
        if !gone.isEmpty { store.foldersGone(gone) }
        if !left.isEmpty { store.foldersLeft(left) }
    }

    /// Each window sees a rename through its own watcher, at its own time. Settings keyed by
    /// path moved window by window could be overwritten by the next window's move (two windows
    /// on one folder, or on a folder and its subfolder, or on two folders that swapped names).
    /// So the first window to see a rename asks every window on the volume where its folder and
    /// the folders held above it are now; the store moves all their rows at once, and then each
    /// window shows its folder's new place (so its own watcher finds nothing left to follow), or
    /// holds the folders above it again.
    ///
    /// A folder above that moved (P renamed Q while a window shows P/a) is told too: the rows of
    /// P and of everything in it then go to Q, P/b's to Q/b, and undo and redo of Apply and
    /// Restore to Defaults find them there. Told only P/a's move, the store left P's and P/b's
    /// rows at the old paths, where a folder made later found them [fatfix round 1, `parentmove.sh
    /// fat`, `parentundo.sh fat`]. A folder that stayed is told at its own place, so it keeps its
    /// rows when a folder above it moves away around it (P renamed Q, a new P made, P/b moved
    /// back into it): they went with P to Q/b [fatfix round 3, `hbackin.sh`].
    ///
    /// The windows asked are those of the volume mounted at `mount`. Two volumes mounted at once
    /// can have one key (two exFAT volumes with one serial; two FAT volumes with one, see
    /// `FolderIdentity.volumeKey`), and their folders at one path one key. A window on the other
    /// volume's folder answered that its folder had stayed at the key the renamed one left, and
    /// the row stayed with it or went with the rename by the order of the windows.
    ///
    /// Each window asked also tells the folders it saw go (`tellGone`), all of them before the
    /// moves are told: the store forgets a gone folder at the key it had, and the rows a move
    /// then brings to that key arrive as they are.
    ///
    /// On a FAT or exFAT volume each folder that left its key is told with what the window saw
    /// of it: its inode and when it was last seen there (`FolderSettingsStore.Departure`, rule
    /// B15). Whether the volume is one is told by the window's own folder: the identities of
    /// the folders above were built without looking (`FolderAncestry.placed`).
    ///
    /// The feed (rule B18) asks this before each plan, so the rows it reads are where the
    /// windows put them.
    static func followNow(on volume: String, mount: String, in store: FolderSettingsStore) {
        let seen = openControllers.allObjects.compactMap {
            window -> (
                window: BrowserWindowController, old: FolderIdentity, new: FolderIdentity?,
                above: [(held: FolderAncestry.Held, move: FolderAncestry.Move)]
            )? in
            guard !window.isClosed, window.store === store, let folder = window.folder, folder.key.volume == volume,
                folder.volumeRootPath == mount
            else { return nil }
            window.held.read()
            guard let places = window.pathKeyedPlaces() else { return nil }
            window.tellGone(places.trashed)
            return (window, folder, places.own, places.above)
        }
        var departures: [FolderSettingsStore.Departure] = []
        for s in seen where s.old.keyedByListing {
            func left(_ key: FolderKey, _ held: FolderAncestry.Held) {
                departures.append(held.departure(from: key, mount: mount))
            }
            if let new = s.new, !sameKey(new, s.old), let shown = s.window.held.shown { left(s.old.key, shown) }
            for above in s.above where !sameKey(above.move.old, above.move.new) { left(above.move.old.key, above.held) }
        }
        store.foldersMoved(
            FolderAncestry.gathered(own: seen.compactMap { s in s.new.map { (s.old, $0) } }, above: seen.flatMap { $0.above.map(\.move) }),
            seen: departures)
        for s in seen {
            guard let new = s.new, !sameKey(new, s.old) else {
                s.window.held.holdAbove(s.old)
                s.window.tellLetGo()
                continue
            }
            // As on other volumes: where another folder now stands at the old path, the window
            // shows that one; otherwise it follows its folder. Its own folder back there already
            // is no other folder: it is followed, and found back by the look its watch takes.
            let window = s.window
            let occupant =
                isDirectory(s.old.url) && !window.held.holds(window.held.shown, at: s.old.path) ? window.resolve(s.old.url) : nil
            window.show(occupant ?? new, selecting: window.currentSelection, followingDescriptor: occupant == nil)
        }
    }

    /// The folder now at `folder`'s path (`found`, as a look resolved that path), when it is not
    /// `folder` any more. Inodes tell folders apart where they last, and on a FAT or exFAT volume
    /// (`keyedByListing`): there another inode at the same key is another folder, shown anew so
    /// that it reads and stores through its own identity. Left on the identity of the folder that
    /// stood there, the window could store nothing for it (`FolderSettingsStore.set` writes
    /// nothing through an identity whose folder was replaced).
    ///
    /// On a FAT or exFAT volume the inode alone does not prove the folder (rule (a) of the follow
    /// round's fix pass): FAT gives a folder made again where one was deleted the deleted one's
    /// inode, with another birth. Kept on the gone folder's identity, the window wrote its later
    /// choices for that folder, and the store, comparing births, refused them to the folder made
    /// again [`RemadeWhileShownTests`; the opt-in remade-while-shown test on FAT32 and FAT16].
    private func replacement(_ found: FolderIdentity?, of folder: FolderIdentity) -> FolderIdentity? {
        guard let identity = found, Self.isDirectory(identity.url) else { return nil }
        let same =
            Self.sameKey(identity, folder)
            && (identity.inode == folder.inode || !(folder.supportsPersistentIDs || folder.keyedByListing))
            && (!folder.keyedByListing
                || FolderIdentity.birthAllows(
                    identity.birth, keptAt: identity.birthOffset, folder.birth, keptAt: folder.birthOffset))
        return same ? nil : identity
    }

    /// The same key, byte for byte: String equality would hide a rename that only changes
    /// Unicode normalisation.
    private static func sameKey(_ a: FolderIdentity, _ b: FolderIdentity) -> Bool {
        a.key.volume == b.key.volume && a.key.path.utf8.elementsEqual(b.key.path.utf8)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: FolderIdentity.fileSystemPath(url), isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private func focusFiles() {
        if let responder = fileArea.preferredFirstResponder { window?.makeFirstResponder(responder) }
    }

    // MARK: Places named from outside

    /// Where an item named outside the file view (a typed path, an item opened from the Dock
    /// or Finder) is shown.
    enum Destination: Equatable {
        case folder(URL)
        case item(in: URL, named: String)
    }

    /// A folder, or a symbolic link or Finder alias to one, is browsed. Anything else is shown
    /// selected in its folder, under its name as spelled on disk. Nil when nothing is there.
    static func destination(of url: URL) -> Destination? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isAliasFileKey, .nameKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        var isFolder = values.isDirectory == true && values.isPackage != true
        var target = url
        // Resource values describe a link itself, never what it points to.
        if values.isAliasFile == true, let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI]),
            let resolvedValues = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        {
            target = resolved
            isFolder = resolvedValues.isDirectory == true && resolvedValues.isPackage != true
        }
        if isFolder { return .folder(target) }
        return .item(in: url.deletingLastPathComponent(), named: values.name ?? url.lastPathComponent)
    }

    /// A typed path, relative to `folder` unless absolute. Names may begin or end with spaces,
    /// so the text as typed is tried before the trimmed text.
    static func destination(ofTypedPath text: String, relativeTo folder: URL?) -> Destination? {
        let verbatim = text.trimmingCharacters(in: .newlines)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for candidate in verbatim == trimmed ? [trimmed] : [verbatim, trimmed] {
            let expanded = (candidate as NSString).expandingTildeInPath
            let url =
                expanded.hasPrefix("/")
                ? URL(fileURLWithPath: expanded)
                : URL(fileURLWithPath: expanded, relativeTo: folder).standardizedFileURL
            if let destination = destination(of: url) { return destination }
        }
        return nil
    }

    /// The path row's Return.
    func goToTypedPath(_ text: String) {
        guard let destination = Self.destination(ofTypedPath: text, relativeTo: folder?.url) else {
            return NSSound.beep()
        }
        let succeeded: Bool
        switch destination {
        case .folder(let url):
            succeeded = navigate(to: url)
        case .item(let parent, let name):
            // A file or a package: show it selected in its folder, as Finder's Go to Folder does.
            succeeded = navigate(to: parent, selecting: [name])
        }
        if succeeded { focusFiles() }
    }

    // MARK: Opening items

    func open(_ nodes: [FileNode]) {
        var folders: [URL] = []
        var missingOriginals: [String] = []
        for node in nodes {
            var target = node.url
            if node.entry.isAlias || node.entry.isSymbolicLink {
                // A link to nothing resolves to the missing path rather than failing.
                guard let resolved = try? URL(resolvingAliasFileAt: node.url),
                    FileManager.default.fileExists(atPath: FolderIdentity.fileSystemPath(resolved))
                else {
                    missingOriginals.append(node.displayName)
                    continue
                }
                target = resolved
            }
            let values = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if values?.isDirectory == true && values?.isPackage != true {
                folders.append(target)
            } else if !isOffscreen, !NSWorkspace.shared.open(target) {
                NSSound.beep()
            }
        }
        if let name = missingOriginals.first { showOriginalNotFound(aliasName: name) }
        guard let first = folders.first else { return }
        navigate(to: first)
        // Further folders open in their own windows, as in Finder.
        for other in folders.dropFirst() where !isOffscreen {
            (NSApp.delegate as? AppDelegate)?.openWindow(at: other)
        }
    }

    /// Finder's alert for an alias or link whose original was deleted (without its Fix Alias
    /// and Delete Alias buttons for now).
    private func showOriginalNotFound(aliasName name: String) {
        let message = String(localized: "The alias “\(name)” can’t be opened because the original item can’t be found.")
        lastAlertMessage = message
        guard !isOffscreen, let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }

    @objc func openSelection(_ sender: Any?) {
        fileArea.openSelection()
    }

    // MARK: The folder's view settings

    /// A choice the user made for this folder: recorded for the folder only (in every window,
    /// from now on), then shown. Only what changes what the folder shows is recorded: a pick of
    /// the value shown writes nothing.
    func userChanged(_ change: @escaping (inout FolderViewOverrides) -> Void) {
        guard let folder else { return }
        store.userChose(folder, change)
        applyStoredSettings()
    }

    /// The user picked a layout for this folder: it keeps it, in every window, from now on.
    func userChoseLayout(_ layout: FolderLayout) {
        userChanged { $0.layout = layout }
    }

    @objc func showAsThumbnails(_ sender: Any?) { userChoseLayout(.thumbnails) }
    @objc func showAsList(_ sender: Any?) { userChoseLayout(.list) }

    func fileArea(_ area: FileAreaViewController, userChoseSort key: SortKey, ascending: Bool) {
        userChanged {
            $0.sortKey = key
            $0.sortAscending = ascending
        }
    }

    /// The user showed or hid list columns (the header menu, View Options). Each column is a
    /// choice of its own. Hiding the sort column also sorts the folder by name, in the same
    /// change, as Finder does.
    func userSetColumns(_ changes: [(ListColumn, Bool)]) {
        let sortKey = fileArea.settings.sortKey
        userChanged { overrides in
            for (column, visible) in changes where column != .name { overrides.setColumn(column, visible: visible) }
            if changes.contains(where: { $0.0 == sortKey && !$0.1 }) {
                overrides.sortKey = .name
                overrides.sortAscending = true
            }
        }
    }

    func fileArea(_ area: FileAreaViewController, userSetColumns changes: [(ListColumn, Bool)]) {
        userSetColumns(changes)
    }

    /// Only the dragged (or fitted) columns: their neighbours and Name are not choices.
    func fileArea(_ area: FileAreaViewController, userResizedColumns widths: [ListColumn: Double]) {
        userChanged { overrides in
            for (column, width) in widths { overrides.setColumn(column, width: width) }
        }
    }

    /// The whole order, hidden columns included, once it differs from what the folder shows.
    func fileArea(_ area: FileAreaViewController, userReorderedColumns order: [String]) {
        guard order != fileArea.settings.columns.map(\.column.rawValue) else { return }
        userChanged { $0.columnOrder = order }
    }

    /// Sort By (View Options): a new key starts in its first-click direction; the current key
    /// keeps its direction. In the list layout a column must be shown to sort by it (Finder's
    /// rule), so a hidden one is shown too. In the thumbnails layout only the sort is recorded:
    /// the list's columns are not a thumbnails option.
    func userChoseSortBy(_ key: SortKey) {
        let current = fileArea.settings
        userChanged { overrides in
            if key != current.sortKey {
                overrides.sortKey = key
                overrides.sortAscending = key.initialAscending
            }
            if current.layout == .list, current.column(key)?.isVisible == false {
                overrides.setColumn(key, visible: true)
            }
        }
    }

    // MARK: View ▸ Increase / Decrease Icon Size

    /// The thumbnail sizes Increase and Decrease Icon Size step through (Finder's icon view).
    static let thumbnailSizeSteps: [Double] = [32, 48, 64, 80, 96, 128, 160, 192, 256, 320, 384, 448, 512]

    @objc func increaseIconSize(_ sender: Any?) { stepIconSize(larger: true) }
    @objc func decreaseIconSize(_ sender: Any?) { stepIconSize(larger: false) }

    /// In the list: large or small icons, recorded for the folder. In the thumbnails layout:
    /// the next or previous size, recorded as the slider records it.
    private func stepIconSize(larger: Bool) {
        guard folder != nil, let next = nextIconSize(larger: larger) else { return }
        switch next {
        case .list(let size): userChanged { $0.iconSize = size }
        case .thumbnails(let size): fileArea.userSetThumbnailSize(size, final: true)
        }
    }

    private enum IconSizeStep {
        case list(Int)
        case thumbnails(Double)
    }

    /// Nil at the limit.
    private func nextIconSize(larger: Bool) -> IconSizeStep? {
        let settings = fileArea.settings
        switch settings.layout {
        case .list:
            let size = larger ? 32 : 16
            return settings.iconSize == size ? nil : .list(size)
        case .thumbnails:
            let current = settings.thumbnailSize
            let step =
                larger
                ? Self.thumbnailSizeSteps.first { $0 > current } : Self.thumbnailSizeSteps.last { $0 < current }
            return step.map { .thumbnails($0) }
        }
    }

    // MARK: Use as Defaults / Restore to Defaults

    /// Use as Defaults: this folder's options for its layout (as shown, whoever chose them)
    /// become the app's defaults for that layout, for every folder without a choice of its own.
    /// Nothing is copied into any folder, this one included. Undoable.
    func userUsedAsDefaults() {
        guard let folder else { return }
        let scope = fileArea.settings.layout
        let previous = store.appDefaults[scope]
        let next = store.settings(for: folder).asDefaults(scope, over: previous).keeping(scope)
        guard next != previous else { return }
        setAppDefaults(next, replacing: previous, for: scope)
    }

    /// Sets the app's defaults and registers the change back (undo, then redo, symmetric).
    private func setAppDefaults(
        _ value: FolderViewOverrides, replacing previous: FolderViewOverrides, for scope: ViewOptionsScope
    ) {
        store.setAppDefaults(value, for: scope)
        guard let undoManager = window?.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { controller in
            controller.setAppDefaults(previous, replacing: value, for: scope)
        }
        undoManager.setActionName(String(localized: "Use as Defaults"))
    }

    /// Restore to Defaults: this folder's own choices among its layout's options are removed, so
    /// it follows the defaults again, including later changes to them. Its layout and window size
    /// stay. Undoable.
    func userRestoredDefaults() {
        guard let folder else { return }
        restoreDefaults(of: folder, scope: fileArea.settings.layout)
    }

    /// The undo and the redo find the folder where it is when they run (`folder(_:followedSince:)`):
    /// it may have been renamed or moved since, and its choices must not land at its old name.
    /// One deleted since gets nothing back.
    private func restoreDefaults(of folder: FolderIdentity, scope: ViewOptionsScope) {
        let previous = store.overrides(for: folder)
        guard previous.hasChoices(in: scope) else { return }
        // The store tells every window showing the folder, this one included.
        store.update(folder) { $0 = $0.restoring(scope) }
        guard let undoManager = window?.undoManager else { return }
        let mark = store.pathKeyedMoveMark
        undoManager.registerUndo(withTarget: self) { controller in
            guard let folder = controller.store.folder(folder, followedSince: mark) else { return }
            // Only that scope's choices come back: choices made since outside it stay.
            controller.store.update(folder) { $0 = $0.replacingScope(scope, from: previous) }
            let mark = controller.store.pathKeyedMoveMark
            controller.window?.undoManager?.registerUndo(withTarget: controller) { controller in
                guard let folder = controller.store.folder(folder, followedSince: mark) else { return }
                controller.restoreDefaults(of: folder, scope: scope)
            }
            controller.window?.undoManager?.setActionName(String(localized: "Restore to Defaults"))
        }
        undoManager.setActionName(String(localized: "Restore to Defaults"))
    }

    // MARK: Apply to Subfolders

    /// How Apply to Subfolders ended.
    enum SubfolderApplyOutcome {
        case unavailable
        case cancelled
        case noSubfolders
        case declined
        case applied(ApplyRecord)
        case failed(any Error)
    }

    /// Apply to Subfolders…: finds the subfolders (with a progress sheet and Cancel), asks for
    /// confirmation with their number, then gives every one exactly this folder's own view
    /// options, in the background. Undoable. `answer` stands for the confirmation's button in
    /// offscreen windows, which show no sheet (no answer: Cancel).
    @discardableResult
    func applyViewOptionsToSubfolders(answer: Bool? = nil) async -> SubfolderApplyOutcome {
        guard let folder, !isRunningApplyToSubfolders, !isApplyingSubfolders else { return .unavailable }
        isRunningApplyToSubfolders = true
        defer { isRunningApplyToSubfolders = false }
        let cancel = CancelFlag()
        let found = ProgressCounter()
        subfolderScan = (cancel, folder.volumeRootPath)
        let progress = beginProgressSheet(String(localized: "Finding subfolders…"), counter: found, cancel: cancel)
        let policy = PrivacyPolicy(
            locations: .current, context: folder.path,
            grantedRoots: PrivacyGrants.shared.grantedRoots(ofKind: .prompting))
        let includeHidden = preferences.showHiddenFiles
        // The scan blocks its threads on file-system calls, so it runs on Dispatch's threads,
        // not Swift's cooperative ones.
        let scan = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: SubfolderScanner.scan(
                        source: folder, includeHidden: includeHidden, policy: policy, cancel: cancel, found: found))
            }
        }
        progress?.end()
        subfolderScan = nil
        lastSubfolderScan = scan
        guard let scan, !isClosed else { return .cancelled }

        guard !scan.targets.isEmpty else {
            await showAlert(String(localized: "This folder has no subfolders."), buttons: [String(localized: "OK")])
            return .noSubfolders
        }
        let text = Self.confirmation(for: scan)
        let confirmed: Bool
        #if DEBUG
            let standIn = confirmationStandIn
        #else
            let standIn: (@MainActor () async -> Bool)? = nil
        #endif
        if let standIn {
            lastAlertMessage = text.message + " " + text.informative
            confirmed = await standIn()
        } else if isOffscreen {
            lastAlertMessage = text.message + " " + text.informative
            confirmed = answer ?? false
        } else {
            confirmed =
                await showAlert(
                    text.message, informative: text.informative,
                    buttons: [String(localized: "Apply"), String(localized: "Cancel")]) == .alertFirstButtonReturn
        }
        guard confirmed, !isClosed else { return .declined }

        // What the folder has now is what the user just confirmed.
        let source = store.overrides(for: folder)
        let batch = AppliedBatch()
        let outcome = await runSubfolderBatch(String(localized: "Applying view options…")) {
            try await self.store.applyViewOptions(source, to: scan.targets, on: folder)
        }
        switch outcome {
        case .success(let record):
            batch.record = record
            registerUndo(of: batch, alone: true)
            return .applied(record)
        case .failure(let error):
            await showApplyError(error)
            return .failed(error)
        }
    }

    /// An Apply (or its redo) and what it wrote, once known.
    private final class AppliedBatch {
        var record: ApplyRecord?
        /// A redo still writing: its record once it is done.
        var pending: Task<ApplyRecord?, Never>?
    }

    /// Undo and redo write in the background too. Each registers its opposite at once, as the
    /// undo manager expects, with what it will have written.
    ///
    /// `alone`: registered when the write ends, outside any event. The undo manager closes the
    /// group it opens automatically only at the end of the next event, so the next action the
    /// user makes would join Apply's group and one ⌘Z would undo both [measured:
    /// `wp3-spike/undo`]. A group of its own keeps Apply a separate step.
    private func registerUndo(of batch: AppliedBatch, alone: Bool = false) {
        guard let undoManager = window?.undoManager else { return }
        let groupsByEvent = undoManager.groupsByEvent
        if alone {
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
        }
        undoManager.registerUndo(withTarget: self) { controller in controller.undoApply(batch) }
        undoManager.setActionName(String(localized: "Apply to Subfolders"))
        if alone {
            undoManager.endUndoGrouping()
            undoManager.groupsByEvent = groupsByEvent
        }
    }

    private func undoApply(_ batch: AppliedBatch) {
        if let undoManager = window?.undoManager {
            undoManager.registerUndo(withTarget: self) { controller in controller.redoApply(batch) }
            undoManager.setActionName(String(localized: "Apply to Subfolders"))
        }
        // Busy from now, not only once the write starts: scripts and tests wait for it.
        runningSubfolderBatches += 1
        Task {
            defer { self.runningSubfolderBatches -= 1 }
            // A redo still writing finishes first (the store runs one batch at a time).
            guard let record = await self.waitForRecord(of: batch) else { return }
            let outcome = await self.runSubfolderBatch(nil) { try await self.store.revert(record) }
            if case .failure(let error) = outcome { await self.showApplyError(error) }
        }
    }

    private func redoApply(_ previous: AppliedBatch) {
        let batch = AppliedBatch()
        runningSubfolderBatches += 1
        batch.pending = Task {
            defer { self.runningSubfolderBatches -= 1 }
            guard let record = await self.waitForRecord(of: previous) else { return nil }
            // The same subfolders, where those keyed by path were renamed or moved since.
            let outcome = await self.runSubfolderBatch(String(localized: "Applying view options…")) {
                try await self.store.reapply(record)
            }
            switch outcome {
            case .success(let record): return record
            case .failure(let error):
                await self.showApplyError(error)
                return nil
            }
        }
        registerUndo(of: batch)
    }

    private func waitForRecord(of batch: AppliedBatch) async -> ApplyRecord? {
        if let record = batch.record { return record }
        let record = await batch.pending?.value
        batch.record = record
        return record
    }

    /// Runs one write of Apply (or its undo), with the "Applying…" sheet when it has a title.
    private func runSubfolderBatch<Value>(_ title: String?, _ work: () async throws -> Value) async
        -> Result<Value, any Error>
    {
        runningSubfolderBatches += 1
        defer { runningSubfolderBatches -= 1 }
        let progress = title.flatMap { beginProgressSheet($0, counter: nil, cancel: nil) }
        defer { progress?.end() }
        do {
            return .success(try await work())
        } catch {
            return .failure(error)
        }
    }

    private func showApplyError(_ error: any Error) async {
        await showAlert(
            String(localized: "The view options couldn’t be applied to the subfolders."),
            informative: error.localizedDescription, buttons: [String(localized: "OK")])
    }

    /// The confirmation's text: the count, what Apply does, the protected places left out and,
    /// for a very large tree, how much the settings file grows.
    static func confirmation(for scan: SubfolderScan, locale: Locale = .autoupdatingCurrent) -> (
        message: String, informative: String
    ) {
        let count = scan.targets.count
        let message = localized("Apply this folder’s view options to its \(count) subfolders?", locale: locale)
        var lines = [
            localized(
                "Subfolders that have their own view options will lose them. Folders created later will use the defaults. Window sizes don’t change.",
                locale: locale)
        ]
        if !scan.skipped.isEmpty {
            let names = skippedNames(scan.skipped.map(\.displayName), locale: locale)
            lines.append(localized("These folders and their contents aren’t changed: \(names).", locale: locale))
        }
        if count > largeApplyThreshold {
            // Every target is counted as a new row: the estimate errs on the large side.
            let growth = (Int64(count) * bytesPerAppliedRow).formatted(.byteCount(style: .file).locale(locale))
            lines.append(localized("The settings file will grow by about \(growth).", locale: locale))
        }
        return (message, lines.joined(separator: "\n\n"))
    }

    /// Above this many subfolders the confirmation says how much the settings file grows.
    static let largeApplyThreshold = 50_000
    /// A new settings row on a deep tree with a typical source (measured on 200,000 rows).
    static let bytesPerAppliedRow: Int64 = 389

    /// "Desktop, Documents and Library". Beyond four, the first three are named, followed by
    /// "N other folders".
    static func skippedNames(_ names: [String], locale: Locale = .autoupdatingCurrent) -> String {
        var items = names
        if names.count > 4 {
            items = Array(names.prefix(3)) + [localized("\(names.count - 3) other folders", locale: locale)]
        }
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: items) ?? items.joined(separator: ", ")
    }

    /// A string of the catalog in `locale`'s language (tests check the French wording).
    private static func localized(_ resource: LocalizedStringResource, locale: Locale) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }

    // MARK: Sheets

    /// A sheet showing work in progress, with a live count and Cancel when given. Offscreen
    /// windows show none.
    private func beginProgressSheet(_ title: String, counter: ProgressCounter?, cancel: CancelFlag?)
        -> ProgressSheet?
    {
        guard !isOffscreen, let window else { return nil }
        let sheet = ProgressSheet(title: title, counter: counter, cancel: cancel)
        window.beginSheet(sheet.window)
        return sheet
    }

    /// An alert as a sheet; offscreen, only remembered for scripts (and answered with the
    /// last button, Cancel or OK).
    @discardableResult
    private func showAlert(_ message: String, informative: String? = nil, buttons: [String]) async
        -> NSApplication.ModalResponse
    {
        lastAlertMessage = [message, informative].compactMap(\.self).joined(separator: " ")
        guard !isOffscreen, let window else { return .alertSecondButtonReturn }
        let alert = NSAlert()
        alert.messageText = message
        if let informative { alert.informativeText = informative }
        for title in buttons { alert.addButton(withTitle: title) }
        return await alert.beginSheetModal(for: window)
    }

    func fileArea(_ area: FileAreaViewController, userChoseThumbnailSize size: Double) {
        guard let folder else { return }
        // Compared with what the store resolves: the file area already shows `size`.
        store.userChose(folder) { $0.thumbnailSize = size }
    }

    func fileArea(_ area: FileAreaViewController, open nodes: [FileNode]) {
        open(nodes)
    }

    func fileAreaSelectionDidChange(_ area: FileAreaViewController) {
        updatePreview()
    }

    /// Another window (or this one) changed a folder's choices. A notification without a key
    /// means any folder may have changed (Apply to Subfolders and its undo).
    @objc private func folderSettingsDidChange(_ notification: Notification) {
        guard FolderSettingsStore.change(notification, concerns: folder) else { return }
        applyStoredSettings()
    }

    /// The defaults changed: a folder without its own choice for an option follows at once.
    @objc private func viewDefaultsDidChange(_ notification: Notification) {
        applyStoredSettings()
    }

    private func applyStoredSettings() {
        guard let folder else { return }
        fileArea.apply(settings: store.settings(for: folder))
        updateToolbar()
        postViewStateChange()
    }

    private func postViewStateChange() {
        NotificationCenter.default.post(name: Self.viewStateDidChangeNotification, object: self)
    }

    private func updateToolbar() {
        toolbarController?.update(
            layout: fileArea.settings.layout, canGoBack: history.canGoBack, canGoForward: history.canGoForward)
    }

    @objc private func showHiddenFilesDidChange(_ notification: Notification) {
        fileArea.showHiddenFiles = preferences.showHiddenFiles
    }

    // MARK: Go menu

    @objc func goBack(_ sender: Any?) { stepThroughHistory(forward: false) }
    @objc func goForward(_ sender: Any?) { stepThroughHistory(forward: true) }

    /// History changes only when the folder can be shown. One that no longer exists is
    /// dropped from it, with a beep.
    private func stepThroughHistory(forward: Bool) {
        guard let current = currentEntry else { return }
        let saved = history
        guard let target = forward ? history.goForward(from: current) : history.goBack(from: current) else { return }
        if !navigate(to: target.url, selecting: target.selection, recordHistory: false) {
            history = saved
            if forward { history.dropForward() } else { history.dropBack() }
            updateToolbar()
        }
    }

    @objc func goToEnclosingFolder(_ sender: Any?) {
        guard let folder, folder.path != "/" else { return NSSound.beep() }
        navigate(to: folder.url.deletingLastPathComponent(), selecting: [folder.url.lastPathComponent])
    }

    @objc func goHome(_ sender: Any?) { go(to: AppDelegate.homeURL) }
    @objc func goDesktop(_ sender: Any?) { go(to: AppDelegate.standardFolder(.desktopDirectory)) }
    @objc func goDocuments(_ sender: Any?) { go(to: AppDelegate.standardFolder(.documentDirectory)) }
    @objc func goDownloads(_ sender: Any?) { go(to: AppDelegate.standardFolder(.downloadsDirectory)) }
    @objc func goApplications(_ sender: Any?) { navigate(to: AppDelegate.applicationsURL) }
    @objc func goUtilities(_ sender: Any?) { navigate(to: AppDelegate.utilitiesURL) }

    /// The home folder or a folder in it, which a scripted run without a fake home does not
    /// have: then a beep, as for any folder that cannot be shown.
    private func go(to url: URL?) {
        if let url { navigate(to: url) } else { NSSound.beep() }
    }

    @objc func goToFolder(_ sender: Any?) {
        pathRow.focus()
    }

    // MARK: Panes

    @objc func togglePreviewPane(_ sender: Any?) {
        setPreviewVisible(previewItem.isCollapsed, animated: !isOffscreen)
    }

    func setPreviewVisible(_ visible: Bool, animated: Bool = false) {
        if visible && previewItem.isCollapsed { paneWillExpand() }
        if animated {
            previewItem.animator().isCollapsed = !visible
        } else {
            previewItem.isCollapsed = !visible
        }
        if visible { preview.show(selection: fileArea.selectedNodes, folder: fileArea.rootNode) }
    }

    func setSidebarVisible(_ visible: Bool) {
        if visible && sidebarItem.isCollapsed { paneWillExpand() }
        sidebarItem.isCollapsed = !visible
    }

    /// Reaches the split view controller even when nothing inside the window has focus.
    @objc func toggleSidebar(_ sender: Any?) {
        if sidebarItem.isCollapsed { paneWillExpand() }
        outerSplit.toggleSidebar(sender)
    }

    private func updatePreview() {
        guard !previewItem.isCollapsed else { return }
        preview.show(selection: fileArea.selectedNodes, folder: fileArea.rootNode)
    }

    // MARK: Menus and window

    /// True while the path row is being typed in.
    var isEditingPath: Bool {
        guard let editor = pathRow.field.currentEditor() else { return false }
        return window?.firstResponder === editor
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        switch action {
        case #selector(goBack(_:)):
            return history.canGoBack
        case #selector(goForward(_:)):
            return history.canGoForward
        case #selector(goToEnclosingFolder(_:)):
            // In the path row ⌘↑ moves to the start of the text.
            return !isEditingPath && folder.map { $0.path != "/" } ?? false
        case #selector(showAsThumbnails(_:)):
            menuItem.state = fileArea.settings.layout == .thumbnails ? .on : .off
            return folder != nil
        case #selector(showAsList(_:)):
            menuItem.state = fileArea.settings.layout == .list ? .on : .off
            return folder != nil
        case #selector(increaseIconSize(_:)):
            return folder != nil && nextIconSize(larger: true) != nil
        case #selector(decreaseIconSize(_:)):
            return folder != nil && nextIconSize(larger: false) != nil
        case #selector(togglePreviewPane(_:)):
            menuItem.title =
                previewItem.isCollapsed ? String(localized: "Show Preview") : String(localized: "Hide Preview")
            return true
        case #selector(toggleSidebar(_:)):
            return outerSplit.validateUserInterfaceItem(menuItem)
        case #selector(openSelection(_:)):
            // In the path row ⌘↓ moves to the end of the text; File > Open (⌘O) still opens.
            if isEditingPath && menuItem.keyEquivalent == MainMenu.downArrow { return false }
            return !fileArea.selectedNodes.isEmpty
        default:
            return true
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let folder else { return }
        pendingSizeRecord?.task.cancel()
        pendingSizeRecord = nil
        recordWindowSize(for: folder)
    }

    /// Zoom, Fill and the system's tiling resize the window without a live resize. Frames set
    /// for opening a folder, and full screen, are not the user's choice of size.
    func windowDidResize(_ notification: Notification) {
        guard let folder, let window, !window.inLiveResize, !isPlacingWindow, !isChangingFullScreen else { return }
        if let until = ignoreResizesUntil, ContinuousClock.now < until { return }
        if let expansion = paneExpansion, ContinuousClock.now < expansion.until {
            if window.frame.height == expansion.height { return }
            paneExpansion = nil
        }
        pendingSizeRecord?.task.cancel()
        // An animated zoom resizes many times; the size it ends with is the one kept.
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.recordPendingSize()
        }
        pendingSizeRecord = (folder, store.pathKeyedMoveMark, task)
    }

    private func ignoreResizesForAMoment() {
        pendingSizeRecord?.task.cancel()
        pendingSizeRecord = nil
        ignoreResizesUntil = .now + .seconds(1)
    }

    /// A size the user just gave (Zoom, Fill) is kept before the pane widens the window.
    private func paneWillExpand() {
        guard let window else { return }
        recordPendingSize()
        paneExpansion = (window.frame.height, .now + .seconds(1))
    }

    @objc private func screensDidChange(_ notification: Notification) {
        ignoreResizesForAMoment()
    }

    /// For the folder shown when the size was given, where it is now: renamed or moved since, it
    /// is followed; deleted, it gets nothing.
    private func recordPendingSize() {
        guard let pending = pendingSizeRecord else { return }
        pending.task.cancel()
        pendingSizeRecord = nil
        if let folder = store.folder(pending.folder, followedSince: pending.mark) { recordWindowSize(for: folder) }
    }

    /// A new window on this folder opens at this size again (as in Finder).
    private func recordWindowSize(for folder: FolderIdentity) {
        guard let window, !window.styleMask.contains(.fullScreen), !isChangingFullScreen else { return }
        let size = window.frame.size
        store.update(folder) {
            $0.windowWidth = size.width.rounded()
            $0.windowHeight = size.height.rounded()
        }
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        isChangingFullScreen = true
        pendingSizeRecord?.task.cancel()
        pendingSizeRecord = nil
    }

    func windowDidEnterFullScreen(_ notification: Notification) { isChangingFullScreen = false }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { isChangingFullScreen = false }
    func windowWillExitFullScreen(_ notification: Notification) { isChangingFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { isChangingFullScreen = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { isChangingFullScreen = false }

    func windowWillClose(_ notification: Notification) {
        recordPendingSize()
        isClosed = true
        subfolderScan?.cancel.set()
        // Walks only this window wanted stop now, not after a grace period.
        fileArea.stopSizing()
        window?.undoManager?.removeAllActions(withTarget: self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        previewCollapseObservation?.invalidate()
        previewCollapseObservation = nil
        sidebarCollapseObservation?.invalidate()
        sidebarCollapseObservation = nil
        stopWatching()
        Self.openControllers.remove(self)
        onClose?(self)
    }

    // MARK: Volumes

    /// Lets go of the volume before it is unmounted, so this window never keeps it busy.
    @objc private func volumeWillUnmount(_ notification: Notification) {
        guard let volume = Self.volumePath(of: notification) else { return }
        // A scan for Apply to Subfolders walks only its source's volume; it stops at once (its
        // folders are closed within milliseconds), so it does not keep the volume busy.
        if let scan = subfolderScan, scan.volumeRootPath == volume {
            scan.cancel.set()
            if AppEnvironment.isScripted { ScriptRunner.say("scan: stopped, its volume is about to be unmounted") }
        }
        guard folder?.volumeRootPath == volume else { return }
        letGoOfVolume(watchingAgainAfter: .seconds(10))
    }

    /// Lets go of the shown folder's volume. If it is still there after `delay` (an app refused
    /// to let it go), the folder is watched again, and the folders above it held again.
    private func letGoOfVolume(watchingAgainAfter delay: Duration) {
        stopWatching()
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !self.isClosed, self.watcher == nil, let folder = self.folder, Self.isDirectory(folder.url)
            else { return }
            self.watch(folder)
            self.fileArea.reload()
        }
    }

    /// Finder closes the windows of a volume that is ejected or unmounted.
    @objc private func volumeDidUnmount(_ notification: Notification) {
        guard !isClosed, let volume = Self.volumePath(of: notification), folder?.volumeRootPath == volume else {
            return
        }
        stopWatching()
        close()
    }

    /// A renamed volume is mounted again under its new name; the window moves with it, so that
    /// ejecting it later still closes the window.
    @objc private func volumeDidRename(_ notification: Notification) {
        guard !isClosed, let old = Self.volumePath(of: notification, key: NSWorkspace.oldVolumeURLUserInfoKey),
            folder?.volumeRootPath == old
        else { return }
        folderContentsChanged()
    }

    private static func volumePath(
        of notification: Notification, key: String = NSWorkspace.volumeURLUserInfoKey
    ) -> String? {
        guard let url = notification.userInfo?[key] as? URL else { return nil }
        let path = FolderIdentity.fileSystemPath(url)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    // MARK: Scripted verification

    var isBusy: Bool { fileArea.isBusy || isRunningApplyToSubfolders || isApplyingSubfolders }

    /// The whole window. Offscreen captures leave the glass sidebar blank, hence `view:`.
    func snapshot(to url: URL, view: NSView? = nil) throws {
        guard let window, let target = view ?? window.contentView?.superview else { return }
        window.layoutIfNeeded()
        window.displayIfNeeded()
        guard let bitmap = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return }
        target.cacheDisplay(in: target.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    private var sidebarTitles: String {
        let outline = sidebar.outlineView
        return (0..<outline.numberOfRows).compactMap { row -> String? in
            let view = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
            return view?.textField?.stringValue
        }.joined(separator: ",")
    }

    /// Which part of the window has the keyboard.
    var focusDescription: String {
        guard let responder = window?.firstResponder else { return "none" }
        if responder === fileArea.preferredFirstResponder { return "files" }
        if responder === sidebar.outlineView { return "sidebar" }
        if isEditingPath { return "path" }
        if responder === window { return "window" }
        return String(describing: type(of: responder))
    }

    func scriptState() -> String {
        let settings = fileArea.settings
        let names = fileArea.displayedNodes.prefix(8).map(\.displayName).joined(separator: ",")
        let selected = fileArea.selectedNodes.map(\.name).joined(separator: ",")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let stored =
            folder.flatMap { try? encoder.encode(store.overrides(for: $0)) }
            .map { String(decoding: $0, as: UTF8.self) } ?? "-"
        func onOff(_ value: Bool) -> String { value ? "on" : "off" }
        let size = window.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "-"
        return """
            folder=\(folder?.path ?? "-") key=\(folder?.key.description ?? "-") inode=\(folder?.inode ?? 0)
              layout=\(settings.layout.rawValue) sort=\(settings.sortKey.rawValue) \(settings.sortAscending ? "asc" : "desc") \
            thumb=\(Int(settings.thumbnailSize)) toolbarSegment=\(toolbarController?.selectedLayoutSegment ?? -1)
              items=\(fileArea.displayedNodes.count) [\(names)] selected=[\(selected)]
              title=\(window?.title ?? "-") back=\(history.canGoBack) forward=\(history.canGoForward) \
            toolbarBack=\(toolbarController?.isBackEnabled ?? false) toolbarForward=\(toolbarController?.isForwardEnabled ?? false)
              sidebarRow=\(sidebar.outlineView.selectedRow) preview=\(!previewItem.isCollapsed) window=\(size) \
            focus=\(focusDescription) closed=\(isClosed) watching=\(isWatchingFolder)
              sidebar=[\(sidebarTitles)]
              list: text=\(settings.textSize) icon=\(settings.iconSize) rowHeight=\(Int(fileArea.list.outlineView.rowHeight)) \
            relative=\(onOff(settings.useRelativeDates)) calcsizes=\(onOff(settings.calculateAllSizes)) \
            preview=\(onOff(settings.showIconPreview)) columns=\(fileArea.list.columnsDescription.joined(separator: ","))
              stored=\(stored)
              alert=\(lastAlertMessage ?? "-")
            """
    }
}
