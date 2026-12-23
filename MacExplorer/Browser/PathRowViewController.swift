import AppKit

/// Editable path bar spanning the top of the content area, with the Copy Path button on its
/// left. Return navigates; Escape reverts.
final class PathRowViewController: NSSplitViewItemAccessoryViewController, NSTextFieldDelegate {
    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    /// The Copy Path button was pressed: copy the path this row shows.
    var onCopyPath: (() -> Void)?

    let field: NSTextField = PathField(string: "")
    let copyButton = NSButton()

    var path = "" {
        didSet {
            if field.currentEditor() == nil { field.stringValue = path }
            copyButton.isEnabled = !path.isEmpty
        }
    }

    override func loadView() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 36))
        field.isEditable = true
        field.isSelectable = true
        field.bezelStyle = .roundedBezel
        field.lineBreakMode = .byTruncatingHead
        field.usesSingleLineMode = true
        field.placeholderString = String(localized: "Path")
        field.delegate = self
        field.setAccessibilityLabel(String(localized: "Path"))
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let title = String(localized: "Copy Path")
        copyButton.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: title)
        copyButton.imagePosition = .imageOnly
        copyButton.bezelStyle = .accessoryBarAction
        copyButton.toolTip = String(localized: "Copy this folder’s path to the clipboard")
        copyButton.setAccessibilityLabel(title)
        copyButton.target = self
        copyButton.action = #selector(copyPressed(_:))
        copyButton.isEnabled = !path.isEmpty
        copyButton.translatesAutoresizingMaskIntoConstraints = false
        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        copyButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        host.addSubview(copyButton)
        host.addSubview(field)
        NSLayoutConstraint.activate([
            copyButton.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
            copyButton.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: copyButton.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            host.heightAnchor.constraint(equalToConstant: 36),
        ])
        view = host
    }

    @objc private func copyPressed(_ sender: Any?) {
        onCopyPath?()
    }

    func focus() {
        loadViewIfNeeded()
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            onSubmit?(field.stringValue)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            field.abortEditing()
            field.stringValue = path
            onCancel?()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        field.stringValue = path
    }
}

/// Ensures ⌘↑ and ⌘↓ move the caret while editing the path rather than triggering Go shortcuts.
private final class PathField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard currentEditor() != nil,
            event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
            event.charactersIgnoringModifiers == MainMenu.upArrow || event.charactersIgnoringModifiers == MainMenu.downArrow
        else { return super.performKeyEquivalent(with: event) }
        currentEditor()?.keyDown(with: event)
        return true
    }
}
