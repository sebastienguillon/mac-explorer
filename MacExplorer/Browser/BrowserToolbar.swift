import AppKit

/// The browser window's toolbar. For now: Back/Forward, the layout switcher and the preview
/// toggle; the rest of Finder's palette comes later.
final class BrowserToolbar: NSObject, NSToolbarDelegate {
    static let navigation = NSToolbarItem.Identifier("mx.navigation")
    static let layout = NSToolbarItem.Identifier("mx.layout")
    static let preview = NSToolbarItem.Identifier("mx.preview")

    let toolbar = NSToolbar(identifier: "BrowserToolbar")
    private weak var owner: BrowserWindowController?
    private var navigationGroup: NSToolbarItemGroup?
    private var layoutGroup: NSToolbarItemGroup?
    private var currentLayout = FolderViewSettings.defaults.layout
    private var canGoBack = false
    private var canGoForward = false

    init(owner: BrowserWindowController, savesConfiguration: Bool) {
        self.owner = owner
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = savesConfiguration
    }

    func update(layout: FolderLayout, canGoBack: Bool, canGoForward: Bool) {
        currentLayout = layout
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        refresh()
    }

    /// Which layout segment is selected (0 thumbnails, 1 list); scripts check it.
    var selectedLayoutSegment: Int { layoutGroup?.selectedIndex ?? -1 }

    /// What the Back and Forward buttons show (the group does not validate itself).
    var isBackEnabled: Bool { navigationGroup?.subitems.first?.isEnabled ?? canGoBack }
    var isForwardEnabled: Bool { navigationGroup?.subitems.last?.isEnabled ?? canGoForward }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, Self.navigation, .flexibleSpace, Self.layout, Self.preview]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.navigation, Self.layout, Self.preview, .space, .flexibleSpace, .sidebarTrackingSeparator]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch identifier {
        case Self.navigation:
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                images: [symbol("chevron.backward"), symbol("chevron.forward")],
                selectionMode: .momentary,
                labels: [String(localized: "Back"), String(localized: "Forward")],
                target: self, action: #selector(navigationClicked(_:)))
            group.label = String(localized: "Back/Forward")
            group.paletteLabel = group.label
            group.controlRepresentation = .expanded
            group.isNavigational = true
            group.autovalidates = false
            if flag { navigationGroup = group }
            refresh()
            return group
        case Self.layout:
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                images: [symbol("square.grid.2x2"), symbol("list.bullet")],
                selectionMode: .selectOne,
                labels: [String(localized: "Thumbnails"), String(localized: "List")],
                target: self, action: #selector(layoutClicked(_:)))
            group.label = String(localized: "View")
            group.paletteLabel = group.label
            group.controlRepresentation = .expanded
            group.autovalidates = false
            if flag { layoutGroup = group }
            refresh()
            return group
        case Self.preview:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.image = symbol("sidebar.right")
            item.label = String(localized: "Preview")
            item.paletteLabel = item.label
            item.toolTip = String(localized: "Show or hide the preview")
            item.action = #selector(BrowserWindowController.togglePreviewPane(_:))
            item.isBordered = true
            return item
        default:
            return nil
        }
    }

    @objc private func navigationClicked(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { owner?.goBack(sender) } else { owner?.goForward(sender) }
    }

    @objc private func layoutClicked(_ sender: NSToolbarItemGroup) {
        owner?.userChoseLayout(sender.selectedIndex == 0 ? .thumbnails : .list)
    }

    private func refresh() {
        if let navigationGroup, navigationGroup.subitems.count == 2 {
            navigationGroup.subitems[0].isEnabled = canGoBack
            navigationGroup.subitems[1].isEnabled = canGoForward
        }
        layoutGroup?.setSelected(true, at: currentLayout == .thumbnails ? 0 : 1)
    }

    private func symbol(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
    }
}

/// Back and Forward, remembering what was selected in each folder.
struct NavigationHistory {
    struct Entry {
        var url: URL
        var selection: Set<String>
    }

    private(set) var back: [Entry] = []
    private(set) var forward: [Entry] = []
    private let limit = 200

    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    mutating func visit(leaving current: Entry) {
        back.append(current)
        if back.count > limit { back.removeFirst(back.count - limit) }
        forward.removeAll()
    }

    mutating func goBack(from current: Entry) -> Entry? {
        guard let target = back.popLast() else { return nil }
        forward.append(current)
        return target
    }

    mutating func goForward(from current: Entry) -> Entry? {
        guard let target = forward.popLast() else { return nil }
        back.append(current)
        return target
    }

    /// Forgets the folder Back would show (it no longer exists).
    mutating func dropBack() {
        _ = back.popLast()
    }

    /// Forgets the folder Forward would show (it no longer exists).
    mutating func dropForward() {
        _ = forward.popLast()
    }
}
