import AppKit

/// A small sheet for work the window waits on: Apply to Subfolders ("Finding subfolders…" with a
/// live count and Cancel, then "Applying view options…"), and long copies and moves (a bar that
/// fills, the amount done, and Stop).
final class ProgressSheet {
    /// What the sheet shows under its bar, read ten times a second.
    struct Status {
        var text: String
        /// 0…1 once the amount of work is known. Nil keeps the bar indeterminate.
        var fraction: Double?
    }

    let window: NSWindow
    private let statusLabel = NSTextField(labelWithString: "")
    private let indicator = NSProgressIndicator()
    private var cancelButton: NSButton?
    private var statusTask: Task<Void, Never>?
    private let cancel: CancelFlag?

    convenience init(title: String, counter: ProgressCounter?, cancel: CancelFlag?) {
        var status: (@MainActor () -> Status)?
        if let counter {
            status = { Status(text: String(localized: "\(counter.value) subfolders found"), fraction: nil) }
        }
        self.init(title: title, cancel: cancel, cancelTitle: String(localized: "Cancel"), status: status)
    }

    init(title: String, cancel: CancelFlag?, cancelTitle: String, status: (@MainActor () -> Status)?) {
        self.cancel = cancel
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        indicator.style = .bar
        indicator.isIndeterminate = true
        indicator.minValue = 0
        indicator.maxValue = 1
        indicator.startAnimation(nil)
        statusLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var views: [NSView] = [titleLabel, indicator]
        if status != nil { views.append(statusLabel) }
        if cancel != nil {
            let button = NSButton(title: cancelTitle, target: nil, action: nil)
            button.keyEquivalent = "\u{1b}"
            button.target = self
            button.action = #selector(cancelPressed(_:))
            views.append(button)
            cancelButton = button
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
            titleLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -40),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -40),
        ])
        window.contentView = content

        if let status {
            // The figures move while the work runs, ten times a second.
            statusTask = Task { [weak self] in
                while !Task.isCancelled {
                    self?.show(status())
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
    }

    private func show(_ status: Status) {
        statusLabel.stringValue = status.text
        if let fraction = status.fraction {
            if indicator.isIndeterminate {
                indicator.stopAnimation(nil)
                indicator.isIndeterminate = false
            }
            indicator.doubleValue = fraction
        }
    }

    @objc private func cancelPressed(_ sender: Any?) {
        cancel?.set()
        // One press is enough; the sheet goes away once the work has wound down.
        cancelButton?.isEnabled = false
    }

    func end() {
        statusTask?.cancel()
        statusTask = nil
        window.sheetParent?.endSheet(window)
    }
}
