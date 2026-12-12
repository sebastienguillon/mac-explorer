import AppKit
import CoreServices
import os

/// Runs `-MXScript` for verification: commands separated by ";" drive offscreen windows and
/// print what they see. Used to check the app without putting anything on the screen.
///
///     open <folder>            first window, or navigate the current one
///     newwindow <folder>       another window (becomes current); window <index> switches
///     layout list|thumbnails   as if chosen from the toolbar
///     sort <key> [asc|desc]    as if a column header was clicked (without a direction, the
///                              click's own: first-click direction, or the sort reversed)
///     thumbsize <points>       as if the slider was dragged and released
///     back | forward | up      Go menu
///     select <name,name>       preview on|off   sidebar on|off   hidden on|off
///     mkfile <name>  mkdir <name>  rename <old> <new>   (in the current folder)
///     renamefolder <new>       renames the window's folder itself
///     resize <width> <height>  as if the user resized the window
///     state | menus | snap <png> | snapsidebar <png> | wait <seconds> | close | quit
///
///     typepath <text>          typed in the path row, then Return ("quotes" keep end spaces)
///     openitems <path|path>    as if opened from the Dock or Finder
///     send <action:>           a menu command sent through the responder chain
///     windows                  the open windows and their folders
///     storeinfo                where the settings database is
///     editpath <text>          edits the path row, caret after its third character
///     key <[shift-][cmd-]up|down|char>  a synthesized key press, dispatched as in a key
///                              window ("cmd--" is ⌘-)
///     selectsidebar <title>    a sidebar item selected as a click does
///     uncollapsepreview        opens the preview as dragging its divider does
///     previewname | pathfield  what the preview shows; the path field's set-up
///     open-selection           as if the selection was double-clicked
///     remove <relative path>   deletes an item, relative to the window's folder (../X works)
///     recreatefolder           deletes the window's folder and makes it again
///     movefolder <path>        moves the window's folder (to a fake Trash, say)
///     nonliveresize <w> <h>    a resize without live resize, as Zoom or Fill does
///     defaults                 the defaults layers (app, Finder) and what a folder without
///                              choices shows in each layout
///
///     columns                  the list's columns as shown: id:on|off:width, Name as fit(w)
///                              while it fills; then the table's and the clip view's widths
///     colwidth <id> <dx>       drags the divider right of <id>'s header by dx points (mouse
///                              down, eight drags, mouse up, through AppKit's tracking loop)
///     colfit <id>              double-clicks that divider
///     colmove <id> <index>     drags <id>'s header to the place of the shown column at
///                              <index> (shown columns only, Name is 0)
///     colsetwidth <id> <w>     sets a width in code, as applying settings does (not recorded)
///     headermenu [<title>]     lists AppKit's header menu, or performs the item titled so
///                              (shown title, English title or column id)
///     listopt <opt> <value>    a list option chosen by the user: textsize <n>, iconsize 16|32,
///                              relativedates|calcsizes|iconpreview on|off, column <id> on|off,
///                              sortby <id> (View Options' Sort By, with its column rule)
///     rows [n]                 the first n rows (10) as their cells show them, once the values
///                              read after the listing (Date Last Opened, Version, Comments)
///                              are in for the rows on screen, and the Quick Look icon previews
///                              of those n rows, off screen too (5 s at most)
///     daychange                posts the day-change notification (midnight)
///
///     sizes compute <path>     observes that folder's size (its parent as the folder being
///                              viewed) until `sizes forget` or quit; prints its state, waits as
///                              `sizes wait` does, and prints it again
///     sizes                    each folder and package row of the window, then each folder
///                              `sizes compute` observes: --, computing, ready <bytes>
///                              files=<n> folders=<n> [stale] [partial: …], unavailable <reason>
///     sizes wait [s]           after a `touch`, until its event is mapped (4 s at most); then
///                              until no observed size has work pending and the window has
///                              no re-sort by size waiting (60 s)
///     sizes forget             ends the observations at once
///     sizes trace on|off|<prefix>  records the folders walks open; <prefix>: how many under it
///     sizes cache              the size caches' row counts and file
///     touch <relative path>    appends a byte (creating the file), relative to the window's
///                              folder, or else to the parent of the last `sizes compute`
///
///     viewoptions show|hide|state  View Options: made and pointed at the current window (never
///                              put on screen); state prints every control and whether it is on
///     vo <control> <value>     a View Options control set as the user does, its action sent:
///                              sortby <id>, iconsize 16|32, textsize <n>, column <id> on|off,
///                              relativedates|calcsizes|iconpreview on|off, thumbsize <n>
///     usedefaults | restoredefaults  the panel's button (Restore: its Option alternate)
///     undo | redo              the current window's undo manager; prints the action's name
///     applysubfolders yes|no [background]  Apply to Subfolders…: the scan, the confirmation
///                              answered so, the background write; prints the scan, the alert,
///                              the result. With "background" the script goes on at once (the
///                              result is printed when it comes): the next commands run during it
///     batchpause <seconds>     Debug builds: every later batch of Apply to Subfolders (or its
///                              undo) waits that long before it commits, so a script can act
///                              (and quit) while one writes
///
/// A scripted run never lists the real home folder:
/// - `open` and `newwindow` refuse a path that does not resolve to a folder (absolute paths
///   only), print `open: no such folder <path>` (or `newwindow: …`), and leave the windows as
///   they were: `open` keeps the current window on its folder, `newwindow` opens none. Shown
///   anyway, a window that cannot show its folder would fall back to the home folder.
/// - The run's home folder (`AppEnvironment.browsingHome()`) is the fake home given with
///   `-MXProtectedHome`, or none without one. A window opened without a folder of its own
///   (`send newWindow:`, `openitems` of an item that is gone) or whose folder cannot be shown
///   opens on that fake home; with none, it lists nothing (`state` says `folder=-`) until the
///   script opens a folder in it. Go ▸ Home, Desktop, Documents and Downloads go to the fake
///   home and the folders of those names in it; without a fake home, a window they open lists
///   nothing and a window already open stays where it is (a beep, as for any folder that cannot
///   be shown).
/// - The run starts with no window at all: the first `open` (or `newwindow`) makes it, so until
///   then no folder is listed.
///
/// Commands that name a place outright still go there: `selectsidebar` with the home folder's
/// title, `typepath ~`. Scripts never use them on the real home.
final class ScriptRunner {
    /// The script's commands, in order.
    let commands: [String]
    private unowned let app: AppDelegate
    /// The window commands act on. View Options, once made, follows it (a scripted run's
    /// windows are never main, so the app's own targeting never fires).
    private var window: BrowserWindowController? {
        didSet {
            if window !== oldValue, let panel = app.loadedViewOptions { panel.target = window }
        }
    }

