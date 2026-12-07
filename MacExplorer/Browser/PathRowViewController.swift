import AppKit

/// The editable path, full width under the toolbar. Return goes there; Escape gives up.
final class PathRowViewController: NSSplitViewItemAccessoryViewController, NSTextFieldDelegate {
    var onSubmit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    let field: NSTextField = PathField(string: "")

    /// The window's folder. Typing is never overwritten while the field is being edited.
    var path = "" {
        didSet {
            if field.currentEditor() == nil { field.stringValue = path }
        }
    }

    override func loadView() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 36))
        field.isEditable = true
        field.isSelectable = true
        field.bezelStyle = .roundedBezel
        // At rest a long path loses its start, so the folder shown stays visible. (A scrollable
        // cell would clip the end instead: the two settings exclude each other.)
        field.lineBreakMode = .byTruncatingHead
        field.usesSingleLineMode = true
        field.placeholderString = String(localized: "Path")
        field.delegate = self
        field.setAccessibilityLabel(String(localized: "Path"))
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        host.addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            host.heightAnchor.constraint(equalToConstant: 36),
        ])
        view = host
    }

    /// Go > Go to Folder… (⇧⌘G): edit the path with all of it selected.
    func focus() {
        loadViewIfNeeded()
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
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
        // Leaving the field without Return keeps the window where it is.
        field.stringValue = path
    }
}

/// ⌘↑ and ⌘↓ are also Go menu shortcuts, and the menu sees key equivalents before the text
/// does (even a disabled item takes the key). While the path is edited they move the caret,
/// as in any text field.
private final class PathField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let editor = currentEditor(), window?.firstResponder === editor, Self.movesCaret(event) {
            editor.keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private static func movesCaret(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .shift])
        guard modifiers == .command, let key = event.charactersIgnoringModifiers else { return false }
        return key == MainMenu.upArrow || key == MainMenu.downArrow
    }
}
