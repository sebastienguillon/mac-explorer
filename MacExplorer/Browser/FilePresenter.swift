import AppKit

/// A way of showing a folder's items: the list or the thumbnails. Both show the same nodes;
/// the file area keeps the selection when switching between them.
protocol FilePresenter: AnyObject {
    var view: NSView { get set }
    var selectedNodes: [FileNode] { get }
    var firstResponderView: NSView { get }
    var onSelectionChange: (() -> Void)? { get set }
    var onOpen: (([FileNode]) -> Void)? { get set }

    /// Shows `nodes` in order and selects those named in `names`.
    func display(_ nodes: [FileNode], selecting names: Set<String>, scrollToTop: Bool)
}
