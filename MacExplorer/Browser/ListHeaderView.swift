import AppKit

/// The list's header. It tells the list when the user starts and stops working in it.
///
/// AppKit's own tracking loop runs inside `mouseDown` and returns when the mouse is released,
/// whether the user dragged a divider, dragged a header to a new place or clicked to sort. The
/// list uses the two moments to keep AppKit from resizing other columns during a divider drag,
/// to record the dragged width once, and to show exactly what the folder reopens with.
final class ListHeaderView: NSTableHeaderView {
    var onTrackingBegan: (() -> Void)?
    var onTrackingEnded: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onTrackingBegan?()
        super.mouseDown(with: event)
        onTrackingEnded?()
    }
}
