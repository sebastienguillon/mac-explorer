import AppKit

/// Builds right-click context menus for both selected items and empty folder background.
@MainActor enum ContextMenuBuilder {
    static func itemMenu(for nodes: [FileNode], operations: FileOperations?) -> NSMenu {
        typealias B = BrowserWindowController
        let menu = NSMenu()
        let entries = nodes.map(\.entry)

        let open = add(String(localized: "Open"), #selector(B.openSelection(_:)), to: menu, entries: entries)
        open.keyEquivalent = ""
        let openNew = add(
            String(localized: "Open in New Window"), #selector(B.openInNewWindow(_:)), to: menu, entries: entries,
            alternate: true)
        openNew.keyEquivalentModifierMask = [.option]

        add(String(localized: "Quick Look"), #selector(B.toggleQuickLook(_:)), to: menu, entries: entries)

        if nodes.count == 1, let single = nodes.first, single.entry.isFolder {
            add(String(localized: "Open in Terminal"), #selector(B.openInTerminal(_:)), to: menu, entries: entries)
        }
        add(String(localized: "Show in Finder"), #selector(B.revealInFinder(_:)), to: menu, entries: entries)

        menu.addItem(.separator())

        if nodes.count == 1 {
            add(String(localized: "Rename"), #selector(B.renameSelection(_:)), to: menu, entries: entries)
        }
        add(String(localized: "Duplicate"), #selector(B.duplicateSelection(_:)), to: menu, entries: entries)

        menu.addItem(.separator())

        add(String(localized: "Cut"), #selector(B.cut(_:)), to: menu, entries: entries)
        add(String(localized: "Copy"), #selector(B.copy(_:)), to: menu, entries: entries)
        let copyPath = add(
            String(localized: "Copy as Pathname"), #selector(B.copyPathToClipboard(_:)), to: menu, entries: entries,
            alternate: true)
        copyPath.keyEquivalentModifierMask = [.option]

        menu.addItem(.separator())

        add(String(localized: "Move to Trash"), #selector(B.moveToTrash(_:)), to: menu, entries: entries)
        let deleteNow = add(
            String(localized: "Delete Immediately…"), #selector(B.deleteImmediately(_:)), to: menu, entries: entries,
            alternate: true)
        deleteNow.keyEquivalentModifierMask = [.option]

        return menu
    }

    static func backgroundMenu(operations: FileOperations?) -> NSMenu {
        typealias B = BrowserWindowController
        let menu = NSMenu()

        add(String(localized: "New Folder"), #selector(B.newFolder(_:)), to: menu)
        add(String(localized: "New File"), #selector(B.newFile(_:)), to: menu)

        menu.addItem(.separator())

        operations?.clipboard.syncWithPasteboard()
        let isCut = operations?.clipboard.isCutMode == true
        let pasteTitle = isCut ? String(localized: "Paste (Move Here)") : String(localized: "Paste")
        add(pasteTitle, #selector(B.paste(_:)), to: menu)
        let moveHere = add(
            String(localized: "Move Items Here"), #selector(B.moveItemsHere(_:)), to: menu, alternate: true)
        moveHere.keyEquivalentModifierMask = [.option]

        menu.addItem(.separator())

        add(String(localized: "Open in Terminal"), #selector(B.openInTerminal(_:)), to: menu)
        add(String(localized: "Copy Path"), #selector(B.copyPathToClipboard(_:)), to: menu)
        add(String(localized: "Show in Finder"), #selector(B.revealInFinder(_:)), to: menu)

        menu.addItem(.separator())

        add(String(localized: "Show View Options"), #selector(AppDelegate.toggleViewOptions(_:)), to: menu)

        return menu
    }

    @discardableResult
    private static func add(
        _ title: String,
        _ action: Selector,
        to menu: NSMenu,
        entries: [FileEntry]? = nil,
        alternate: Bool = false
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.representedObject = entries
        item.isAlternate = alternate
        menu.addItem(item)
        return item
    }
}
