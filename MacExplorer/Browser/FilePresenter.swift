import AppKit

/// A way of showing a folder's items: the list or the thumbnails. Both show the same nodes;
/// the file area keeps the selection when switching between them.
protocol FilePresenter: AnyObject {
    var view: NSView { get set }
    var selectedNodes: [FileNode] { get }
    var hasSelection: Bool { get }
    var firstResponderView: NSView { get }
    var onSelectionChange: (() -> Void)? { get set }
    var onOpen: (([FileNode]) -> Void)? { get set }
    /// Returns whether the item at `path` is currently marked as Cut (for dimmed appearance).
    var isCutPath: ((String) -> Bool)? { get set }
    /// Builds a right-click context menu for `clickedNodes` (or nil when clicking empty background).
    var onContextMenu: (([FileNode]?) -> NSMenu?)? { get set }
    /// Return/Enter key pressed (returns true if handled, e.g. start inline rename).
    var onReturnKey: (() -> Bool)? { get set }
    /// Space key pressed (returns true if handled, e.g. Quick Look).
    var onSpaceKey: (() -> Bool)? { get set }
    /// Escape key pressed (returns true if handled, e.g. cancel Cut).
    var onEscapeKey: (() -> Bool)? { get set }
    /// A drag hovers over one of the folders shown, or over the folder itself (nil): what
    /// dropping there would do.
    var onValidateDrop: ((any NSDraggingInfo, FileNode?) -> NSDragOperation)? { get set }
    /// The drag was released there. Returns whether the drop was taken.
    var onAcceptDrop: ((any NSDraggingInfo, FileNode?) -> Bool)? { get set }
    /// Whether items may be dragged out of this presenter now.
    var canDragItems: (() -> Bool)? { get set }
    /// That drag ended, with what the destination did with the items.
    var onDragEnded: (([URL], NSDragOperation) -> Void)? { get set }

    /// Shows `nodes` in order and selects those whose raw UTF-8 names are in `names`.
    func display(_ nodes: [FileNode], selecting names: Set<[UInt8]>, scrollToTop: Bool)

    /// Selects the nodes whose raw UTF-8 names are in `names` without reloading all rows.
    func select(names: Set<[UInt8]>)

    /// Updates visual dimming for items currently in Cut state.
    func refreshCutAppearance()

    /// Starts an inline rename session over `node`'s label in this presenter.
    func beginInlineRename(
        for node: FileNode,
        folderPath: String,
        operations: FileOperations,
        onEnd: @escaping @MainActor (_ renamedTo: String?) -> Void
    ) -> InlineRenameSession?
}

extension FilePresenter {
    func display(_ nodes: [FileNode], selecting names: Set<String>, scrollToTop: Bool) {
        display(nodes, selecting: Set(names.map { Array($0.utf8) }), scrollToTop: scrollToTop)
    }
}
