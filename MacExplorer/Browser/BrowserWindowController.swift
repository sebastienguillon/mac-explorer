import AppKit
import QuickLookUI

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
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation,
    NSToolbarItemValidation, FileAreaDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate
{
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
    private(set) lazy var contentArea = ContentAreaViewController(panes: innerSplit)
    /// Files dropped on the file area or on the sidebar.
    let drops = FileDropCoordinator()
    let sidebarItem: NSSplitViewItem
    let previewItem: NSSplitViewItem
    private var toolbarController: BrowserToolbar?
    private var needsDefaultPreviewWidth = true
    private var previewCollapseObservation: NSKeyValueObservation?
    private var sidebarCollapseObservation: NSKeyValueObservation?
    private lazy var fallbackUndoManager = UndoManager()

    var sizes: FolderSizeService? {
        didSet { fileArea.sizes = sizes }
    }
    var operations: FileOperations? {
        didSet {
            drops.operations = operations
            fileArea.isCutPath = { [weak self] path in
                self?.operations?.clipboard.isCut(path: path) ?? false
            }
            fileArea.refreshCutAppearance()
        }
    }

    private(set) var folder: FolderIdentity?
    private var history = NavigationHistory()
    private var watcher: FolderWatcher?
    private var folderCheck: Task<Void, Never>?
    private var folderChecks = 0
    static let folderCheckDelay: Duration = .milliseconds(50)
    static let folderCheckLimit = 5
    private var isClosed = false
    var onClose: ((BrowserWindowController) -> Void)?

    private var quickLookURLs: [URL] = []
    private var isPlacingWindow = false
    private var isChangingFullScreen = false
    private var pendingSizeRecord: (folder: FolderIdentity, task: Task<Void, Never>)?
    private var ignoreResizesUntil: ContinuousClock.Instant?
    private var paneExpansion: (height: CGFloat, until: ContinuousClock.Instant)?

    /// What a scripted run would have shown in an alert (offscreen windows show none).
    private(set) var lastAlertMessage: String?

    private(set) var isRunningApplyToSubfolders = false {
        didSet { postViewStateChange() }
    }
    private var runningSubfolderBatches = 0 {
        didSet { postViewStateChange() }
    }
    var isApplyingSubfolders: Bool { runningSubfolderBatches > 0 }
    private var subfolderScan: (cancel: CancelFlag, volumeRootPath: String)?
    #if DEBUG
        var confirmationStandIn: (@MainActor () async -> Bool)?
        var onWatchForTesting: ((FolderIdentity) -> Void)?
    #endif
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
        if offscreen { fileArea.countsWindowAsSeen = true }
        super.init(window: window)
        build(window)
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

        // Uncapped sidebar resizing (Features.md: resizable without arbitrary upper limit).
        sidebarItem.minimumThickness = 140
        sidebarItem.maximumThickness = NSSplitViewItem.unspecifiedDimension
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

        // The list and the preview pane both start below the toolbar and the path row.
        let contentItem = NSSplitViewItem(viewController: contentArea)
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
        fileArea.isCutPath = { [weak self] path in
            self?.operations?.clipboard.isCut(path: path) ?? false
        }
        fileArea.onContextMenu = { [weak self] clickedNodes in
            guard let self else { return nil }
            if let clickedNodes, !clickedNodes.isEmpty {
                return ContextMenuBuilder.itemMenu(for: clickedNodes, operations: self.operations)
            }
            return ContextMenuBuilder.backgroundMenu(operations: self.operations)
        }
        fileArea.onReturnKey = { [weak self] in
            guard let self, !self.textEditorIsActive, self.fileArea.selectedNodes.count == 1 else { return false }
            self.renameSelection(nil)
            return true
        }
        fileArea.onSpaceKey = { [weak self] in
            guard let self, !self.textEditorIsActive, self.fileArea.hasSelection else { return false }
            self.toggleQuickLook(nil)
            return true
        }
        fileArea.onEscapeKey = { [weak self] in
            guard let self, self.operations?.clipboard.isCutMode == true else { return false }
            self.operations?.clipboard.cancelCut()
            return true
        }

        drops.sheetWindow = { [weak self] in self?.activeSheetWindow }
        fileArea.dropTarget = drops
        sidebar.dropTarget = drops
        sidebar.onSelect = { [weak self] url in self?.sidebarChose(url) }
        pathRow.onSubmit = { [weak self] text in self?.goToTypedPath(text) }
        pathRow.onCancel = { [weak self] in self?.focusFiles() }
        pathRow.onCopyPath = { [weak self] in self?.copyShownPath() }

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
        center.addObserver(
            self, selector: #selector(fileOperationsDidChange(_:)), name: FileOperations.didChangeNotification,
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

    func open(
        folder url: URL?, selecting names: Set<String>, cascadingFrom other: NSWindow?,
        fallback: URL? = AppDelegate.homeURL
    ) {
        guard let window else { return }
        isPlacingWindow = true
        defer { isPlacingWindow = false }
        let target = url.flatMap(FolderIdentity.resolve) ?? fallback.flatMap(FolderIdentity.resolve)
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
                window.setFrameTopLeftPoint(
                    window.cascadeTopLeft(from: NSPoint(x: other.frame.minX, y: other.frame.maxY)))
                if let visible { window.setFrame(Self.frame(window.frame, keptInside: visible), display: false) }
            } else {
                window.center()
            }
        }
        applyDefaultPreviewWidth()
        if let target { navigate(to: target.url, selecting: names, recordHistory: false) }
        window.layoutIfNeeded()
        if isOffscreen {
            window.orderFrontRegardless()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        focusFiles()
    }

    static func frame(_ frame: NSRect, keptInside visible: NSRect) -> NSRect {
        if visible.contains(frame) { return frame }
        return NSRect(x: visible.minX, y: visible.maxY - frame.height, width: frame.width, height: frame.height)
    }

    @discardableResult
    func navigate(to url: URL, selecting names: Set<String> = [], recordHistory: Bool = true) -> Bool {
        guard let identity = FolderIdentity.resolve(url), Self.isDirectory(identity.url) else {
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

    private func show(_ identity: FolderIdentity, selecting names: Set<String>) {
        folder = identity
        watch(identity)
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
        func show(identityForTesting identity: FolderIdentity) {
            show(identity, selecting: [])
        }

        func folderMayHaveChangedForTesting() { folderContentsChanged() }

        func volumeWillUnmountForTesting(refusedFor delay: Duration) { letGoOfVolume(watchingAgainAfter: delay) }
    #endif

    var isWatchingFolder: Bool { watcher != nil }

    private func watch(_ identity: FolderIdentity) {
        #if DEBUG
            onWatchForTesting?(identity)
        #endif
        folderCheck?.cancel()
        folderCheck = nil
        watcher?.stop()
        watcher = nil
        watcher = FolderWatcher(folder: identity.url) { [weak self] in self?.folderContentsChanged() }
    }

    private func stopWatching() {
        folderCheck?.cancel()
        folderCheck = nil
        watcher?.stop()
        watcher = nil
    }

    private func sidebarChose(_ url: URL) {
        if navigate(to: url) {
            focusFiles()
        } else if let folder {
            sidebar.highlight(path: folder.path)
        }
    }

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

    private func folderContentsChanged() {
        guard !isClosed else { return }
        folderChecks = 0
        checkShownFolder()
    }

    /// Follows the shown folder when renamed/moved on persistent-ID volumes (APFS/HFS+), reloads
    /// its listing when contents change, or navigates to the nearest enclosing folder if deleted.
    private func checkShownFolder() {
        folderCheck?.cancel()
        folderCheck = nil
        guard !isClosed, let folder else { return }

        if folder.supportsPersistentIDs {
            if folder.isInPlace {
                fileArea.reload()
                return
            }
            if Self.isDirectory(folder.url), let replacement = FolderIdentity.resolve(folder.url) {
                show(replacement, selecting: currentSelection)
                return
            }
            switch folder.locationOfFolder(withInode: folder.inode) {
            case .at(let movedPath):
                if let moved = FolderIdentity.resolve(URL(fileURLWithPath: movedPath, isDirectory: true)),
                    Self.isDirectory(moved.url)
                {
                    show(moved, selecting: currentSelection)
                    return
                }
            case .inTrash:
                if !FolderPath.isInTrash(folder.path) {
                    showNearestEnclosingFolder(of: folder)
                    return
                }
            case .gone, .unknown:
                break
            }
        } else if Self.isDirectory(folder.url) {
            if let found = FolderIdentity.resolve(folder.url), !Self.sameKey(found, folder) {
                show(found, selecting: currentSelection)
            } else {
                fileArea.reload()
            }
            return
        }

        if scheduleFolderCheck() { return }
        showNearestEnclosingFolder(of: folder)
    }

    private func showNearestEnclosingFolder(of folder: FolderIdentity) {
        var parent = folder.url.deletingLastPathComponent()
        while !Self.isDirectory(parent), FolderIdentity.fileSystemPath(parent) != "/" {
            parent = parent.deletingLastPathComponent()
        }
        navigate(to: parent, recordHistory: false)
    }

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

    enum Destination: Equatable {
        case folder(URL)
        case item(in: URL, named: String)
    }

    static func destination(of url: URL) -> Destination? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isAliasFileKey, .nameKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        var isFolder = values.isDirectory == true && values.isPackage != true
        var target = url
        if values.isAliasFile == true, let resolved = try? URL(resolvingAliasFileAt: url, options: [.withoutUI]),
            let resolvedValues = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        {
            target = resolved
            isFolder = resolvedValues.isDirectory == true && resolvedValues.isPackage != true
        }
        if isFolder { return .folder(target) }
        return .item(in: url.deletingLastPathComponent(), named: values.name ?? url.lastPathComponent)
    }

    static func destination(ofTypedPath text: String, relativeTo folder: URL?) -> Destination? {
        let verbatim = text.trimmingCharacters(in: .newlines)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for candidate in verbatim == trimmed ? [trimmed] : [verbatim, trimmed] {
            let expanded = (candidate as NSString).expandingTildeInPath
            let url: URL
            if expanded.hasPrefix("/") {
                url = URL(fileURLWithPath: expanded)
            } else {
                guard let folder else { continue }
                url = URL(fileURLWithPath: expanded, relativeTo: folder).standardizedFileURL
            }
            if let destination = destination(of: url) { return destination }
        }
        return nil
    }

    func goToTypedPath(_ text: String) {
        guard let destination = Self.destination(ofTypedPath: text, relativeTo: folder?.url) else {
            return NSSound.beep()
        }
        let succeeded: Bool
        switch destination {
        case .folder(let url):
            if let current = folder, let target = FolderIdentity.resolve(url),
                Self.sameKey(current, target) && current.inode == target.inode
            {
                pathRow.path = current.path
                focusFiles()
                return
            }
            succeeded = navigate(to: url)
        case .item(let parent, let name):
            if let current = folder, let target = FolderIdentity.resolve(parent),
                Self.sameKey(current, target) && current.inode == target.inode
            {
                pathRow.path = current.path
                fileArea.select(names: [name])
                focusFiles()
                return
            }
            succeeded = navigate(to: parent, selecting: [name])
        }
        if succeeded { focusFiles() }
    }

    // MARK: Target Resolution (Context Menu vs Selection)

    /// Resolves the action's target items: honors `NSMenuItem.representedObject` snapshot in O(1)
    /// without confusing replaced items, or falls back to the current selection.
    private func subjectNodes(for sender: Any?) -> [FileNode] {
        if let menuItem = sender as? NSMenuItem, let entries = menuItem.representedObject as? [FileEntry] {
            return entries.compactMap { fileArea.listedNode(matching: $0) }
        }
        return fileArea.selectedNodes
    }

    private func hasTargetNodes(for sender: Any?) -> Bool {
        if let menuItem = sender as? NSMenuItem, let entries = menuItem.representedObject as? [FileEntry] {
            return !entries.isEmpty
        }
        return fileArea.hasSelection
    }

    private func targetCountIsOne(for sender: Any?) -> Bool {
        if let menuItem = sender as? NSMenuItem, let entries = menuItem.representedObject as? [FileEntry] {
            return entries.count == 1
        }
        return fileArea.selectedNodes.count == 1
    }

    private var activeSheetWindow: NSWindow? { isOffscreen ? nil : window }

    // MARK: File Operations & Native Actions

    func open(_ nodes: [FileNode]) {
        var folders: [URL] = []
        var missingOriginals: [String] = []
        for node in nodes {
            var target = node.url
            if node.entry.isAlias || node.entry.isSymbolicLink {
                guard let resolved = try? URL(resolvingAliasFileAt: node.url, options: [.withoutUI]),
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
        for other in folders.dropFirst() where !isOffscreen {
            (NSApp.delegate as? AppDelegate)?.openWindow(at: other)
        }
    }

    private func showOriginalNotFound(aliasName name: String) {
        let message = String(localized: "The alias “\(name)” can’t be opened because the original item can’t be found.")
        lastAlertMessage = message
        guard !isOffscreen, let window else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.beginSheetModal(for: window)
    }

    @objc func openSelection(_ sender: Any?) {
        let nodes = subjectNodes(for: sender)
        if !nodes.isEmpty { open(nodes) }
    }

    @objc func openInNewWindow(_ sender: Any?) {
        let nodes = subjectNodes(for: sender)
        let folders = nodes.filter { $0.entry.isFolder }.map(\.url)
        guard !isOffscreen else { return }
        if !folders.isEmpty {
            for url in folders {
                (NSApp.delegate as? AppDelegate)?.openWindow(at: url)
            }
        } else if let current = folder {
            (NSApp.delegate as? AppDelegate)?.openWindow(at: current.url)
        }
    }

    @objc func newFolder(_ sender: Any?) {
        guard let folder, let operations else { return NSSound.beep() }
        fileArea.endInlineRename(quietly: true)
        Task { @MainActor [weak self] in
            guard let self,
                let created = await operations.newFolder(in: folder.url, window: self.activeSheetWindow)
            else { return }
            await self.reloadAndBeginRename(diskName: created.lastPathComponent, inFolder: folder)
        }
    }

    @objc func newFile(_ sender: Any?) {
        guard let folder, let operations else { return NSSound.beep() }
        fileArea.endInlineRename(quietly: true)
        Task { @MainActor [weak self] in
            guard let self,
                let created = await operations.newFile(in: folder.url, window: self.activeSheetWindow)
            else { return }
            await self.reloadAndBeginRename(diskName: created.lastPathComponent, inFolder: folder)
        }
    }

    private func reloadAndBeginRename(diskName: String, inFolder origin: FolderIdentity) async {
        fileArea.select(names: [diskName])
        fileArea.reload()
        for _ in 0..<40 {
            if !fileArea.isLoading && !fileArea.isBusy, fileArea.node(named: diskName) != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard !isClosed, let current = folder, Self.sameKey(current, origin),
            let node = fileArea.node(named: diskName), let operations
        else { return }
        fileArea.select(names: [diskName])
        if !isOffscreen {
            fileArea.beginInlineRename(for: node, operations: operations)
        }
    }

    @objc func renameSelection(_ sender: Any?) {
        guard !textEditorIsActive, let operations else { return }
        let nodes = subjectNodes(for: sender)
        guard nodes.count == 1, let node = nodes.first else { return NSSound.beep() }
        if !fileArea.beginInlineRename(for: node, operations: operations) {
            NSSound.beep()
        }
    }

    @objc func duplicateSelection(_ sender: Any?) {
        guard let operations else { return NSSound.beep() }
        let nodes = subjectNodes(for: sender)
        guard !nodes.isEmpty else { return }
        fileArea.endInlineRename(quietly: true)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await operations.duplicate(nodes.map(\.url), window: self.activeSheetWindow)
        }
    }

    @objc func cut(_ sender: Any?) {
        guard !textEditorIsActive, let operations else { return }
        let nodes = subjectNodes(for: sender)
        guard !nodes.isEmpty else { return }
        operations.clipboard.cut(nodes.map(\.url))
    }

    @objc func copy(_ sender: Any?) {
        guard !textEditorIsActive, let operations else { return }
        let nodes = subjectNodes(for: sender)
        guard !nodes.isEmpty else { return }
        operations.clipboard.copy(nodes.map(\.url))
    }

    @objc func paste(_ sender: Any?) {
        guard !textEditorIsActive, let folder, let operations else { return }
        fileArea.endInlineRename(quietly: true)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await operations.paste(into: folder.url, forceMove: false, window: self.activeSheetWindow)
        }
    }

    @objc func moveItemsHere(_ sender: Any?) {
        guard !textEditorIsActive, let folder, let operations else { return }
        fileArea.endInlineRename(quietly: true)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await operations.paste(into: folder.url, forceMove: true, window: self.activeSheetWindow)
        }
    }

    @objc func moveToTrash(_ sender: Any?) {
        guard !textEditorIsActive, let operations else { return }
        let nodes = subjectNodes(for: sender)
        guard !nodes.isEmpty else { return }
        fileArea.endInlineRename(quietly: true)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await operations.moveToTrash(nodes.map(\.url), window: self.activeSheetWindow)
        }
    }

    @objc func deleteImmediately(_ sender: Any?) {
        guard !textEditorIsActive, let operations else { return }
        let nodes = subjectNodes(for: sender)
        guard !nodes.isEmpty else { return }
        fileArea.endInlineRename(quietly: true)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await operations.deleteImmediately(nodes.map(\.url), window: self.activeSheetWindow)
        }
    }

    @objc func revealInFinder(_ sender: Any?) {
        let nodes = subjectNodes(for: sender)
        let urls: [URL]
        if !nodes.isEmpty {
            urls = nodes.map(\.url)
        } else if let folder {
            urls = [folder.url]
        } else {
            return
        }
        if let operations {
            operations.revealInFinder(urls)
        } else if !isOffscreen {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    /// Toolbar button, context menu, and `⌃⌘T`: opens the clicked folder (from context menu) or
    /// the current folder in the user's configured default terminal application.
    @objc func openInTerminal(_ sender: Any?) {
        var targetURL = folder?.url
        if let menuItem = sender as? NSMenuItem,
            let entries = menuItem.representedObject as? [FileEntry],
            entries.count == 1, entries[0].isFolder
        {
            targetURL = entries[0].url
        }
        guard let targetURL else { return NSSound.beep() }
        guard !isOffscreen else { return }
        TerminalLauncher.openFolder(targetURL, preferences: preferences) { [weak self] error in
            guard let self, let error else { return }
            Task { @MainActor in
                await self.showAlert(
                    String(localized: "Couldn’t open folder in Terminal."),
                    informative: error.localizedDescription,
                    buttons: [String(localized: "OK")])
            }
        }
    }

    /// The button next to the path: copies the path shown there, whatever is selected.
    func copyShownPath() {
        guard let folder else { return NSSound.beep() }
        if let operations {
            operations.clipboard.copyPaths([folder.url])
        } else {
            FileClipboard().copyPaths([folder.url])
        }
        fileArea.showTemporaryStatus(String(localized: "Copied path to clipboard"))
    }

    /// Context menu and `⌥⌘C`: copies the path(s) of clicked/selected items, or the current
    /// folder's path when nothing is selected.
    @objc func copyPathToClipboard(_ sender: Any?) {
        let urls: [URL]
        if let menuItem = sender as? NSMenuItem,
            let entries = menuItem.representedObject as? [FileEntry], !entries.isEmpty
        {
            urls = entries.map(\.url)
        } else if fileArea.hasSelection {
            urls = fileArea.selectedNodes.map(\.url)
        } else if let folder {
            urls = [folder.url]
        } else {
            return NSSound.beep()
        }
        if let operations {
            operations.clipboard.copyPaths(urls)
        } else {
            FileClipboard().copyPaths(urls)
        }
        let feedback =
            urls.count == 1
            ? String(localized: "Copied path to clipboard")
            : String(localized: "Copied \(urls.count) paths to clipboard")
        fileArea.showTemporaryStatus(feedback)
    }

    @objc private func fileOperationsDidChange(_ notification: Notification) {
        guard !isClosed, let folder else { return }
        let affected = (notification.userInfo?["folders"] as? [String]) ?? []
        let currentNorm = FolderPath.normalised(folder.path)
        guard affected.contains(where: { FolderPath.normalised($0) == currentNorm }) else { return }
        if let targetFolder = notification.userInfo?["targetFolder"] as? String,
            FolderPath.normalised(targetFolder) == currentNorm,
            let names = notification.userInfo?["select"] as? [String], !names.isEmpty
        {
            fileArea.reload(selectingArrivals: Set(names))
        } else {
            fileArea.reload()
        }
    }

    // MARK: Quick Look (`QLPreviewPanel`)

    @objc func toggleQuickLook(_ sender: Any?) {
        guard !isOffscreen, !textEditorIsActive else { return }
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
            return
        }
        let nodes = subjectNodes(for: sender)
        guard !nodes.isEmpty else { return }
        quickLookURLs = nodes.map(\.url)
        QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
    }

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { !isOffscreen }
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = self
            panel.delegate = self
            refreshQuickLookPanel()
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { quickLookURLs.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { quickLookURLs[index] as NSURL }
    }

    private func refreshQuickLookPanel() {
        guard !isOffscreen, QLPreviewPanel.sharedPreviewPanelExists(),
            let panel = QLPreviewPanel.shared(), panel.isVisible, panel.dataSource === self
        else { return }
        quickLookURLs = fileArea.selectedNodes.map(\.url)
        panel.reloadData()
    }

    // MARK: The folder's view settings

    func userChanged(_ change: @escaping (inout FolderViewOverrides) -> Void) {
        guard let folder else { return }
        store.userChose(folder, change)
        applyStoredSettings()
    }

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

    func fileArea(_ area: FileAreaViewController, userResizedColumns widths: [ListColumn: Double]) {
        userChanged { overrides in
            for (column, width) in widths { overrides.setColumn(column, width: width) }
        }
    }

    func fileArea(_ area: FileAreaViewController, userReorderedColumns order: [String]) {
        guard order != fileArea.settings.columns.map(\.column.rawValue) else { return }
        userChanged { $0.columnOrder = order }
    }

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

    static let thumbnailSizeSteps: [Double] = [32, 48, 64, 80, 96, 128, 160, 192, 256, 320, 384, 448, 512]

    @objc func increaseIconSize(_ sender: Any?) { stepIconSize(larger: true) }
    @objc func decreaseIconSize(_ sender: Any?) { stepIconSize(larger: false) }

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

    func userUsedAsDefaults() {
        guard let folder else { return }
        let scope = fileArea.settings.layout
        let previous = store.appDefaults[scope]
        let next = store.settings(for: folder).asDefaults(scope, over: previous).keeping(scope)
        guard next != previous else { return }
        setAppDefaults(next, replacing: previous, for: scope)
    }

    private func setAppDefaults(
        _ value: FolderViewOverrides, replacing previous: FolderViewOverrides, for scope: ViewOptionsScope
    ) {
        guard store.setAppDefaults(value, for: scope) else { return }
        guard let undoManager = window?.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { controller in
            controller.setAppDefaults(previous, replacing: value, for: scope)
        }
        undoManager.setActionName(String(localized: "Use as Defaults"))
    }

    func userRestoredDefaults() {
        guard let folder else { return }
        restoreDefaults(of: folder, scope: fileArea.settings.layout)
    }

    private func restoreDefaults(of folder: FolderIdentity, scope: ViewOptionsScope) {
        let previous = store.overrides(for: folder)
        guard previous.hasChoices(in: scope) else { return }
        guard store.update(folder, { $0 = $0.restoring(scope) }) else { return }
        guard let undoManager = window?.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { controller in
            guard let target = controller.resolveForDeferredWrite(folder) else { return }
            controller.store.update(target) { $0 = $0.replacingScope(scope, from: previous) }
            controller.window?.undoManager?.registerUndo(withTarget: controller) { controller in
                guard let target = controller.resolveForDeferredWrite(target) else { return }
                controller.restoreDefaults(of: target, scope: scope)
            }
            controller.window?.undoManager?.setActionName(String(localized: "Restore to Defaults"))
        }
        undoManager.setActionName(String(localized: "Restore to Defaults"))
    }

    private func resolveForDeferredWrite(_ folder: FolderIdentity) -> FolderIdentity? {
        if folder.supportsPersistentIDs { return folder.locatedNow() }
        return Self.isDirectory(folder.url) ? folder : nil
    }

    // MARK: Apply to Subfolders

    enum SubfolderApplyOutcome {
        case unavailable
        case cancelled
        case noSubfolders
        case declined
        case applied(ApplyRecord)
        case failed(any Error)
    }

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

    private final class AppliedBatch {
        var record: ApplyRecord?
        var pending: Task<ApplyRecord?, Never>?
    }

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
        runningSubfolderBatches += 1
        Task {
            defer { self.runningSubfolderBatches -= 1 }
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
            let growth = (Int64(count) * bytesPerAppliedRow).formatted(.byteCount(style: .file).locale(locale))
            lines.append(localized("The settings file will grow by about \(growth).", locale: locale))
        }
        return (message, lines.joined(separator: "\n\n"))
    }

    static let largeApplyThreshold = 50_000
    static let bytesPerAppliedRow: Int64 = 389

    static func skippedNames(_ names: [String], locale: Locale = .autoupdatingCurrent) -> String {
        var items = names
        if names.count > 4 {
            items = Array(names.prefix(3)) + [localized("\(names.count - 3) other folders", locale: locale)]
        }
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: items) ?? items.joined(separator: ", ")
    }

    private static func localized(_ resource: LocalizedStringResource, locale: Locale) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }

    // MARK: Sheets

    private func beginProgressSheet(_ title: String, counter: ProgressCounter?, cancel: CancelFlag?)
        -> ProgressSheet?
    {
        guard !isOffscreen, let window else { return nil }
        let sheet = ProgressSheet(title: title, counter: counter, cancel: cancel)
        window.beginSheet(sheet.window)
        return sheet
    }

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
        store.userChose(folder) { $0.thumbnailSize = size }
    }

    func fileArea(_ area: FileAreaViewController, open nodes: [FileNode]) {
        open(nodes)
    }

    func fileAreaSelectionDidChange(_ area: FileAreaViewController) {
        updatePreview()
        refreshQuickLookPanel()
    }

    @objc private func folderSettingsDidChange(_ notification: Notification) {
        guard FolderSettingsStore.change(notification, concerns: folder) else { return }
        applyStoredSettings()
    }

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

    @objc func toggleSidebar(_ sender: Any?) {
        if sidebarItem.isCollapsed { paneWillExpand() }
        outerSplit.toggleSidebar(sender)
    }

    private func updatePreview() {
        guard !previewItem.isCollapsed else { return }
        preview.show(selection: fileArea.selectedNodes, folder: fileArea.rootNode)
    }

    // MARK: Menus, Toolbar & Window

    /// True while the path row is being typed in.
    var isEditingPath: Bool {
        guard let editor = pathRow.field.currentEditor() else { return false }
        return window?.firstResponder === editor
    }

    /// True while ANY field editor (path bar or inline rename) owns keyboard focus.
    var textEditorIsActive: Bool {
        fileArea.isRenaming || (window?.firstResponder is NSTextView)
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        operations?.undoManager ?? fallbackUndoManager
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case BrowserToolbar.terminal:
            return folder != nil
        default:
            return true
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        switch action {
        case #selector(goBack(_:)):
            return history.canGoBack
        case #selector(goForward(_:)):
            return history.canGoForward
        case #selector(goToEnclosingFolder(_:)):
            return !textEditorIsActive && folder.map { $0.path != "/" } ?? false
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
            if fileArea.isRenaming { return false }
            if isEditingPath && menuItem.keyEquivalent == MainMenu.downArrow { return false }
            return hasTargetNodes(for: menuItem)
        case #selector(openInNewWindow(_:)):
            return !textEditorIsActive && (hasTargetNodes(for: menuItem) || folder != nil)
        case #selector(toggleQuickLook(_:)):
            return !textEditorIsActive && hasTargetNodes(for: menuItem)
        case #selector(newFolder(_:)), #selector(newFile(_:)):
            return folder != nil && operations != nil
        case #selector(renameSelection(_:)):
            return !textEditorIsActive && operations != nil && targetCountIsOne(for: menuItem)
        case #selector(duplicateSelection(_:)), #selector(moveToTrash(_:)), #selector(deleteImmediately(_:)):
            return !textEditorIsActive && operations != nil && hasTargetNodes(for: menuItem)
        case #selector(cut(_:)), #selector(copy(_:)):
            return !textEditorIsActive && operations != nil && hasTargetNodes(for: menuItem)
        case #selector(paste(_:)), #selector(moveItemsHere(_:)):
            operations?.clipboard.syncWithPasteboard()
            // One copy or move at a time: Paste comes back when the one under way is over.
            return !textEditorIsActive && folder != nil && (operations?.clipboard.hasFiles == true)
                && operations?.isTransferring != true
        case #selector(openInTerminal(_:)), #selector(copyPathToClipboard(_:)), #selector(revealInFinder(_:)):
            return folder != nil || hasTargetNodes(for: menuItem)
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

    func windowDidResize(_ notification: Notification) {
        guard let folder, let window, !window.inLiveResize, !isPlacingWindow, !isChangingFullScreen else { return }
        if let until = ignoreResizesUntil, ContinuousClock.now < until { return }
        if let expansion = paneExpansion, ContinuousClock.now < expansion.until {
            if window.frame.height == expansion.height { return }
            paneExpansion = nil
        }
        pendingSizeRecord?.task.cancel()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.recordPendingSize()
        }
        pendingSizeRecord = (folder, task)
    }

    private func ignoreResizesForAMoment() {
        pendingSizeRecord?.task.cancel()
        pendingSizeRecord = nil
        ignoreResizesUntil = .now + .seconds(1)
    }

    private func paneWillExpand() {
        guard let window else { return }
        recordPendingSize()
        paneExpansion = (window.frame.height, .now + .seconds(1))
    }

    @objc private func screensDidChange(_ notification: Notification) {
        ignoreResizesForAMoment()
    }

    private func recordPendingSize() {
        guard let pending = pendingSizeRecord else { return }
        pending.task.cancel()
        pendingSizeRecord = nil
        if let target = resolveForDeferredWrite(pending.folder) { recordWindowSize(for: target) }
    }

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
        if !isOffscreen, QLPreviewPanel.sharedPreviewPanelExists(),
            let panel = QLPreviewPanel.shared(), panel.dataSource === self
        {
            panel.orderOut(nil)
            panel.dataSource = nil
            panel.delegate = nil
        }
        fileArea.stopSizing()
        window?.undoManager?.removeAllActions(withTarget: self)
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        previewCollapseObservation?.invalidate()
        previewCollapseObservation = nil
        sidebarCollapseObservation?.invalidate()
        sidebarCollapseObservation = nil
        stopWatching()
        onClose?(self)
    }

    // MARK: Volumes

    @objc private func volumeWillUnmount(_ notification: Notification) {
        guard let volume = Self.volumePath(of: notification) else { return }
        if let scan = subfolderScan, scan.volumeRootPath == volume {
            scan.cancel.set()
            #if DEBUG
                if AppEnvironment.isScripted { ScriptRunner.say("scan: stopped, its volume is about to be unmounted") }
            #endif
        }
        guard folder?.volumeRootPath == volume else { return }
        letGoOfVolume(watchingAgainAfter: .seconds(10))
    }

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

    @objc private func volumeDidUnmount(_ notification: Notification) {
        guard !isClosed, let volume = Self.volumePath(of: notification), folder?.volumeRootPath == volume else {
            return
        }
        stopWatching()
        close()
    }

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
