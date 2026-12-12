import AppKit

/// Clean inline rename controller shared by List view and Thumbnail view.
///
/// Guarantees:
/// - Always removes its local mouse-click `NSEvent` monitor in both `end()` and `deinit`.
/// - Cleanly detaches on folder navigation or window close, even if an async rename/sheet is
///   in flight, so it can never corrupt a newly navigated folder.
@MainActor final class InlineRenameSession: NSObject, NSTextFieldDelegate {
    let entry: FileEntry
    let folderPath: String
    private weak var hostView: NSView?
    private weak var anchorView: NSView?
    private let operations: FileOperations
    private let field = NSTextField(string: "")
    private var clickMonitor: Any?
    private var isOver = false
    private(set) var isCommitting = false
    private var detached = false
    private let onEnd: @MainActor (_ renamedTo: String?) -> Void

    init(
        entry: FileEntry,
        folderPath: String,
        hostView: NSView,
        anchorView: NSView,
        frame: NSRect,
        font: NSFont,
        alignment: NSTextAlignment,
        operations: FileOperations,
        onEnd: @escaping @MainActor (_ renamedTo: String?) -> Void
    ) {
        self.entry = entry
        self.folderPath = folderPath
        self.hostView = hostView
        self.anchorView = anchorView
        self.operations = operations
        self.onEnd = onEnd
        super.init()

        field.stringValue = entry.displayName
        field.font = font
        field.alignment = alignment
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = true
        field.bezelStyle = .squareBezel
        field.focusRingType = .default
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.frame = frame

        anchorView.isHidden = true
        hostView.addSubview(field)
        hostView.window?.makeFirstResponder(field)
        selectStem()
        installClickMonitor()
    }

    isolated deinit {
        removeClickMonitor()
    }

    /// Aborts editing immediately (used on Escape, folder navigation, or window close).
    func cancel() {
        detached = true
        finish(renamedTo: nil)
    }

    /// Detaches on folder navigation / window close: if not committing, attempts a quiet commit
    /// when valid without prompting; always removes UI and stops any further reopening.
    func endQuietly() {
        detached = true
        guard !isOver else { return }
        if isCommitting {
            teardownUI()
            isOver = true
            return
        }
        let typed = currentText
        teardownUI()
        isOver = true
        onEnd(nil)
        if case .valid(let diskName) = FileOperations.validateRename(typed: typed, currentDiskName: entry.name),
            !(diskName.hasPrefix(".") && !entry.name.hasPrefix("."))
        {
            let url = entry.url
            let fileID = entry.fileID
            let ops = operations
            Task { @MainActor in
                _ = await ops.rename(url: url, expectedFileID: fileID, to: typed, window: nil, quietly: true)
            }
        }
    }

    func commit() {
        guard !isOver, !isCommitting else { return }
        isCommitting = true
        let typed = currentText
        let window = field.window
        removeClickMonitor()
        field.isEditable = false

        Task { @MainActor [weak self] in
            guard let self else { return }
            let renamed = await self.operations.rename(
                url: self.entry.url, expectedFileID: self.entry.fileID, to: typed, window: window)
            self.isCommitting = false
            if self.detached || self.isOver {
                self.teardownUI()
                return
            }
            self.finish(renamedTo: renamed?.lastPathComponent)
        }
    }

    private var currentText: String {
        field.currentEditor()?.string ?? field.stringValue
    }

    private func selectStem() {
        guard let editor = field.currentEditor() else { return }
        let name = field.stringValue as NSString
        if !entry.isFolder, let dot = field.stringValue.lastIndex(of: "."), dot != field.stringValue.startIndex {
            let stemLength = field.stringValue[..<dot].utf16.count
            editor.selectedRange = NSRange(location: 0, length: stemLength)
        } else {
            editor.selectedRange = NSRange(location: 0, length: name.length)
        }
    }

    private func installClickMonitor() {
        removeClickMonitor()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            guard let self, !self.isOver, !self.isCommitting else { return event }
            guard event.window === self.field.window else { return event }
            let point = self.field.convert(event.locationInWindow, from: nil)
            if !self.field.bounds.contains(point) {
                self.commit()
            }
            return event
        }
    }

    private func removeClickMonitor() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
    }

    private func teardownUI() {
        removeClickMonitor()
        field.delegate = nil
        field.abortEditing()
        field.removeFromSuperview()
        anchorView?.isHidden = false
    }

    private func finish(renamedTo name: String?) {
        guard !isOver else { return }
        isOver = true
        let returnFocusTo = hostView
        teardownUI()
        if let returnFocusTo, returnFocusTo.window != nil {
            returnFocusTo.window?.makeFirstResponder(returnFocusTo)
        }
        onEnd(name)
    }

    // MARK: NSTextFieldDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            commit()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancel()
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isOver, !isCommitting else { return }
        commit()
    }
}
