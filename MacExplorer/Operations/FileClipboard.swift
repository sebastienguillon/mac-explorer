import AppKit

/// Manages Copy, Windows-like Cut (`⌘X` → `⌘V`), and Copy as Pathname on an `NSPasteboard`.
///
/// Cut state is tied to `pasteboard.changeCount`: if the user copies anything else in any app,
/// cut mode cancels automatically so a stale cut never unexpectedly moves old files.
@MainActor final class FileClipboard {
    static let didChangeNotification = Notification.Name("MXFileClipboardDidChange")

    private let pasteboard: NSPasteboard
    private var cutChangeCount: Int?
    /// Raw UTF-8 byte keys of canonicalized paths currently marked as cut (safe across NFC/NFD).
    private var cutPathKeys: Set<[UInt8]> = []
    private var cutURLs: [URL] = []

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    /// True if files were cut in this app and the pasteboard has not changed since.
    var isCutMode: Bool {
        guard let cutChangeCount, pasteboard.changeCount == cutChangeCount, !cutURLs.isEmpty else {
            return false
        }
        return true
    }

    /// Returns whether `path` is currently visually marked as cut.
    func isCut(path: String) -> Bool {
        guard isCutMode else { return false }
        let normal = FolderPath.normalised(path)
        return cutPathKeys.contains(Array(normal.utf8))
    }

    /// Number of file URLs currently on the pasteboard (reads types cheaply without loading data).
    var fileCount: Int {
        fileURLs().count
    }

    var hasFiles: Bool {
        if isCutMode { return true }
        return pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    func fileURLs() -> [URL] {
        if isCutMode { return cutURLs }
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    /// Copies file URLs to the pasteboard (clears any active cut state).
    func copy(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        writeURLs(urls)
        clearCutState(notify: true)
    }

    /// Windows-like Cut: places file URLs on the pasteboard and marks them for Move on Paste.
    func cut(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        writeURLs(urls)
        cutChangeCount = pasteboard.changeCount
        cutURLs = urls
        cutPathKeys = Set(urls.map { Array(FolderPath.normalised(FolderIdentity.fileSystemPath($0)).utf8) })
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    /// Copies newline-separated POSIX paths as plain text (clears any active cut state).
    func copyPaths(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let text = urls.map(FolderIdentity.fileSystemPath).joined(separator: "\n")
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        clearCutState(notify: true)
    }

    /// Changes whenever anything is written to the pasteboard, by this app or another.
    var changeCount: Int { pasteboard.changeCount }

    /// The items on the pasteboard have all been moved (a cut pasted, or Move Items Here), so
    /// they are no longer where it says: a second Paste has nothing left to paste, as on
    /// Windows. Left alone if something else has been copied since `count` was read.
    func clearAfterMove(ifUnchangedSince count: Int) {
        if pasteboard.changeCount == count { pasteboard.clearContents() }
        clearCutState(notify: true)
    }

    /// Cancels an active Cut (e.g., on Escape or after Paste finishes moving only some items).
    func cancelCut() {
        guard cutChangeCount != nil else { return }
        clearCutState(notify: true)
    }

    /// Invalidates stale cut state if another app wrote to the pasteboard.
    func syncWithPasteboard() {
        guard let cutChangeCount, pasteboard.changeCount != cutChangeCount else { return }
        clearCutState(notify: true)
    }

    private func writeURLs(_ urls: [URL]) {
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
    }

    private func clearCutState(notify: Bool) {
        let hadCut = cutChangeCount != nil || !cutPathKeys.isEmpty
        cutChangeCount = nil
        cutPathKeys.removeAll()
        cutURLs.removeAll()
        if notify || hadCut {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
}
