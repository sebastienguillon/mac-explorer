import AppKit

/// Everything to the right of the sidebar: the file list and the preview pane side by side,
/// both starting below the toolbar and the path row. Neither reaches the top of the window.
///
/// Why `backdrop` is there (2026-12, macOS 27.2): macOS paints the backing behind the toolbar
/// and the path row only as wide as a scroll view that lies under them. When the two panes
/// reached the top of the window, as a split view item's content normally does, that scroll
/// view was the list alone: the toolbar was one shade above the list and another above the
/// preview pane, and the line between the panes ran up through it. `backdrop` is an empty
/// scroll view as wide as both panes, so the backing is painted in one piece across them.
///
/// Painting a band here instead, with no scroll view under the toolbar, was tried: macOS then
/// rules a line between the toolbar and the path row, and `titlebarSeparatorStyle = .none` did
/// not remove it in an off-screen rendering.
final class ContentAreaViewController: NSViewController {
    let panes: NSViewController
    let backdrop = NSScrollView()

    init(panes: NSViewController) {
        self.panes = panes
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))

        backdrop.frame = root.bounds
        backdrop.autoresizingMask = [.width, .height]
        backdrop.setAccessibilityElement(false)
        root.addSubview(backdrop)

        addChild(panes)
        panes.view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(panes.view)
        NSLayoutConstraint.activate([
            panes.view.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            panes.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            panes.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            panes.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
    }
}
