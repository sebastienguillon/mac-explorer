import AppKit

/// Application menu bar following macOS conventions and Finder keyboard shortcuts.
enum MainMenu {
    static func build() -> NSMenu {
        let main = NSMenu()
        main.addItem(submenu(appMenu()))
        main.addItem(submenu(fileMenu()))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(viewMenu()))
        main.addItem(submenu(goMenu()))
        let window = windowMenu()
        main.addItem(submenu(window))
        let help = NSMenu(title: String(localized: "Help"))
        main.addItem(submenu(help))
        NSApp.windowsMenu = window
        NSApp.helpMenu = help
        return main
    }

    private static func appMenu() -> NSMenu {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Mac Explorer"
        let menu = NSMenu(title: name)
        menu.addItem(item(String(localized: "About \(name)"), #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Settings…"), #selector(AppDelegate.openSettings(_:)), ","))
        menu.addItem(.separator())
        let services = NSMenuItem(title: String(localized: "Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: String(localized: "Services"))
        services.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        menu.addItem(services)
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Hide \(name)"), #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(
            item(String(localized: "Hide Others"), #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(item(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Quit \(name)"), #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    private static func fileMenu() -> NSMenu {
        typealias B = BrowserWindowController
        let menu = NSMenu(title: String(localized: "File"))
        menu.addItem(item(String(localized: "New Window"), #selector(AppDelegate.newWindow(_:)), "n"))
        menu.addItem(item(String(localized: "New Folder"), #selector(B.newFolder(_:)), "n", [.command, .shift]))
        menu.addItem(item(String(localized: "New File"), #selector(B.newFile(_:))))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Open"), #selector(B.openSelection(_:)), "o"))
        menu.addItem(alternate(String(localized: "Open in New Window"), #selector(B.openInNewWindow(_:)), "o"))
        menu.addItem(item(String(localized: "Quick Look"), #selector(B.toggleQuickLook(_:)), " ", []))
        menu.addItem(item(String(localized: "Open in Terminal"), #selector(B.openInTerminal(_:)), "t", [.command, .control]))
        menu.addItem(item(String(localized: "Show in Finder"), #selector(B.revealInFinder(_:))))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Rename"), #selector(B.renameSelection(_:))))
        menu.addItem(item(String(localized: "Duplicate"), #selector(B.duplicateSelection(_:)), "d"))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Move to Trash"), #selector(B.moveToTrash(_:)), deleteKey))
        menu.addItem(alternate(String(localized: "Delete Immediately…"), #selector(B.deleteImmediately(_:)), deleteKey))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Close Window"), #selector(NSWindow.performClose(_:)), "w"))
        return menu
    }

    private static func editMenu() -> NSMenu {
        typealias B = BrowserWindowController
        let menu = NSMenu(title: String(localized: "Edit"))
        menu.addItem(item(String(localized: "Undo"), Selector(("undo:")), "z"))
        menu.addItem(item(String(localized: "Redo"), Selector(("redo:")), "z", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Cut"), #selector(NSText.cut(_:)), "x"))
        menu.addItem(item(String(localized: "Copy"), #selector(NSText.copy(_:)), "c"))
        menu.addItem(alternate(String(localized: "Copy as Pathname"), #selector(B.copyPathToClipboard(_:)), "c"))
        menu.addItem(item(String(localized: "Paste"), #selector(NSText.paste(_:)), "v"))
        menu.addItem(alternate(String(localized: "Move Items Here"), #selector(B.moveItemsHere(_:)), "v"))
        menu.addItem(item(String(localized: "Select All"), #selector(NSText.selectAll(_:)), "a"))
        return menu
    }

    private static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "View"))
        menu.addItem(item(String(localized: "as Thumbnails"), #selector(BrowserWindowController.showAsThumbnails(_:)), "1"))
        menu.addItem(item(String(localized: "as List"), #selector(BrowserWindowController.showAsList(_:)), "2"))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Show View Options"), #selector(AppDelegate.toggleViewOptions(_:)), "j"))
        menu.addItem(
            item(String(localized: "Increase Icon Size"), #selector(BrowserWindowController.increaseIconSize(_:)), "+"))
        menu.addItem(
            item(String(localized: "Decrease Icon Size"), #selector(BrowserWindowController.decreaseIconSize(_:)), "-"))
        menu.addItem(.separator())
        menu.addItem(
            item(String(localized: "Hide Sidebar"), #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]))
        menu.addItem(
            item(String(localized: "Hide Preview"), #selector(BrowserWindowController.togglePreviewPane(_:)), "p", [.command, .shift]))
        menu.addItem(
            item(String(localized: "Show Hidden Files"), #selector(AppDelegate.toggleHiddenFiles(_:)), ".", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Hide Toolbar"), #selector(NSWindow.toggleToolbarShown(_:)), "t", [.command, .option]))
        menu.addItem(item(String(localized: "Customize Toolbar…"), #selector(NSWindow.runToolbarCustomizationPalette(_:))))
        return menu
    }

    private static func goMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Go"))
        typealias B = BrowserWindowController
        menu.addItem(item(String(localized: "Back"), #selector(B.goBack(_:)), "["))
        menu.addItem(item(String(localized: "Forward"), #selector(B.goForward(_:)), "]"))
        menu.addItem(item(String(localized: "Enclosing Folder"), #selector(B.goToEnclosingFolder(_:)), upArrow))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Home"), #selector(B.goHome(_:)), "h", [.command, .shift]))
        menu.addItem(item(String(localized: "Desktop"), #selector(B.goDesktop(_:)), "d", [.command, .shift]))
        menu.addItem(item(String(localized: "Documents"), #selector(B.goDocuments(_:)), "o", [.command, .shift]))
        menu.addItem(item(String(localized: "Downloads"), #selector(B.goDownloads(_:)), "l", [.command, .option]))
        menu.addItem(item(String(localized: "Applications"), #selector(B.goApplications(_:)), "a", [.command, .shift]))
        menu.addItem(item(String(localized: "Utilities"), #selector(B.goUtilities(_:)), "u", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Go to Folder…"), #selector(B.goToFolder(_:)), "g", [.command, .shift]))
        let open = item(String(localized: "Open"), #selector(B.openSelection(_:)), downArrow)
        open.isHidden = true
        open.allowsKeyEquivalentWhenHidden = true
        menu.addItem(open)
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        menu.addItem(item(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(item(String(localized: "Zoom"), #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }

    // MARK: Helpers

    private static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func item(
        _ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        return item
    }

    private static func alternate(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = item(title, action, key, [.command, .option])
        item.isAlternate = true
        return item
    }

    static let deleteKey = "\u{8}"
    static let upArrow = arrow(NSUpArrowFunctionKey)
    static let downArrow = arrow(NSDownArrowFunctionKey)

    private static func arrow(_ key: Int) -> String {
        String(Character(UnicodeScalar(UInt16(key))!))
    }
}
