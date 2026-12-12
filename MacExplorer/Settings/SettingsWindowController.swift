import AppKit
import UniformTypeIdentifiers

/// Native Settings window (`⌘,`) for configuring Mac Explorer preferences (default terminal,
/// hidden files visibility).
@MainActor final class SettingsWindowController: NSWindowController {
    private let preferences: AppPreferences
    private let terminalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let hiddenFilesCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var terminalChoices: [TerminalLauncher.AppChoice] = []
    private var preferencesObserver: NSObjectProtocol?

    init(preferences: AppPreferences) {
        self.preferences = preferences
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 150),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = String(localized: "Settings")
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        buildContent(in: window)
        refreshControls()

        preferencesObserver = NotificationCenter.default.addObserver(
            forName: AppPreferences.showHiddenFilesDidChange, object: preferences, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshControls() }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    isolated deinit {
        if let preferencesObserver { NotificationCenter.default.removeObserver(preferencesObserver) }
    }

    func show() {
        refreshControls()
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func buildContent(in window: NSWindow) {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let terminalLabel = NSTextField(labelWithString: String(localized: "Default Terminal:"))
        terminalLabel.alignment = .right

        terminalPopup.target = self
        terminalPopup.action = #selector(terminalSelectionChanged(_:))
        terminalPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let filesLabel = NSTextField(labelWithString: String(localized: "Files:"))
        filesLabel.alignment = .right

        hiddenFilesCheckbox.title = String(localized: "Show hidden files")
        hiddenFilesCheckbox.target = self
        hiddenFilesCheckbox.action = #selector(hiddenFilesToggled(_:))

        let grid = NSGridView(views: [
            [terminalLabel, terminalPopup],
            [filesLabel, hiddenFilesCheckbox],
        ])
        grid.rowSpacing = 14
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.row(at: 0).yPlacement = .center
        grid.row(at: 1).yPlacement = .center
        grid.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: 24),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            grid.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24),
            terminalPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
        ])

        window.contentView = root
    }

    func refreshControls() {
        terminalChoices = TerminalLauncher.availableTerminals(preferences: preferences)
        terminalPopup.removeAllItems()

        for (index, choice) in terminalChoices.enumerated() {
            let item = NSMenuItem(title: choice.name, action: nil, keyEquivalent: "")
            let icon = NSWorkspace.shared.icon(forFile: choice.url.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            item.tag = index
            terminalPopup.menu?.addItem(item)
        }

        if !terminalChoices.isEmpty {
            terminalPopup.menu?.addItem(.separator())
        }
        let chooseItem = NSMenuItem(title: String(localized: "Choose Application…"), action: nil, keyEquivalent: "")
        chooseItem.tag = -1
        terminalPopup.menu?.addItem(chooseItem)

        if let resolved = TerminalLauncher.resolvedTerminalURL(preferences: preferences)?.standardizedFileURL.path,
            let index = terminalChoices.firstIndex(where: { $0.url.standardizedFileURL.path == resolved })
        {
            terminalPopup.selectItem(withTag: index)
        } else if !terminalChoices.isEmpty {
            terminalPopup.selectItem(at: 0)
        }

        hiddenFilesCheckbox.state = preferences.showHiddenFiles ? .on : .off
    }

    @objc private func terminalSelectionChanged(_ sender: NSPopUpButton) {
        let tag = sender.selectedTag()
        if tag == -1 {
            chooseCustomTerminal()
            return
        }
        guard terminalChoices.indices.contains(tag) else { return }
        preferences.defaultTerminalPath = terminalChoices[tag].url.standardizedFileURL.path
    }

    private func chooseCustomTerminal() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Default Terminal")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor in
                guard let self else { return }
                if response == .OK, let url = panel.url {
                    self.preferences.defaultTerminalPath = url.standardizedFileURL.path
                }
                self.refreshControls()
            }
        }
    }

    @objc private func hiddenFilesToggled(_ sender: NSButton) {
        preferences.showHiddenFiles = sender.state == .on
    }
}