    init(script: String, app: AppDelegate) {
        commands = script.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        self.app = app
    }

    func start() {
        Task {
            for command in commands {
                await run(command)
                if hasQuit { return }
            }
            quit()
        }
        // Off the main thread, so that it fires even when the main thread is stuck.
        DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
            Self.say("WATCHDOG: script did not finish")
            exit(3)
        }
    }

    private var hasQuit = false
    /// `sizes compute`'s observations, kept until `sizes forget` or quit.
    private var sizeObservations: [SizeObservation] = []
    /// The last `touch`: the folder it changed and the event ID just before, for `sizes wait`.
    private var pendingTouch: (directory: String, eventID: UInt64)?

    /// Quits as the Quit menu item does: from the run loop, not from inside this task. While Apply to
    /// Subfolders writes, `applicationShouldTerminate` answers `.terminateLater` and AppKit runs
    /// a nested loop until the batch ends; started from inside a main-queue item such as this
    /// task, that loop cannot run main-actor work, so the batch's end never came and the app
    /// hung [measured: `wp3-fix-spike/hang-sample.txt`].
    private func quit() {
        hasQuit = true
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    /// Runs one command and waits until the window is idle. Tests drive a script through it,
    /// one command at a time (never `quit`, which would end the test run).
    func run(_ command: String) async {
        let parts = command.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = parts[0]
        let argument = parts.count > 1 ? parts[1] : ""
        Self.say("> \(command)")
        switch verb {
        case "open":
            guard let url = Self.folderToShow(argument, verb) else { break }
            if let window { window.navigate(to: url) } else { window = app.openWindow(at: url, offscreen: true) }
        case "newwindow":
            guard let url = Self.folderToShow(argument, verb) else { break }
            window = app.openWindow(at: url, offscreen: true)
        case "window":
            if let index = Int(argument), index < app.windowControllers.count { window = app.windowControllers[index] }
        case "layout":
            if let layout = FolderLayout(rawValue: argument) { window?.userChoseLayout(layout) }
        case "sort":
            let words = argument.split(separator: " ").map(String.init)
            if let window, let key = words.first.flatMap(SortKey.init(rawValue:)) {
                // Without a direction, as a click does: a new column starts in its first-click
                // direction, the sort column reverses.
                let current = window.fileArea.settings
                let ascending =
                    words.count >= 2
                    ? words[1] == "asc" : key == current.sortKey ? !current.sortAscending : key.initialAscending
                window.fileArea.list.simulateHeaderClick(key, ascending: ascending)
            }
        case "thumbsize":
            window?.fileArea.simulateSliderChange(Double(argument) ?? 128)
        case "back": window?.goBack(nil)
        case "forward": window?.goForward(nil)
        case "up": window?.goToEnclosingFolder(nil)
        case "select":
            window?.fileArea.select(names: Set(argument.split(separator: ",").map(String.init)))
        case "preview": window?.setPreviewVisible(argument == "on")
        case "sidebar": window?.setSidebarVisible(argument == "on")
        case "hidden": app.preferences.showHiddenFiles = argument == "on"
        case "mkfile":
            if let folder = currentFolder { FileManager.default.createFile(atPath: folder + "/" + argument, contents: Data()) }
        case "mkdir":
            if let folder = currentFolder { try? FileManager.default.createDirectory(atPath: folder + "/" + argument, withIntermediateDirectories: false) }
        case "rename":
            let names = argument.split(separator: " ").map(String.init)
            if let folder = currentFolder, names.count == 2 {
                try? FileManager.default.moveItem(atPath: folder + "/" + names[0], toPath: folder + "/" + names[1])
            }
        case "renamefolder":
            if let folder = currentFolder {
                let target = (folder as NSString).deletingLastPathComponent + "/" + argument
                try? FileManager.default.moveItem(atPath: folder, toPath: target)
            }
        case "wait":
            try? await Task.sleep(for: .seconds(Double(argument) ?? 1))
        case "state":
            Self.say(window?.scriptState() ?? "no window")
        case "menus":
            Self.say(Self.describeMenus())
        case "snap":
            do { try window?.snapshot(to: URL(fileURLWithPath: argument)) } catch { Self.say("snap failed: \(error)") }
        case "snapsidebar":
            // Offscreen captures cannot draw the glass sidebar; its list alone, drawn in the light
            // appearance, still shows the labels and icons.
            if let sidebar = window?.sidebar {
                let saved = sidebar.view.appearance
                sidebar.view.appearance = NSAppearance(named: .aqua)
                do { try window?.snapshot(to: URL(fileURLWithPath: argument), view: sidebar.outlineView) } catch {
                    Self.say("snap failed: \(error)")
                }
                sidebar.view.appearance = saved
            }
        case "resize":
            // What a user's live resize ends with.
            let numbers = argument.split(separator: " ").compactMap { Double($0) }
            if let controller = window, let frame = controller.window?.frame, numbers.count == 2 {
                controller.window?.setFrame(NSRect(x: frame.minX, y: frame.minY, width: numbers[0], height: numbers[1]), display: true)
                controller.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification))
            }
        case "typepath":
            window?.goToTypedPath(Self.unquoted(argument))
        case "openitems":
            app.openItems(argument.split(separator: "|").map { URL(fileURLWithPath: String($0)) })
            window = app.windowControllers.last
        case "send":
            let handled = NSApp.sendAction(Selector(argument), to: nil, from: nil)
            Self.say("handled=\(handled) keyWindow=\(NSApp.keyWindow != nil) windows=\(app.windowControllers.count)")
            window = app.windowControllers.last
        case "storeinfo":
            Self.say("store=\(app.storeURL.map { FolderIdentity.fileSystemPath($0) } ?? "in memory")")
        case "defaults":
            Self.say(app.store.map(Self.describeDefaults) ?? "no store")
        case "windows":
            let list = app.windowControllers.enumerated().map { "\($0.offset):\($0.element.folder?.path ?? "-")" }
            Self.say("windows=\(app.windowControllers.count) [\(list.joined(separator: ", "))]")
        case "editpath":
            if let window {
                window.pathRow.focus()
                if let editor = window.pathRow.field.currentEditor() {
                    editor.string = argument
                    editor.selectedRange = NSRange(location: min(3, argument.utf16.count), length: 0)
                }
                Self.say(caret(window))
            }
        case "key":
            if let window { sendKey(argument, to: window) }
        case "selectsidebar":
            if let window { selectSidebar(argument, in: window) }
        case "uncollapsepreview":
            window?.previewItem.isCollapsed = false
        case "previewname":
            Self.say("preview=\(previewName ?? "-")")
        case "pathfield":
            if let window { Self.say(describePathField(window)) }
        case "open-selection":
            window?.openSelection(nil)
        case "remove":
            if let folder = currentFolder, !argument.isEmpty, !argument.hasPrefix("/") {
                do {
                    try FileManager.default.removeItem(atPath: folder + "/" + argument)
                } catch {
                    Self.say("remove failed: \(error)")
                }
            }
        case "recreatefolder":
            if let folder = currentFolder {
                try? FileManager.default.removeItem(atPath: folder)
                try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            }
        case "movefolder":
            if let folder = currentFolder {
                do {
                    try FileManager.default.moveItem(atPath: folder, toPath: argument)
                } catch {
                    Self.say("move failed: \(error)")
                }
            }
        case "nonliveresize":
            let numbers = argument.split(separator: " ").compactMap { Double($0) }
            if let controller = window, let frame = controller.window?.frame, numbers.count == 2 {
                let resized = NSRect(x: frame.minX, y: frame.minY, width: numbers[0], height: numbers[1])
                controller.window?.setFrame(resized, display: true)
            }
        case "columns":
            if let list = window?.fileArea.list {
                Self.say(
                    "columns: \(list.columnsDescription.joined(separator: " ")) "
                        + "table=\(Int(list.tableWidth.rounded())) clip=\(Int(list.clipWidth.rounded()))")
            }
        case "colwidth":
            let words = argument.split(separator: " ").map(String.init)
            if let list = window?.fileArea.list, words.count == 2, let column = ListColumn(rawValue: words[0]),
                let dx = Double(words[1])
            {
                list.simulateDividerDrag(column, by: dx)
                Self.say("colwidth \(column.rawValue) -> \(list.width(of: column).map { Int($0.rounded()) } ?? -1)")
            }
        case "colfit":
            if let list = window?.fileArea.list, let column = ListColumn(rawValue: argument) {
                list.simulateDividerDoubleClick(column)
                // The fit is recorded on the next turn of the main loop when no tracking ends it.
                try? await Task.sleep(for: .milliseconds(20))
                Self.say("colfit \(column.rawValue) -> \(list.width(of: column).map { Int($0.rounded()) } ?? -1)")
            }
        case "colmove":
            let words = argument.split(separator: " ").map(String.init)
            if let list = window?.fileArea.list, words.count == 2, let column = ListColumn(rawValue: words[0]),
                let index = Int(words[1])
            {
                list.simulateHeaderDrag(column, to: index)
                Self.say("colmove -> \(list.outlineView.tableColumns.map(\.identifier.rawValue).joined(separator: ","))")
            }
        case "colsetwidth":
            let words = argument.split(separator: " ").map(String.init)
            if let list = window?.fileArea.list, words.count == 2, let column = ListColumn(rawValue: words[0]),
                let width = Double(words[1])
            {
                list.setWidthInCode(column, CGFloat(width))
            }
        case "headermenu":
            if let list = window?.fileArea.list { headerMenu(argument, in: list) }
        case "listopt":
            if let window { listOption(argument, in: window) }
        case "rows":
            if let area = window?.fileArea {
                await waitForLateValues(in: area)
                for line in await area.list.describeRowsOncePreviewsAreIn(Int(argument) ?? 10) { Self.say("  " + line) }
            }
        case "daychange":
            let refreshes = window?.fileArea.list.dateCellRefreshes ?? 0
            let reads = window?.fileArea.listingReads ?? 0
            NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
            try? await Task.sleep(for: .milliseconds(20))
            if let area = window?.fileArea {
                Self.say(
                    "daychange: date cells refreshed=\(area.list.dateCellRefreshes - refreshes) "
                        + "listing reads=\(area.listingReads - reads)")
            }
        case "viewoptions":
            viewOptions(argument)
        case "vo":
            let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
            let panel = targetedViewOptions()
            if words.count < 2 || !ViewOptionsPanelController.scriptControls.contains(words[0]) {
                Self.say("vo: unknown control")
            } else if !panel.simulate(words[0], words[1]) {
                Self.say("vo: \(argument) not available (no such value, or the control is disabled)")
            }
        case "usedefaults", "restoredefaults":
            if !targetedViewOptions().pressDefaultsButton(restore: verb == "restoredefaults") {
                Self.say("\(verb): the button is disabled")
            }
        case "undo", "redo":
            if let manager = window?.window?.undoManager {
                let isUndo = verb == "undo"
                if isUndo ? manager.canUndo : manager.canRedo {
                    let name = isUndo ? manager.undoActionName : manager.redoActionName
                    if isUndo { manager.undo() } else { manager.redo() }
                    Self.say("\(verb)=\(name)")
                } else {
                    Self.say("\(verb)=nothing")
                }
            }
        case "applysubfolders":
            let words = argument.split(separator: " ").map(String.init)
            guard let window else { break }
            if words.count > 1, words[1] == "background" {
                Task { await applySubfolders(answer: words[0] == "yes", in: window) }
                // Not waiting until idle: the window stays busy until the write ends.
                try? await Task.sleep(for: .milliseconds(100))
                return
            }
            await applySubfolders(answer: words.first == "yes", in: window)
        case "batchpause":
            #if DEBUG
                if let seconds = Double(argument), let store = app.store {
                    store.batchHooks = SettingsBatchWriter.Hooks(beforeCommit: {
                        Thread.sleep(forTimeInterval: seconds)
                    })
                }
            #else
                Self.say("batchpause: Debug builds only")
            #endif
        case "feeds":
            feedsCommand()
        case "feedsettle":
            let settled = await app.feeds?.settle(timeout: Double(argument) ?? 10) ?? true
            Self.say("feedsettle: \(settled ? "settled" : "not settled")")
        case "sizes":
            await sizesCommand(argument)
        case "touch":
            touch(argument)
        case "close":
            window?.close()
            window = app.windowControllers.last
        case "quit":
            quit()
        default:
            Self.say("unknown command: \(verb)")
        }
        await waitUntilIdle()
    }

    private var currentFolder: String? { window?.folder?.path }

    /// One line per feed (rule B18).
    private func feedsCommand() {
        guard let feeds = app.feeds else { return Self.say("feeds: none") }
        let statuses = feeds.statuses
        if statuses.isEmpty { Self.say("feeds: none running") }
        for status in statuses {
            let history = status.history.map { $0 ? "yes" : "no" } ?? "unknown"
            Self.say(
                "feed \(status.volume) at \(status.mount): \(status.state), history \(history), replayed \(status.replayed), "
                    + "pending \(status.pending), plans \(status.plans), writes \(status.writes), moved \(status.moved), "
                    + "restored \(status.restored), drops \(status.drops), dropped paths \(status.droppedPaths), "
                    + "marked \(status.marked)")
        }
    }

    // MARK: Sizes

    private func sizesCommand(_ argument: String) async {
        guard let sizes = app.sizes else { return Self.say("sizes: unavailable") }
        let words = argument.split(separator: " ", maxSplits: 1).map(String.init)
        switch words.first {
        case nil:
            // The rows as their Size cells show them ("--" for a row that is not sized).
            for row in window?.fileArea.sizedRowStates ?? [] {
                Self.say("\(row.name): \(Self.describe(row.state))")
            }
            for observation in sizeObservations {
                Self.say("\(observation.path): \(Self.describe(observation.state))")
            }
        case "compute":
            guard words.count == 2, Self.folderToShow(words[1], "sizes compute") != nil,
                let request = Self.sizeRequest(words[1])
            else { return }
            let observation = sizes.observe(request, priority: .visible) { _ in }
            sizeObservations.append(observation)
            Self.say("\(observation.path): \(Self.describe(observation.state))")
            await waitForSizes(sizes, seconds: 60)
            Self.say("\(observation.path): \(Self.describe(observation.state))")
        case "wait":
            await waitForSizes(sizes, seconds: words.count == 2 ? Double(words[1]) ?? 60 : 60)
        case "forget":
            for observation in sizeObservations { observation.cancelNow() }
            sizeObservations = []
        case "trace":
            switch words.count == 2 ? words[1] : "" {
            case "on": sizes.trace = WalkTrace()
            case "off": sizes.trace = nil
            case let prefix where prefix.hasPrefix("/"):
                let paths = sizes.trace?.paths(under: FolderPath.normalised(prefix)) ?? []
                Self.say("trace \(prefix): \(paths.count) \(Array(paths.prefix(5)))")
            default:
                Self.say("sizes trace: on, off or a path")
            }
        case "cache":
            let rows = sizes.cache.rowCount
            let volatile = sizes.volatileCache.rowCount
            let dirty = sizes.cache.dirtyCount + sizes.volatileCache.dirtyCount
            let file = sizes.cache.fileURL?.path(percentEncoded: false) ?? "in memory"
            Self.say("cache rows=\(rows) volatile=\(volatile) dirty=\(dirty) file=\(file)")
        default:
            Self.say("sizes: unknown subcommand \(words[0])")
        }
    }

    /// A folder observed as a row of its parent's listing would be.
    private static func sizeRequest(_ path: String) -> SizeRequest? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let canonical = FolderIdentity.canonicalPath(of: url),
            let parent = FolderPath.parent(of: canonical),
            let context = FolderIdentity.resolve(URL(fileURLWithPath: parent, isDirectory: true))
        else {
            say("sizes compute: cannot resolve \(path)")
            return nil
        }
        let values = try? URL(fileURLWithPath: canonical, isDirectory: true).resourceValues(forKeys: [
            .fileResourceIdentifierKey, .isVolumeKey, .volumeIsLocalKey,
        ])
        var info = stat()
        let fileID = lstat(canonical, &info) == 0 ? UInt64(info.st_ino) : nil
        return SizeRequest(
            path: canonical, context: context, fileID: fileID, isVolumeRoot: values?.isVolume == true,
            isNetwork: values?.volumeIsLocal == false)
    }

    private static func describe(_ state: SizeState) -> String {
        switch state {
        case .unknown:
            return "--"
        case .computing:
            return "computing"
        case .ready(let size, let stale):
            var text = "ready \(size.logical) files=\(size.files) folders=\(size.folders)"
            if stale { text += " stale" }
            let exclusions = size.exclusions
            if !exclusions.isEmpty {
                var parts: [String] = []
                if !exclusions.skippedRoots.isEmpty { parts.append("skipped=\(exclusions.skippedRoots)") }
                if exclusions.unreadableFolders > 0 { parts.append("unreadable=\(exclusions.unreadableFolders)") }
                if exclusions.placeholderFolders > 0 { parts.append("placeholders=\(exclusions.placeholderFolders)") }
                if exclusions.entryErrors > 0 { parts.append("errors=\(exclusions.entryErrors)") }
                text += " partial: " + parts.joined(separator: " ")
            }
            return text
        case .unavailable(let reason):
            switch reason {
            case .notGranted(let root): return "unavailable notGranted (\(root.path))"
            case .protectedData(let root): return "unavailable protectedData (\(root.path))"
            case .unreadable(let error): return "unavailable unreadable (\(String(cString: strerror(error))))"
            case .tooLarge: return "unavailable tooLarge"
            }
        }
    }

    /// Appends one byte to a file (made if needed). The event ID is read first: the change's own
    /// event is above it, so `sizes wait` knows when that change has been mapped.
    private func touch(_ relative: String) {
        let base = currentFolder ?? sizeObservations.last.flatMap { FolderPath.parent(of: $0.path) }
        guard let base, !relative.isEmpty, !relative.hasPrefix("/") else { return Self.say("touch: no folder") }
        let path = FolderPath.child(base, relative)
        let directory = FolderPath.parent(of: path) ?? base
        let eventID = app.sizes.map { _ in UInt64(FSEventsGetCurrentEventId()) } ?? 0
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return Self.say("touch failed: \(String(cString: strerror(errno)))") }
        let byte: [UInt8] = [0x2E]
        _ = write(fd, byte, 1)
        close(fd)
        let canonical = FolderIdentity.canonicalPath(of: URL(fileURLWithPath: directory, isDirectory: true))
        pendingTouch = (FolderPath.normalised(canonical ?? directory), eventID)
    }

    private func waitForSizes(_ sizes: FolderSizeService, seconds: Double) async {
        let start = Date()
        if let touch = pendingTouch {
            pendingTouch = nil
            let deadline = start.addingTimeInterval(4)
            while !sizes.hasProcessedEvent(at: touch.directory, after: touch.eventID), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        let deadline = start.addingTimeInterval(seconds)
        // A list sorted by size is sorted again once the sizes are in (§4.9): that too.
        func busy() -> Bool {
            sizes.hasPendingWork || window.map { $0.fileArea.hasPendingSizeResort || $0.fileArea.isBusy } == true
        }
        while busy(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let elapsed = Date().timeIntervalSince(start)
        Self.say(busy() ? "sizes still busy" : "sizes idle after \((elapsed * 10).rounded() / 10) s")
    }

    /// The folder at `path` when the script may show it: an absolute path that resolves to a
    /// folder, as `BrowserWindowController.navigate(to:)` resolves it. Otherwise nil, and a line
    /// saying so: shown anyway, it would leave the window where it was or open it on the home
    /// folder (see the type's comment).
    static func folderToShow(_ path: String, _ verb: String) -> URL? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard path.hasPrefix("/"), let identity = FolderIdentity.resolve(url), identity.url.hasDirectoryPath else {
            say("\(verb): no such folder \(path)")
            return nil
        }
        return url
    }

    /// The panel, made if needed, showing the current window.
    private func targetedViewOptions() -> ViewOptionsPanelController {
        let panel = app.viewOptions
        if panel.target !== window { panel.target = window }
        return panel
    }

    private func viewOptions(_ argument: String) {
        switch argument {
        case "show":
            // Scripted: refreshed, never ordered in.
            let panel = targetedViewOptions()
            if !panel.isShown { panel.toggle() }
        case "hide":
            if let panel = app.loadedViewOptions, panel.isShown { panel.toggle() }
        case "state":
            Self.say(targetedViewOptions().scriptState())
        default:
            Self.say("viewoptions: show, hide or state")
        }
    }

    /// `applysubfolders`: the whole flow, the confirmation answered by the script.
    private func applySubfolders(answer: Bool, in window: BrowserWindowController) async {
        let outcome = await window.applyViewOptionsToSubfolders(answer: answer)
        if case .unavailable = outcome { return Self.say("applysubfolders: unavailable") }
        if let scan = window.lastSubfolderScan {
            Self.say(
                "scan: subfolders=\(scan.targets.count) skipped=[\(scan.skipped.map(\.path).joined(separator: ","))] "
                    + "unreadable=\(scan.unreadable)")
        }
        switch outcome {
        case .unavailable: break
        case .cancelled: Self.say("cancelled")
        case .noSubfolders, .declined:
            Self.say("alert=\(window.lastAlertMessage ?? "-")")
            Self.say(outcomeName(outcome))
        case .applied(let record):
            Self.say("alert=\(window.lastAlertMessage ?? "-")")
            Self.say("applied=\(record.targets.count) settled=\(record.settled)")
        case .failed(let error):
            Self.say("failed: \(error)")
        }
    }

    private func outcomeName(_ outcome: BrowserWindowController.SubfolderApplyOutcome) -> String {
        switch outcome {
        case .noSubfolders: "no subfolders"
        case .declined: "declined"
        default: "\(outcome)"
        }
    }

    /// `headermenu`: the items AppKit puts in the header's menu, or the one named performed as a
    /// click on it does. Scripts are written in English and the app may run in French, so an
    /// item is also found by its column's English title or id.
    private func headerMenu(_ name: String, in list: ListViewController) {
        guard let menu = list.headerMenu() else { return Self.say("no header menu") }
        guard !name.isEmpty else {
            for item in menu.items where !item.isSeparatorItem {
                Self.say("  \(item.title) [\(item.state == .on ? "on" : "off")] [\(item.isEnabled ? "enabled" : "disabled")]")
            }
            return
        }
        let column = ListColumn.allCases.first { $0.rawValue == name || $0.sourceTitle == name }
        guard let index = menu.items.firstIndex(where: { $0.title == name || $0.title == column?.title }) else {
            return Self.say("no header menu item \(name)")
        }
        menu.performActionForItem(at: index)
    }

    /// `listopt`: a list option chosen by the user for the window's folder.
    private func listOption(_ argument: String, in window: BrowserWindowController) {
        let words = argument.split(separator: " ").map(String.init)
        guard words.count >= 2 else { return Self.say("listopt: missing value") }
        let on = words.last == "on"
        switch words[0] {
        case "textsize":
            if let size = Int(words[1]) { window.userChanged { $0.textSize = size } }
        case "iconsize":
            if let size = Int(words[1]) { window.userChanged { $0.iconSize = size } }
        case "relativedates": window.userChanged { $0.useRelativeDates = on }
        case "calcsizes": window.userChanged { $0.calculateAllSizes = on }
        case "iconpreview": window.userChanged { $0.showIconPreview = on }
        case "column":
            if words.count == 3, let column = ListColumn(rawValue: words[1]) { window.userSetColumns([(column, on)]) }
        case "sortby":
            if let key = SortKey(rawValue: words[1]) { window.userChoseSortBy(key) }
        default:
            Self.say("listopt: unknown option \(words[0])")
        }
    }

    /// Date Last Opened, Version and Comments are read for the rows on screen once scrolling or
    /// a resize settles (100 ms): waits for that report and its read (5 s at most).
    private func waitForLateValues(in area: FileAreaViewController) async {
        let deadline = Date().addingTimeInterval(5)
        area.list.outlineView.layoutSubtreeIfNeeded()
        while area.list.hasPendingVisibleRowsReport || area.isBusy, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func unquoted(_ text: String) -> String {
        text.count >= 2 && text.hasPrefix("\"") && text.hasSuffix("\"") ? String(text.dropFirst().dropLast()) : text
    }

    private func caret(_ window: BrowserWindowController) -> String {
        guard let editor = window.pathRow.field.currentEditor() else { return "editing=false" }
        return "editing=\(window.isEditingPath) caret=\(editor.selectedRange.location) text=\(editor.string)"
    }

    /// Dispatched as AppKit does a key press in the key window: the window's views, then the
    /// main menu's key equivalents (validated), then the first responder. A scripted run's
    /// window is never key (the app is never active), so the menu items are pointed at it as
    /// the key window's responder chain would.
    private func sendKey(_ spec: String, to controller: BrowserWindowController) {
        guard let window = controller.window else { return }
        // "cmd--" is ⌘ and the minus key.
        var parts = spec.split(separator: "-").map(String.init)
        if spec.hasSuffix("--") { parts.append("-") }
        var flags: NSEvent.ModifierFlags = []
        for modifier in parts.dropLast() {
            switch modifier {
            case "cmd": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "opt": flags.insert(.option)
            default: break
            }
        }
        let characters: String
        let keyCode: UInt16
        switch parts.last {
        case "up":
            characters = MainMenu.upArrow
            keyCode = 126
            flags.formUnion([.numericPad, .function])
        case "down":
            characters = MainMenu.downArrow
            keyCode = 125
            flags.formUnion([.numericPad, .function])
        default:
            characters = parts.last ?? "a"
            keyCode = 0
        }
        guard
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
        else { return }
        let before = controller.folder?.path ?? "-"
        var handledBy = "firstResponder"
        if flags.contains(.command) {
            let items = Self.menuItems(NSApp.mainMenu).filter { item in
                item.target == nil && item.action.map { controller.responds(to: $0) } == true
            }
            for item in items { item.target = controller }
            defer { for item in items { item.target = nil } }
            for item in Self.menuItems(NSApp.mainMenu) where item.keyEquivalent == characters {
                item.menu?.update()
                Self.say("  menu item \(item.title): enabled=\(item.isEnabled)")
            }
            if window.performKeyEquivalent(with: event) {
                handledBy = "view"
            } else if NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
                handledBy = "menu"
            } else {
                window.sendEvent(event)
            }
        } else {
            window.sendEvent(event)
        }
        Self.say(
            "key \(spec): handledBy=\(handledBy) folder \(before) -> \(controller.folder?.path ?? "-") "
                + "focus=\(controller.focusDescription) " + caret(controller)
                + " selected=[\(controller.fileArea.selectedNodes.map(\.name).joined(separator: ","))]")
    }

    /// What a click on the sidebar row titled `title` does: the row is selected. The sidebar
    /// is given the keyboard first (as a window gives it to a view that accepts it), to check
    /// the files get it back. Synthesized mouse events do nothing in a window that is not key.
    private func selectSidebar(_ title: String, in controller: BrowserWindowController) {
        guard let window = controller.window else { return }
        let outline = controller.sidebar.outlineView
        let row = (0..<outline.numberOfRows).first { row in
            let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
            return cell?.textField?.stringValue == title
        }
        guard let row else { return Self.say("no sidebar item \(title)") }
        let accepts = outline.acceptsFirstResponder
        window.makeFirstResponder(outline)
        outline.selectRowIndexes([row], byExtendingSelection: false)
        Self.say(
            "selected \(title): acceptsFirstResponder=\(accepts) focus=\(controller.focusDescription) "
                + "folder=\(controller.folder?.path ?? "-") sidebarRow=\(outline.selectedRow)")
    }

    private static func menuItems(_ menu: NSMenu?) -> [NSMenuItem] {
        (menu?.items ?? []).flatMap { [$0] + menuItems($0.submenu) }
    }

    private var previewName: String? {
        guard let stack = window?.preview.view.subviews.compactMap({ $0 as? NSStackView }).first,
            stack.arrangedSubviews.count > 1
        else { return nil }
        return (stack.arrangedSubviews[1] as? NSTextField)?.stringValue
    }

    private func describePathField(_ controller: BrowserWindowController) -> String {
        let field = controller.pathRow.field
        var text =
            "lineBreakMode=\(field.lineBreakMode.rawValue) scrollable=\(field.cell?.isScrollable ?? false) "
            + "fieldWidth=\(Int(field.frame.width)) value=\(field.stringValue)"
        if let editor = field.currentEditor() as? NSTextView {
            let clip = editor.enclosingScrollView?.contentView ?? (editor.superview as? NSClipView)
            text +=
                "\n  editor: width=\(Int(editor.frame.width)) horizontallyResizable=\(editor.isHorizontallyResizable) "
                + "tracksWidth=\(editor.textContainer?.widthTracksTextView ?? true) "
                + "container=\(Int(min(editor.textContainer?.containerSize.width ?? 0, 1e6))) "
                + "clipVisibleX=\(clip.map { Int($0.bounds.minX) } ?? -1) superview=\(editor.superview.map { String(describing: type(of: $0)) } ?? "-")"
        }
        return text
    }

    private func waitUntilIdle() async {
        let deadline = Date().addingTimeInterval(10)
        // Each command is one user event: AppKit closes the undo group a command opened only
        // once an event has been handled, so one is posted (an application-defined event no
        // window or view handles). Without it, every command's undo action would join one group.
        if let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, subtype: 0, data1: 0, data2: 0)
        {
            NSApp.postEvent(event, atStart: false)
        }
        try? await Task.sleep(for: .milliseconds(40))
        while let window, window.isBusy, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        window?.window?.layoutIfNeeded()
    }

    /// The settings values only (no window): the four defaults records, then the effective
    /// options of a folder without choices in each layout.
    private static func describeDefaults(_ store: FolderSettingsStore) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func json(_ overrides: FolderViewOverrides) -> String {
            (try? encoder.encode(overrides)).map { String(decoding: $0, as: UTF8.self) } ?? "-"
        }
        func onOff(_ value: Bool) -> String { value ? "on" : "off" }
        func sort(_ settings: FolderViewSettings) -> String {
            "\(settings.sortKey.rawValue):\(settings.sortAscending ? "asc" : "desc")"
        }
        let list = store.defaultSettings(for: .list)
        let thumbnails = store.defaultSettings(for: .thumbnails)
        let columns = list.columns.map { column in
            "\(column.column.rawValue):\(onOff(column.isVisible)):\(column.width.map(points) ?? "fit")"
        }
        return """
            defaults app.list=\(json(store.appDefaults.list)) app.thumbnails=\(json(store.appDefaults.thumbnails)) \
            finder.list=\(json(store.finderDefaults.list)) finder.thumbnails=\(json(store.finderDefaults.thumbnails))
            effective list: sort=\(sort(list)) text=\(list.textSize) icon=\(list.iconSize) \
            relative=\(onOff(list.useRelativeDates)) calcsizes=\(onOff(list.calculateAllSizes)) \
            preview=\(onOff(list.showIconPreview)) columns=\(columns.joined(separator: ","))
            effective thumbnails: sort=\(sort(thumbnails)) thumb=\(points(thumbnails.thumbnailSize))
            """
    }

    /// Whole points without a decimal part.
    private static func points(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    private static func describeMenus() -> String {
        guard let main = NSApp.mainMenu else { return "no menu" }
        var lines: [String] = []
        for top in main.items {
            guard let menu = top.submenu else { continue }
            let items = menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map { item in
                item.keyEquivalent.isEmpty ? item.title : "\(item.title) [\(shortcut(item))]"
            }
            lines.append("\(menu.title): " + items.joined(separator: " | "))
        }
        return lines.joined(separator: "\n")
    }

    private static func shortcut(_ item: NSMenuItem) -> String {
        let flags = item.keyEquivalentModifierMask
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        switch item.keyEquivalent.unicodeScalars.first.map({ Int($0.value) }) {
        case NSUpArrowFunctionKey: text += "↑"
        case NSDownArrowFunctionKey: text += "↓"
        default: text += item.keyEquivalent.uppercased()
        }
        return text
    }

    #if DEBUG
        /// Tests: while not nil, every line the script prints is also kept here. Only scripted runs
        /// print otherwise, so a test sees its own lines alone.
        nonisolated static let transcript = OSAllocatedUnfairLock<[String]?>(initialState: nil)
    #endif

    nonisolated static func say(_ text: String) {
        #if DEBUG
            transcript.withLock { $0?.append(text) }
        #endif
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }
}
