import AppKit
import UniformTypeIdentifiers

/// View ▸ Show View Options (⌘J): the view options of the main browser window's folder.
///
/// It follows the main window and that window's folder, live. It shows the options of the
/// folder's layout: the list's (sort, icon and text size, columns, relative dates, sizes, icon
/// preview) or the thumbnails' (sort, thumbnail size). There is no OK button: every change
/// applies at once and is recorded for that folder only, through the window, as the same
/// change made anywhere else is. Showing the panel, retargeting it and refreshing it only set
/// control values, which sends no action, so they never record anything.
///
/// Scripted runs never put it on screen: `viewoptions show` builds and targets it offscreen.
final class ViewOptionsPanelController: NSWindowController, NSWindowDelegate {
    /// The window whose folder the panel shows (nil: no browser window; every control is off).
    weak var target: BrowserWindowController? {
        didSet {
            guard target !== oldValue else { return }
            refresh()
        }
    }

    private let panel: NSPanel
    private let container = NSView()
    private var containerHeight: NSLayoutConstraint?
    private let listStack = NSStackView()
    private let thumbnailsStack = NSStackView()
    private var shownScope: ViewOptionsScope?

    // List
    private let listSortPopup = NSPopUpButton()
    private var iconSizeButtons: [NSButton] = []
    private var iconSizeRadios: [NSButton] = []
    private let textSizePopup = NSPopUpButton()
    private var columnBoxes: [ListColumn: NSButton] = [:]
    private let relativeDatesBox = NSButton(checkboxWithTitle: String(localized: "Use relative dates"), target: nil, action: nil)
    private let calculateSizesBox = NSButton(checkboxWithTitle: String(localized: "Calculate all sizes"), target: nil, action: nil)
    private let iconPreviewBox = NSButton(checkboxWithTitle: String(localized: "Show icon preview"), target: nil, action: nil)
    // Thumbnails
    private let thumbnailsSortPopup = NSPopUpButton()
    private let thumbnailSizeLabel = NSTextField(labelWithString: "")
    private let thumbnailSlider = NSSlider(
        value: FolderViewSettings.defaults.thumbnailSize, minValue: FolderViewSettings.thumbnailSizeRange.lowerBound,
        maxValue: FolderViewSettings.thumbnailSizeRange.upperBound, target: nil, action: nil)
    // Both layouts: one pair of buttons each.
    private var applyButtons: [NSButton] = []
    private var defaultsButtons: [NSButton] = []
    /// The defaults buttons show Restore to Defaults (Option held), as Finder's does.
    private var showsRestore = false

    private var flagsMonitor: Any?

