import AppKit

/// The preview pane on the right: a large Quick Look thumbnail and the item's details.
/// With nothing selected it describes the folder itself.
final class PreviewViewController: NSViewController {
    private let imageView = NSImageView()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let detailsGrid = NSGridView()
    private var loadTask: Task<Void, Never>?
    /// The item whose image is shown, and its date: a file saved again needs a new image.
    private var shown: Shown?

    private struct Shown: Equatable {
        let url: URL
        let modified: Date?
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        return formatter
    }()

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        nameLabel.font = .boldSystemFont(ofSize: 15)
        nameLabel.alignment = .center
        nameLabel.maximumNumberOfLines = 4
        summaryLabel.textColor = .secondaryLabelColor
        summaryLabel.alignment = .center
        summaryLabel.lineBreakMode = .byTruncatingTail
        // Nothing in the pane may resist being narrowed: a large image or a long name would
        // otherwise push the pane wider than the user made it.
        for view in [imageView, nameLabel, summaryLabel] as [NSView] {
            for orientation in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
                view.setContentCompressionResistancePriority(.init(1), for: orientation)
                view.setContentHuggingPriority(.init(1), for: orientation)
            }
        }
        detailsGrid.rowSpacing = 4
        detailsGrid.columnSpacing = 8

        let stack = NSStackView(views: [imageView, nameLabel, summaryLabel, detailsGrid])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(18, after: summaryLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        let imageHeight = imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor)
        imageHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -16),
            imageView.widthAnchor.constraint(equalTo: stack.widthAnchor),
            imageHeight,
            imageView.heightAnchor.constraint(lessThanOrEqualToConstant: 420),
            nameLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            summaryLabel.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            detailsGrid.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        ])
        view = root
    }

    /// Shows the selection, or `folder` when nothing is selected.
    func show(selection: [FileNode], folder: FileNode?) {
        loadViewIfNeeded()
        if selection.count > 1 {
            showMany(selection.count)
        } else if let node = selection.first ?? folder {
            showOne(node)
        } else {
            clear()
        }
    }

    private func showOne(_ node: FileNode) {
        let entry = node.entry
        nameLabel.stringValue = node.displayName
        var summary = entry.kind
        if let size = entry.size {
            summary += " – " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        summaryLabel.stringValue = summary
        setDetails([
            (String(localized: "Created"), entry.created.map(Self.dateFormatter.string(from:))),
            (String(localized: "Modified"), entry.modified.map(Self.dateFormatter.string(from:))),
        ])

        // A folder's date changes with its items, not its image (see ThumbnailCache).
        let item = Shown(url: entry.url, modified: entry.isFolder ? nil : entry.modified)
        guard shown != item else { return }
        let isSameItem = shown?.url == entry.url
        shown = item
        loadTask?.cancel()
        let scale = view.window?.backingScaleFactor ?? 2
        if let cached = ThumbnailCache.shared.cachedThumbnail(for: entry, pointSize: 512, scale: scale) {
            imageView.image = cached
            return
        }
        // The same file changed: its old image stays until the new one is ready.
        if !isSameItem { imageView.image = node.icon }
        loadTask = Task { [weak self] in
            let image = await ThumbnailCache.shared.thumbnail(for: entry, pointSize: 512, scale: scale)
            guard let self, !Task.isCancelled, self.shown == item else { return }
            if let image {
                self.imageView.image = image
            } else if isSameItem {
                self.imageView.image = node.icon
            }
        }
    }

    private func showMany(_ count: Int) {
        loadTask?.cancel()
        shown = nil
        imageView.image = NSImage(named: NSImage.multipleDocumentsName)
        nameLabel.stringValue = String(localized: "\(count) items")
        summaryLabel.stringValue = ""
        setDetails([])
    }

    private func clear() {
        loadTask?.cancel()
        shown = nil
        imageView.image = nil
        nameLabel.stringValue = ""
        summaryLabel.stringValue = ""
        setDetails([])
    }

    private func setDetails(_ rows: [(String, String?)]) {
        // removeRow(at:) leaves the row's views in the grid, so take them out first.
        for row in 0..<detailsGrid.numberOfRows {
            for column in 0..<detailsGrid.numberOfColumns {
                detailsGrid.cell(atColumnIndex: column, rowIndex: row).contentView?.removeFromSuperview()
            }
        }
        while detailsGrid.numberOfRows > 0 { detailsGrid.removeRow(at: 0) }
        for (title, value) in rows {
            guard let value else { continue }
            let titleLabel = NSTextField(labelWithString: title)
            titleLabel.textColor = .secondaryLabelColor
            titleLabel.alignment = .right
            let valueLabel = NSTextField(labelWithString: value)
            valueLabel.lineBreakMode = .byTruncatingTail
            valueLabel.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            detailsGrid.addRow(with: [titleLabel, valueLabel])
        }
        if detailsGrid.numberOfColumns > 0 { detailsGrid.column(at: 0).xPlacement = .trailing }
    }
}
