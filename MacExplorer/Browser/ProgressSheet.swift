import AppKit

/// A small sheet for work the window waits on (Apply to Subfolders: "Finding subfolders…" with
/// a live count and Cancel, then "Applying view options…").
final class ProgressSheet {
    let window: NSWindow
    private let countLabel = NSTextField(labelWithString: "")
    private var countTask: Task<Void, Never>?
    private let cancel: CancelFlag?

    init(title: String, counter: ProgressCounter?, cancel: CancelFlag?) {
        self.cancel = cancel
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let indicator = NSProgressIndicator()
        indicator.style = .bar
        indicator.isIndeterminate = true
        indicator.startAnimation(nil)
        countLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        countLabel.textColor = .secondaryLabelColor

        var views: [NSView] = [titleLabel, indicator]
        if counter != nil { views.append(countLabel) }
        if cancel != nil {
            let button = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
            button.keyEquivalent = "\u{1b}"
            button.target = self
            button.action = #selector(cancelPressed(_:))
            views.append(button)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        // Cancel sits a little apart from the progress it stops.
        if cancel != nil, views.count >= 2 { stack.setCustomSpacing(16, after: views[views.count - 2]) }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 320),
            indicator.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        window.contentView = content

        if let counter {
            // The count moves while the scan runs, ten times a second.
            countTask = Task { [weak self] in
                while !Task.isCancelled {
                    self?.countLabel.stringValue = String(localized: "\(counter.value) subfolders found")
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
    }

    @objc private func cancelPressed(_ sender: Any?) {
        cancel?.set()
    }

    func end() {
        countTask?.cancel()
        countTask = nil
        window.sheetParent?.endSheet(window)
    }
}