    static let contentWidth: CGFloat = 260
    private static let inset: CGFloat = 16

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 400),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init(window: panel)
        panel.title = String(localized: "View Options")
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.delegate = self
        build()
        observe()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    isolated deinit {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Showing

    /// On screen. Always false in scripted runs, which never order the panel in.
    var isShown: Bool { panel.isVisible }

    /// ⌘J. Scripted runs and tests only refresh it: nothing goes on screen.
    func toggle() {
        guard !AppEnvironment.isScripted, !AppEnvironment.isRunningTests else { return refresh() }
        if isShown {
            panel.orderOut(nil)
            stopWatchingModifiers()
            return
        }
        refresh()
        if panel.frameAutosaveName.isEmpty {
            // Where the user left it last time; the first time, at the top right of the screen.
            if !panel.setFrameUsingName(Self.autosaveName), let screen = (target?.window?.screen ?? NSScreen.main) {
                let visible = screen.visibleFrame
                panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - panel.frame.width - 20, y: visible.maxY - 20))
            }
            panel.setFrameAutosaveName(Self.autosaveName)
        }
        panel.orderFront(nil)
        watchModifiers()
    }

    private static let autosaveName = "ViewOptionsPanel"

    func windowWillClose(_ notification: Notification) {
        stopWatching()
    }

    func windowDidResignKey(_ notification: Notification) {
        updateDefaultsButtons(option: false)
    }

    private func stopWatching() {
        stopWatchingModifiers()
        updateDefaultsButtons(option: false)
    }

    /// ⌘Z in the panel undoes in the window it shows.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        target?.window?.undoManager
    }

    /// While the panel is on screen, holding Option turns Use as Defaults into Restore to Defaults.
    private func watchModifiers() {
        guard flagsMonitor == nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.updateDefaultsButtons(option: event.modifierFlags.contains(.option))
            return event
        }
    }

    private func stopWatchingModifiers() {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = nil
    }

    // MARK: Refreshing (values only: nothing is sent, so nothing is recorded)

    private func observe() {
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(viewStateDidChange(_:)),
            name: BrowserWindowController.viewStateDidChangeNotification, object: nil)
        center.addObserver(
            self, selector: #selector(settingsDidChange(_:)), name: FolderSettingsStore.didChangeNotification,
            object: nil)
        for name in [FolderSettingsStore.defaultsDidChangeNotification, AppPreferences.showHiddenFilesDidChange] {
            center.addObserver(self, selector: #selector(refreshForNotification(_:)), name: name, object: nil)
        }
        center.addObserver(
            self, selector: #selector(appDidResignActive(_:)), name: NSApplication.didResignActiveNotification,
            object: nil)
    }

    @objc private func appDidResignActive(_ notification: Notification) {
        updateDefaultsButtons(option: false)
    }

    /// The target window showed another folder, layout, or state (finding or applying).
    @objc private func viewStateDidChange(_ notification: Notification) {
        guard notification.object as AnyObject? === target else { return }
        refresh()
    }

    /// The target's folder's options changed (from any window), or every folder's (no key:
    /// Apply to Subfolders, a revert).
    @objc private func settingsDidChange(_ notification: Notification) {
        guard let target, notification.object as AnyObject? === target.store,
            FolderSettingsStore.change(notification, concerns: target.folder)
        else { return }
        refresh()
    }

    @objc private func refreshForNotification(_ notification: Notification) {
        refresh()
    }

    /// Shows the target folder's options for its layout.
    func refresh() {
        let folder = target?.folder
        let settings = target?.fileArea.settings ?? FolderViewSettings.defaults
        let scope = settings.layout
        let enabled = folder != nil
        panel.title = folderTitle ?? String(localized: "View Options")
        show(scope)

        for popup in [listSortPopup, thumbnailsSortPopup] {
            fillSortPopup(popup, current: settings.sortKey)
            popup.isEnabled = enabled
        }
        for button in iconSizeButtons + iconSizeRadios {
            button.isEnabled = enabled
        }
        for radio in iconSizeRadios { radio.state = radio.tag == settings.iconSize ? .on : .off }
        textSizePopup.selectItem(withTag: settings.textSize)
        textSizePopup.isEnabled = enabled
        for (column, box) in columnBoxes {
            box.state = settings.column(column)?.isVisible == true ? .on : .off
            box.isEnabled = enabled
        }
        relativeDatesBox.state = settings.useRelativeDates ? .on : .off
        calculateSizesBox.state = settings.calculateAllSizes ? .on : .off
        iconPreviewBox.state = settings.showIconPreview ? .on : .off
        for box in [relativeDatesBox, calculateSizesBox, iconPreviewBox] { box.isEnabled = enabled }
        thumbnailSlider.doubleValue = settings.thumbnailSize
        thumbnailSlider.isEnabled = enabled
        updateThumbnailSizeLabel(settings.thumbnailSize)

        let canApply = canApplyToSubfolders
        for button in applyButtons { button.isEnabled = canApply }
        updateDefaultsButtons(option: !AppEnvironment.isScripted && NSEvent.modifierFlags.contains(.option))
    }

    /// The folder's name as Finder shows it ("Bureau" for Desktop in French).
    private var folderTitle: String? {
        guard let target, let folder = target.folder else { return nil }
        return target.fileArea.rootNode?.displayName ?? folder.url.lastPathComponent
    }

    private var canApplyToSubfolders: Bool {
        guard let target, target.folder != nil else { return false }
        return target.fileArea.showsSubfolders && !target.isRunningApplyToSubfolders && !target.isApplyingSubfolders
    }

    /// Use as Defaults: only when it would change what folders without a choice show.
    private var canUseAsDefaults: Bool {
        guard let target, let folder = target.folder else { return false }
        let scope = target.fileArea.settings.layout
        return target.store.settings(for: folder).differs(from: target.store.defaultSettings(for: scope), in: scope)
    }

    /// Restore to Defaults: only when the folder has a choice of its own among those options.
    private var canRestoreDefaults: Bool {
        guard let target, let folder = target.folder else { return false }
        return target.store.overrides(for: folder).hasChoices(in: target.fileArea.settings.layout)
    }

    private func updateDefaultsButtons(option: Bool) {
        showsRestore = option
        let title = option ? String(localized: "Restore to Defaults") : String(localized: "Use as Defaults")
        let enabled = option ? canRestoreDefaults : canUseAsDefaults
        for button in defaultsButtons {
            if button.title != title { button.title = title }
            button.isEnabled = enabled
        }
    }

    private func updateThumbnailSizeLabel(_ size: Double) {
        let points = Int(size.rounded())
        thumbnailSizeLabel.stringValue = String(localized: "\(points)\u{200A}×\u{200A}\(points)")
    }

    /// Finder's Sort By items; Version and Comments only while one of them is the sort.
    private func fillSortPopup(_ popup: NSPopUpButton, current: SortKey) {
        var keys: [SortKey?] = ListColumn.sortByOrder
        if !ListColumn.sortByOrder.contains(current) { keys += [nil, current] }
        let existing = popup.itemArray.map { $0.representedObject as? String }
        if existing != keys.map({ $0?.rawValue }) {
            popup.removeAllItems()
            for key in keys {
                guard let key else {
                    popup.menu?.addItem(.separator())
                    continue
                }
                let item = NSMenuItem(title: key.title, action: nil, keyEquivalent: "")
                item.representedObject = key.rawValue
                popup.menu?.addItem(item)
            }
        }
        if let index = popup.itemArray.firstIndex(where: { $0.representedObject as? String == current.rawValue }) {
            popup.selectItem(at: index)
        }
    }

    /// One layout's controls at a time; the panel keeps its top left corner as it resizes.
    private func show(_ scope: ViewOptionsScope) {
        guard scope != shownScope else { return }
        shownScope = scope
        let stack = scope == .list ? listStack : thumbnailsStack
        let other = scope == .list ? thumbnailsStack : listStack
        other.removeFromSuperview()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        let height = stack.fittingSize.height
        containerHeight?.constant = height
        let top = panel.frame.maxY
        let frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: Self.contentWidth, height: height))
        panel.setFrame(
            NSRect(x: panel.frame.minX, y: top - frame.height, width: frame.width, height: frame.height),
            display: panel.isVisible)
    }

    // MARK: Building

    private func build() {
        container.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(container)
        let height = container.heightAnchor.constraint(equalToConstant: 400)
        containerHeight = height
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: content.topAnchor),
            container.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            container.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            height,
        ])
        panel.contentView = content

        configure(listStack)
        configure(thumbnailsStack)

        // List layout.
        listStack.addArrangedSubview(sortRow(listSortPopup))
        addSeparator(to: listStack)
        listStack.addArrangedSubview(label(String(localized: "Icon size:")))
        listStack.addArrangedSubview(iconSizeRow())
        listStack.addArrangedSubview(row([label(String(localized: "Text size:")), textSizePopup]))
        addSeparator(to: listStack)
        listStack.addArrangedSubview(label(String(localized: "Show Columns:")))
        for column in ListColumn.optionsOrder {
            let box = NSButton(checkboxWithTitle: column.title, target: self, action: #selector(columnToggled(_:)))
            box.identifier = column.identifier
            columnBoxes[column] = box
            listStack.addArrangedSubview(indented(box))
        }
        addSeparator(to: listStack)
        for (box, action) in [
            (relativeDatesBox, #selector(relativeDatesToggled(_:))),
            (calculateSizesBox, #selector(calculateSizesToggled(_:))),
            (iconPreviewBox, #selector(iconPreviewToggled(_:))),
        ] {
            box.target = self
            box.action = action
            listStack.addArrangedSubview(box)
        }
        addSeparator(to: listStack)
        addButtons(to: listStack)

        textSizePopup.removeAllItems()
        for size in FolderViewSettings.textSizeRange {
            textSizePopup.addItem(withTitle: String(size))
            textSizePopup.lastItem?.tag = size
        }
        textSizePopup.target = self
        textSizePopup.action = #selector(textSizeChosen(_:))

        // Thumbnails layout.
        thumbnailsStack.addArrangedSubview(sortRow(thumbnailsSortPopup))
        addSeparator(to: thumbnailsStack)
        thumbnailsStack.addArrangedSubview(row([label(String(localized: "Thumbnail size:")), thumbnailSizeLabel]))
        thumbnailSlider.isContinuous = true
        thumbnailSlider.target = self
        thumbnailSlider.action = #selector(thumbnailSliderMoved(_:))
        thumbnailsStack.addArrangedSubview(thumbnailSlider)
        thumbnailSlider.widthAnchor.constraint(equalToConstant: Self.contentWidth - 2 * Self.inset).isActive = true
        addSeparator(to: thumbnailsStack)
        addButtons(to: thumbnailsStack)

        for control in allControls {
            control.controlSize = .small
            control.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        }
    }

    private var allControls: [NSControl] {
        [listSortPopup, thumbnailsSortPopup, textSizePopup, relativeDatesBox, calculateSizesBox, iconPreviewBox,
         thumbnailSlider, thumbnailSizeLabel]
            + iconSizeRadios + Array(columnBoxes.values) + applyButtons + defaultsButtons
    }

    private func configure(_ stack: NSStackView) {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: Self.inset, bottom: 16, right: Self.inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
    }

    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        return label
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 6
        return row
    }

    private func indented(_ view: NSView) -> NSView {
        let row = NSStackView(views: [view])
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 0)
        return row
    }

    private func addSeparator(to stack: NSStackView) {
        let separator = NSBox()
        separator.boxType = .separator
        stack.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalToConstant: Self.contentWidth - 2 * Self.inset).isActive = true
    }

    private func sortRow(_ popup: NSPopUpButton) -> NSView {
        popup.target = self
        popup.action = #selector(sortChosen(_:))
        let row = row([label(String(localized: "Sort By:")), popup])
        popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.widthAnchor.constraint(equalToConstant: Self.contentWidth - 2 * Self.inset).isActive = true
        return row
    }

    /// Two document icons, small and large, each with its radio button below; clicking either
    /// chooses that size.
    private func iconSizeRow() -> NSView {
        let names = [16: String(localized: "small icon size"), 32: String(localized: "large icon size")]
        var columns: [NSView] = []
        for size in [16, 32] {
            let image = (NSWorkspace.shared.icon(for: .data).copy() as? NSImage) ?? NSImage()
            image.size = NSSize(width: size, height: size)
            let button = NSButton(image: image, target: self, action: #selector(iconSizeChosen(_:)))
            button.isBordered = false
            button.imageScaling = .scaleNone
            button.tag = size
            button.setAccessibilityLabel(names[size])
            let radio = NSButton(radioButtonWithTitle: "", target: self, action: #selector(iconSizeChosen(_:)))
            radio.tag = size
            radio.setAccessibilityLabel(names[size])
            iconSizeButtons.append(button)
            iconSizeRadios.append(radio)
            let column = NSStackView(views: [button, radio])
            column.orientation = .vertical
            column.alignment = .centerX
            column.spacing = 4
            // Both icons stand on one baseline, as in Finder.
            column.distribution = .gravityAreas
            column.setHuggingPriority(.required, for: .vertical)
            columns.append(column)
        }
        let row = row(columns)
        row.spacing = 24
        row.alignment = .bottom
        return indented(row)
    }

    /// Apply to Subfolders… leads, Use as Defaults trails; on two lines when the titles (French
    /// ones are long) do not fit the panel's width side by side.
    private func addButtons(to stack: NSStackView) {
        let apply = NSButton(
            title: String(localized: "Apply to Subfolders…"), target: self, action: #selector(applyToSubfoldersPressed(_:)))
        let defaults = NSButton(
            title: String(localized: "Use as Defaults"), target: self, action: #selector(defaultsPressed(_:)))
        for button in [apply, defaults] {
            button.controlSize = .small
            button.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        }
        applyButtons.append(apply)
        defaultsButtons.append(defaults)
        let restoreTitle = String(localized: "Restore to Defaults")
        let width = Self.contentWidth - 2 * Self.inset
        defaults.title = restoreTitle
        let defaultsWidth = defaults.fittingSize.width
        defaults.title = String(localized: "Use as Defaults")
        let fits = apply.fittingSize.width + 8 + max(defaultsWidth, defaults.fittingSize.width) <= width
        let spacer = { () -> NSView in
            let view = NSView()
            view.setContentHuggingPriority(.init(1), for: .horizontal)
            return view
        }
        if fits {
            let line = row([apply, spacer(), defaults])
            line.widthAnchor.constraint(equalToConstant: width).isActive = true
            stack.addArrangedSubview(line)
        } else {
            for views in [[apply, spacer()], [spacer(), defaults]] {
                let line = row(views)
                line.widthAnchor.constraint(equalToConstant: width).isActive = true
                stack.addArrangedSubview(line)
            }
        }
    }

    // MARK: Actions (the user's choices, through the window, for its folder)

    @objc private func sortChosen(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String, let key = SortKey(rawValue: raw) else {
            return
        }
        target?.userChoseSortBy(key)
    }

    @objc private func iconSizeChosen(_ sender: NSButton) {
        let size = sender.tag
        target?.userChanged { $0.iconSize = size }
        refresh()
    }

    @objc private func textSizeChosen(_ sender: NSPopUpButton) {
        let size = sender.selectedTag()
        target?.userChanged { $0.textSize = size }
    }

    @objc private func columnToggled(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let column = ListColumn(rawValue: raw) else { return }
        target?.userSetColumns([(column, sender.state == .on)])
    }

    @objc private func relativeDatesToggled(_ sender: NSButton) {
        let on = sender.state == .on
        target?.userChanged { $0.useRelativeDates = on }
    }

    @objc private func calculateSizesToggled(_ sender: NSButton) {
        let on = sender.state == .on
        target?.userChanged { $0.calculateAllSizes = on }
    }

    @objc private func iconPreviewToggled(_ sender: NSButton) {
        let on = sender.state == .on
        target?.userChanged { $0.showIconPreview = on }
    }

    /// As the status bar's slider: the thumbnails follow while it moves, and the size it is let
    /// go at is recorded.
    @objc private func thumbnailSliderMoved(_ sender: NSSlider) {
        let type = NSApp.currentEvent?.type
        let isFinal = type != .leftMouseDown && type != .leftMouseDragged
        let size = sender.doubleValue.rounded()
        updateThumbnailSizeLabel(size)
        target?.fileArea.userSetThumbnailSize(size, final: isFinal)
    }

    @objc private func applyToSubfoldersPressed(_ sender: Any?) {
        guard let target else { return }
        Task { await target.applyViewOptionsToSubfolders() }
    }

    @objc private func defaultsPressed(_ sender: Any?) {
        if showsRestore {
            target?.userRestoredDefaults()
        } else {
            target?.userUsedAsDefaults()
        }
        refresh()
    }

    // MARK: Scripted verification

    /// The controls `simulate` knows.
    static let scriptControls: Set<String> = [
        "sortby", "iconsize", "textsize", "column", "relativedates", "calcsizes", "iconpreview", "thumbsize",
    ]

    /// `vo <control> <value>`: sets a control as the user does and sends its action. False when
    /// the control is unknown, the value is not one of its choices, or it is disabled.
    func simulate(_ control: String, _ value: String) -> Bool {
        let words = value.split(separator: " ").map(String.init)
        let on = words.last == "on"
        switch control {
        case "sortby":
            let popup = shownScope == .thumbnails ? thumbnailsSortPopup : listSortPopup
            // Version and Comments are offered only while they are the sort: a script choosing
            // one otherwise finds no item, as a user would.
            guard popup.isEnabled,
                let index = popup.itemArray.firstIndex(where: { $0.representedObject as? String == value })
            else { return false }
            popup.selectItem(at: index)
            return send(popup)
        case "iconsize":
            guard let radio = iconSizeRadios.first(where: { String($0.tag) == value }), radio.isEnabled else {
                return false
            }
            radio.state = .on
            return send(radio)
        case "textsize":
            guard let size = Int(value), textSizePopup.isEnabled, textSizePopup.selectItem(withTag: size) else {
                return false
            }
            return send(textSizePopup)
        case "column":
            guard words.count == 2, let column = ListColumn(rawValue: words[0]), let box = columnBoxes[column] else {
                return false
            }
            box.state = on ? .on : .off
            return send(box)
        case "relativedates", "calcsizes", "iconpreview":
            let box = control == "relativedates" ? relativeDatesBox : control == "calcsizes" ? calculateSizesBox : iconPreviewBox
            box.state = on ? .on : .off
            return send(box)
        case "thumbsize":
            guard let size = Double(value), shownScope == .thumbnails else { return false }
            thumbnailSlider.doubleValue = size
            return send(thumbnailSlider)
        default:
            return false
        }
    }

    /// Use as Defaults, or Restore to Defaults (the Option alternate), as a click does.
    func pressDefaultsButton(restore: Bool) -> Bool {
        updateDefaultsButtons(option: restore)
        let shown = shownScope == .thumbnails ? 1 : 0
        guard defaultsButtons.indices.contains(shown) else { return false }
        let pressed = send(defaultsButtons[shown])
        updateDefaultsButtons(option: false)
        return pressed
    }

    private func send(_ control: NSControl) -> Bool {
        guard control.isEnabled, let action = control.action else { return false }
        return control.sendAction(action, to: control.target)
    }

    func scriptState() -> String {
        func onOff(_ button: NSButton) -> String { button.state == .on ? "on" : "off" }
        func enabled(_ control: NSControl) -> String { control.isEnabled ? "enabled" : "disabled" }
        let scope = shownScope ?? .list
        let sortPopup = scope == .thumbnails ? thumbnailsSortPopup : listSortPopup
        let sort = sortPopup.selectedItem?.representedObject as? String ?? "-"
        let items = sortPopup.itemArray.compactMap { $0.representedObject as? String }.joined(separator: ",")
        var lines = [
            "viewoptions: title=\(panel.title) scope=\(scope.rawValue) visible=\(isShown)",
            "  sortby=\(sort) [\(items)] \(enabled(sortPopup))",
        ]
        switch scope {
        case .list:
            let icon = iconSizeRadios.first { $0.state == .on }.map { String($0.tag) } ?? "-"
            let columns = ListColumn.optionsOrder.compactMap { column in
                columnBoxes[column].map { "\(column.rawValue)=\(onOff($0))" }
            }
            lines.append(
                "  iconsize=\(icon) \(enabled(iconSizeRadios[0])) textsize=\(textSizePopup.selectedTag()) "
                    + enabled(textSizePopup))
            lines.append("  columns: \(columns.joined(separator: " ")) \(enabled(columnBoxes[.size]!))")
            lines.append(
                "  relativedates=\(onOff(relativeDatesBox)) calcsizes=\(onOff(calculateSizesBox)) "
                    + "iconpreview=\(onOff(iconPreviewBox)) \(enabled(relativeDatesBox))")
        case .thumbnails:
            lines.append(
                "  thumbsize=\(Int(thumbnailSlider.doubleValue.rounded())) label=\(thumbnailSizeLabel.stringValue) "
                    + enabled(thumbnailSlider))
        }
        let index = scope == .thumbnails ? 1 : 0
        lines.append(
            "  applysubfolders=\(enabled(applyButtons[index])) "
                + "useAsDefaults=\(canUseAsDefaults ? "enabled" : "disabled") "
                + "restore=\(canRestoreDefaults ? "enabled" : "disabled") button=\"\(defaultsButtons[index].title)\"")
        return lines.joined(separator: "\n")
    }
}
