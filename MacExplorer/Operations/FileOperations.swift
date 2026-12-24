import AppKit
import Darwin
import Foundation
import os

/// What the system did with a batch of items. It can succeed for some and fail for others, so
/// both parts are always reported.
nonisolated struct BackendResult: Sendable {
    /// Original location → new location, for each item the system handled.
    var urls: [URL: URL] = [:]
    /// Set when some or all of the items failed.
    var error: (any Error)?

    /// Looked up by path as well: the system may hand back a folder's URL with a trailing slash.
    func result(for original: URL) -> URL? {
        if let exact = urls[original] { return exact }
        let path = original.path
        return urls.first { $0.key.path == path }?.value
    }

    /// The same result, keyed by the URLs that were asked for. The system answers with its own
    /// spelling of each (a trailing slash on a folder, a link in the path resolved), and an
    /// answer that is not recognised would leave an item moved with nobody knowing where.
    func keyed(by requested: [URL]) -> BackendResult {
        func spelling(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        var unmatched = urls
        var keyed: [URL: URL] = [:]
        for url in requested {
            let match =
                unmatched.first { $0.key == url } ?? unmatched.first { $0.key.path == url.path }
                ?? unmatched.first { spelling($0.key) == spelling(url) }
            if let match {
                keyed[url] = match.value
                unmatched[match.key] = nil
            }
        }
        // One asked for and one answered: it is that one, however it is spelled.
        if requested.count == 1, keyed.isEmpty, unmatched.count == 1, let only = unmatched.first {
            keyed[requested[0]] = only.value
            unmatched = [:]
        }
        for (original, moved) in unmatched {
            Log.files.error(
                "The system reported an item this app did not ask about: \(original.path, privacy: .public) → \(moved.path, privacy: .public)")
        }
        return BackendResult(urls: keyed, error: error)
    }
}

/// Abstraction over macOS Finder/Workspace file APIs so tests can run without the real `~/.Trash`
/// or system UI, while production builds lean directly on native `NSWorkspace` & `FileManager`.
nonisolated protocol FileOperationBackend: Sendable {
    func recycle(_ urls: [URL]) async -> BackendResult
    func duplicate(_ urls: [URL]) async -> BackendResult
    @MainActor func revealInFinder(_ urls: [URL])
}

nonisolated struct MacOSFileBackend: FileOperationBackend {
    func recycle(_ urls: [URL]) async -> BackendResult {
        guard !urls.isEmpty else { return BackendResult() }
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.recycle(urls) { newURLs, error in
                continuation.resume(returning: BackendResult(urls: newURLs, error: error).keyed(by: urls))
            }
        }
    }

    func duplicate(_ urls: [URL]) async -> BackendResult {
        guard !urls.isEmpty else { return BackendResult() }
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.duplicate(urls) { newURLs, error in
                continuation.resume(returning: BackendResult(urls: newURLs, error: error).keyed(by: urls))
            }
        }
    }

    @MainActor func revealInFinder(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}

/// Resolution chosen by the user when a Paste/Move encounters an existing item with the same name.
enum ConflictChoice: Equatable, Sendable {
    case keepBoth
    case replace
    case skip
    case stop
}

struct ConflictDecision: Equatable, Sendable {
    let choice: ConflictChoice
    let applyToAll: Bool
}

/// Lean native macOS file-operations layer built on `NSWorkspace`, `FileManager` and `copyfile`.
///
/// - Move to Trash → `NSWorkspace.shared.recycle` (native sound, cross-volume Trash)
/// - Duplicate → `NSWorkspace.shared.duplicate` (native copy naming & APFS copy-on-write clones)
/// - Copy / Move → `FileTransfer` (`copyfile`, as `FileManager` uses, with progress and Stop)
/// - New Folder / New File / Rename / Delete Immediately → `FileManager.default` off the main thread
///
/// Nothing here overwrites or deletes to make room. Replace sends the existing item to the Trash
/// and Undo brings it back. Whatever Undo or Redo cannot do is said in an alert, never skipped
/// in silence.
@MainActor final class FileOperations {
    /// Posted whenever an operation mutates one or more folders.
    /// `userInfo`: `"folders": [String]`, `"select": [String]` (optional), `"targetFolder": String` (optional).
    static let didChangeNotification = Notification.Name("MXFileOperationsDidChange")

    enum RenameValidation: Equatable {
        case valid(String)
        case unchanged
        case invalid(String)
    }

    let clipboard: FileClipboard
    let undoManager: UndoManager
    private let backend: FileOperationBackend
    private let workerQueue = DispatchQueue(
        label: "com.sebastienguillon.MacExplorer.fileops", qos: .userInitiated)
    /// Copies and moves get their own queue: a long one must not hold up a rename elsewhere.
    private let transferQueue = DispatchQueue(
        label: "com.sebastienguillon.MacExplorer.fileops.transfer", qos: .userInitiated, attributes: .concurrent)
    private var undoChain: Task<Void, Never>?
    /// The paste or drop under way, if any.
    private var runningTransfer: Task<[URL], Never>?
    /// Undo and redo steps whose file work has not finished yet.
    private var pendingUndoWork = 0

    /// True while a paste, a drop, or the file work of an undo or redo, is under way. Only one
    /// of those runs at a time: two at once could each take the other's half-made copy for an
    /// item of the user's. A paste or drop asked for meanwhile is refused rather than queued, so
    /// that nothing is copied or moved later than, or other than, what was asked for.
    var isTransferring: Bool { runningTransfer != nil || pendingUndoWork > 0 }

    #if DEBUG
        func waitForPendingUndoWork() async {
            await undoChain?.value
        }
    #endif

    /// Injectable UI hooks (default to real `NSAlert` sheets; overridden in tests).
    var confirmPermanentDelete: (@MainActor ([URL], NSWindow?) async -> Bool)?
    var confirmLeadingDot: (@MainActor (NSWindow?) async -> Bool)?
    var resolveConflict: (@MainActor (String, Int, NSWindow?) async -> ConflictDecision)?
    var presentError: (@MainActor (String, String?, [URL], NSWindow?) async -> Void)?
    /// Called as a paste starts copying or moving, with its progress and Stop flag.
    var transferWillBegin: (@MainActor (TransferSession) -> Void)?

    init(
        clipboard: FileClipboard = FileClipboard(),
        undoManager: UndoManager = UndoManager(),
        backend: FileOperationBackend = MacOSFileBackend()
    ) {
        self.clipboard = clipboard
        self.undoManager = undoManager
        self.undoManager.levelsOfUndo = 50
        self.backend = backend
    }

    // MARK: Protected macOS Paths

    /// Canonical, case-insensitive check preventing accidental Rename/Trash/Delete/Replace of
    /// core macOS user or system directories (fixes raw-string & `/System/Volumes/Data` bypasses).
    nonisolated static func isProtectedItem(_ url: URL) -> Bool {
        let rawPath = FolderIdentity.fileSystemPath(url)
        let resolved = FolderIdentity.canonicalPath(of: url) ?? rawPath
        let normal = FolderPath.normalised(resolved).lowercased()

        let home = FolderPath.normalised(FolderIdentity.canonicalPath(of: FileManager.default.homeDirectoryForCurrentUser) ?? NSHomeDirectory()).lowercased()
        if normal == "/" || normal == home || normal == home + "/.trash" { return true }

        // A mounted volume, wherever it is mounted: renaming, moving or trashing it would act
        // on the whole volume.
        if FileTransfer.isMountPoint(url) { return true }

        let protectedHomeChildren = [
            "desktop", "documents", "downloads", "movies", "music", "pictures",
            "public", "public/drop box", "library", "applications",
        ]
        for child in protectedHomeChildren where normal == home + "/" + child {
            return true
        }

        let protectedSystem = [
            "/applications", "/applications/utilities", "/library", "/system", "/users", "/users/shared", "/volumes",
        ]
        if protectedSystem.contains(normal) { return true }

        // Direct children of /Volumes are mount points or root links.
        if FolderPath.parent(of: normal) == "/volumes" { return true }

        return false
    }

    // MARK: Name Validation & Numbering

    /// Converts Finder-style `/` into disk `:` and validates illegal names (`.`, `..`, empty, NUL).
    nonisolated static func validateRename(typed: String, currentDiskName: String) -> RenameValidation {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unchanged }
        if trimmed.contains("\0") {
            return .invalid(String(localized: "The name contains an invalid character."))
        }
        let diskName = trimmed.replacingOccurrences(of: "/", with: ":")
        if diskName == "." || diskName == ".." {
            return .invalid(String(localized: "“\(trimmed)” is reserved by macOS and can’t be used."))
        }
        if diskName.utf8.elementsEqual(currentDiskName.utf8) {
            return .unchanged
        }
        return .valid(diskName)
    }

    private nonisolated static func itemExists(at url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private nonisolated static func identity(at url: URL) -> FileIdentity? {
        FileIdentity(url)
    }

    /// What Undo holds on to, so that it only ever acts on the item the original action
    /// touched and not on whatever has since taken its name or its place in the Trash.
    private nonisolated enum Mark: Equatable, Sendable {
        /// The item's lasting number on its volume (APFS, HFS+).
        case item(FileIdentity)
        /// FAT and exFAT give items no lasting number: an empty file gets a new one at every
        /// rename. There the path is all there is to go by.
        case pathOnly

        func isStill(at url: URL) -> Bool {
            switch self {
            case .item(let identity): return FileIdentity(url) == identity
            case .pathOnly: return FileIdentity(url) != nil
            }
        }
    }

    /// The mark of the item now at `url`, or nil if nothing is there.
    private nonisolated static func mark(at url: URL) -> Mark? {
        guard let identity = FileIdentity(url) else { return nil }
        let volume = try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsPersistentIDsKey])
        return volume?.volumeSupportsPersistentIDs == false ? .pathOnly : .item(identity)
    }

    nonisolated static func nextAvailableURL(in folder: URL, base: String, extension ext: String? = nil) -> URL {
        for n in 1...10_000 {
            let stem = n == 1 ? base : "\(base) \(n)"
            let name = ext.map { $0.isEmpty ? stem : "\(stem).\($0)" } ?? stem
            let candidate = folder.appendingPathComponent(name)
            if !itemExists(at: candidate) { return candidate }
        }
        let suffix = UUID().uuidString.prefix(8)
        let fallback = ext.map { "\(base) \(suffix).\($0)" } ?? "\(base) \(suffix)"
        return folder.appendingPathComponent(fallback)
    }

    nonisolated static func keepBothURL(for desiredURL: URL) -> URL {
        let folder = desiredURL.deletingLastPathComponent()
        let filename = desiredURL.lastPathComponent
        let isPlainDir = Self.isPlainDirectory(at: desiredURL)
        let (base, ext) = splitName(filename, isPlainFolder: isPlainDir)
        for n in 2...10_000 {
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !itemExists(at: candidate) { return candidate }
        }
        let suffix = UUID().uuidString.prefix(8)
        let fallback = ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)"
        return folder.appendingPathComponent(fallback)
    }

    nonisolated static func copyNameURL(for sourceURL: URL, in folder: URL) -> URL {
        let filename = sourceURL.lastPathComponent
        let isPlainDir = Self.isPlainDirectory(at: sourceURL)
        let (base, ext) = splitName(filename, isPlainFolder: isPlainDir)
        let copyWord = String(localized: "copy")
        for n in 1...10_000 {
            let stem = n == 1 ? "\(base) \(copyWord)" : "\(base) \(copyWord) \(n)"
            let name = ext.isEmpty ? stem : "\(stem).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !itemExists(at: candidate) { return candidate }
        }
        return keepBothURL(for: folder.appendingPathComponent(filename))
    }

    private nonisolated static func splitName(_ name: String, isPlainFolder: Bool) -> (base: String, ext: String) {
        guard !isPlainFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex else {
            return (name, "")
        }
        return (String(name[..<dot]), String(name[name.index(after: dot)...]))
    }

    private nonisolated static func isPlainDirectory(at url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
        return values?.isDirectory == true && values?.isPackage != true
    }

    // MARK: New Folder & New File

    @discardableResult
    func newFolder(in folder: URL, window: NSWindow?) async -> URL? {
        let base = String(localized: "untitled folder")
        do {
            let created: URL = try await onWorker {
                let target = Self.nextAvailableURL(in: folder, base: base)
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                return target
            }
            registerCreation(of: [created], actionName: String(localized: "New Folder"))
            notifyChanged(folders: [folder], select: [created.lastPathComponent], targetFolder: folder)
            return created
        } catch {
            await showError(
                message: String(localized: "The folder couldn’t be created."),
                detail: error.localizedDescription,
                revealURLs: [folder],
                window: window)
            return nil
        }
    }

    @discardableResult
    func newFile(in folder: URL, window: NSWindow?) async -> URL? {
        let base = String(localized: "untitled")
        do {
            let created: URL = try await onWorker {
                let fm = FileManager.default
                for n in 1...10_000 {
                    let name = n == 1 ? "\(base).txt" : "\(base) \(n).txt"
                    let candidate = folder.appendingPathComponent(name)
                    let fd = open(candidate.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o644)
                    if fd >= 0 {
                        close(fd)
                        return candidate
                    }
                    if errno != EEXIST {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }
                guard !fm.fileExists(atPath: folder.appendingPathComponent("\(base).txt").path) else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST))
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST))
            }
            registerCreation(of: [created], actionName: String(localized: "New File"))
            notifyChanged(folders: [folder], select: [created.lastPathComponent], targetFolder: folder)
            return created
        } catch {
            await showError(
                message: String(localized: "The file couldn’t be created."),
                detail: error.localizedDescription,
                revealURLs: [folder],
                window: window)
            return nil
        }
    }

    // MARK: Rename

    @discardableResult
    func rename(
        url: URL,
        expectedFileID: UInt64?,
        to typedName: String,
        window: NSWindow?,
        quietly: Bool = false
    ) async -> URL? {
        let currentName = url.lastPathComponent
        switch Self.validateRename(typed: typedName, currentDiskName: currentName) {
        case .unchanged:
            return nil
        case .invalid(let reason):
            if !quietly {
                await showError(message: reason, detail: nil, revealURLs: [], window: window)
            }
            return nil
        case .valid(let diskName):
            if Self.isProtectedItem(url) {
                if !quietly {
                    await showError(
                        message: String(localized: "“\(currentName)” can’t be renamed because macOS requires it."),
                        detail: nil, revealURLs: [], window: window)
                }
                return nil
            }
            // Confirm if adding a leading dot hides a previously visible item.
            if diskName.hasPrefix(".") && !currentName.hasPrefix(".") {
                if quietly { return nil }
                let allowed = await askLeadingDot(window: window)
                if !allowed { return nil }
            }
            let folder = url.deletingLastPathComponent()
            let destination = folder.appendingPathComponent(diskName)
            do {
                try await onWorker {
                    try Self.moveWithoutReplacing(from: url, expectedFileID: expectedFileID, to: destination)
                }
                let record = UndoRecord(actionName: String(localized: "Rename"))
                record.moves = [MoveSlot(from: url, to: destination, mark: Self.mark(at: destination))]
                register(record)
                notifyChanged(folders: [folder], select: [destination.lastPathComponent], targetFolder: folder)
                return destination
            } catch {
                if !quietly {
                    await showError(
                        message: String(localized: "“\(currentName)” couldn’t be renamed."),
                        detail: error.localizedDescription,
                        revealURLs: [url],
                        window: window)
                }
                return nil
            }
        }
    }

    /// Moves or renames `source` to `destination` only if nothing else is there. The one
    /// existing item allowed at the destination is `source` itself, when just the case of its
    /// name changes.
    private nonisolated static func moveWithoutReplacing(
        from source: URL, expectedFileID: UInt64? = nil, to destination: URL, progress: TransferProgress? = nil
    ) throws {
        var srcInfo = stat()
        guard lstat(source.path, &srcInfo) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if let expectedFileID, UInt64(srcInfo.st_ino) != expectedFileID {
            throw NSError(
                domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "The item changed before it could be renamed.")])
        }

        var dstInfo = stat()
        if lstat(destination.path, &dstInfo) == 0 {
            let isSameItem = (dstInfo.st_dev == srcInfo.st_dev && dstInfo.st_ino == srcInfo.st_ino)
            let isSameFolder = source.deletingLastPathComponent().path == destination.deletingLastPathComponent().path
            let isCaseOnlyChange =
                source.lastPathComponent.caseInsensitiveCompare(destination.lastPathComponent) == .orderedSame
            guard isSameItem && isSameFolder && isCaseOnlyChange else {
                throw NSError(
                    domain: NSCocoaErrorDomain, code: NSFileWriteFileExistsError,
                    userInfo: [
                        NSLocalizedDescriptionKey: String(
                            localized: "The name “\(destination.lastPathComponent)” is already taken.")
                    ])
            }
        }

        try FileTransfer.move(from: source, to: destination, progress: progress)
    }

    // MARK: Move to Trash (NSWorkspace.recycle) & Delete Immediately (FileManager.removeItem)

    @discardableResult
    func moveToTrash(_ urls: [URL], window: NSWindow?) async -> [URL] {
        guard !urls.isEmpty else { return [] }
        if let protected = urls.first(where: Self.isProtectedItem) {
            await showError(
                message: String(localized: "“\(protected.lastPathComponent)” can’t be moved to the Trash because macOS requires it."),
                detail: nil, revealURLs: [], window: window)
            return []
        }

        let result = await backend.recycle(urls)
        clipboard.syncWithPasteboard()

        // The system can trash some items and fail on others: what went is undoable either way.
        let record = UndoRecord(actionName: String(localized: "Move to Trash"))
        var gone: [URL] = []
        var left: [URL] = []
        for url in urls {
            if let inTrash = result.result(for: url) {
                record.trashed.append(TrashSlot(home: url, inTrash: inTrash, mark: Self.mark(at: inTrash)))
                gone.append(url)
            } else {
                left.append(url)
            }
        }
        if !gone.isEmpty {
            register(record)
            notifyChanged(folders: Array(Set(gone.map { $0.deletingLastPathComponent() })), select: nil, targetFolder: nil)
        }
        if !left.isEmpty {
            await showError(
                message: String(localized: "The item couldn’t be moved to the Trash."),
                detail: result.error?.localizedDescription,
                revealURLs: left,
                window: window)
        }
        return gone
    }

    @discardableResult
    func deleteImmediately(_ urls: [URL], window: NSWindow?) async -> [URL] {
        guard !urls.isEmpty else { return [] }
        if let protected = urls.first(where: Self.isProtectedItem) {
            await showError(
                message: String(localized: "“\(protected.lastPathComponent)” can’t be deleted because macOS requires it."),
                detail: nil, revealURLs: [], window: window)
            return []
        }

        // What the user is shown is what gets deleted: an item swapped for another while the
        // question is on screen is left alone.
        let asked = urls.map { (url: $0, identity: Self.identity(at: $0)) }
        let confirmed = await askPermanentDelete(urls, window: window)
        guard confirmed else { return [] }

        let affectedFolders = Array(Set(urls.map { $0.deletingLastPathComponent() }))
        var deleted: [URL] = []
        var firstError: (URL, Error)?

        for (url, identity) in asked {
            do {
                try await onWorker {
                    guard let identity, Self.identity(at: url) == identity else {
                        throw NSError(
                            domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError,
                            userInfo: [NSLocalizedDescriptionKey: String(localized: "The item changed before it could be deleted.")])
                    }
                    // Never strip ACLs or user locks; let macOS enforce item permissions cleanly.
                    try FileManager.default.removeItem(at: url)
                }
                deleted.append(url)
            } catch {
                if firstError == nil { firstError = (url, error) }
            }
        }

        if !deleted.isEmpty {
            notifyChanged(folders: affectedFolders, select: nil, targetFolder: nil)
        }
        if let (failedURL, error) = firstError {
            await showError(
                message: String(localized: "“\(failedURL.lastPathComponent)” couldn’t be deleted."),
                detail: error.localizedDescription,
                revealURLs: [failedURL],
                window: window)
        }
        return deleted
    }

    // MARK: Duplicate (NSWorkspace.duplicate)

    @discardableResult
    func duplicate(_ urls: [URL], window: NSWindow?) async -> [URL] {
        guard !urls.isEmpty else { return [] }
        let result = await backend.duplicate(urls)
        let created = urls.compactMap { result.result(for: $0) }
        if !created.isEmpty {
            registerCreation(of: created, actionName: String(localized: "Duplicate"))
            let folders = Array(Set(created.map { $0.deletingLastPathComponent() }))
            notifyChanged(folders: folders, select: created.map(\.lastPathComponent), targetFolder: folders.first)
        }
        if result.error != nil || created.count < urls.count {
            await showError(
                message: String(localized: "The item couldn’t be duplicated."),
                detail: result.error?.localizedDescription,
                revealURLs: urls.filter { result.result(for: $0) == nil },
                window: window)
        }
        return created
    }

    // MARK: Paste (Copy or Windows-like Cut/Move) and Drop

    @discardableResult
    func paste(into destinationFolder: URL, forceMove: Bool = false, window: NSWindow?) async -> [URL] {
        let paste = start { await self.performPaste(into: destinationFolder, forceMove: forceMove, window: window) }
        return await paste?.value ?? []
    }

    /// Copies or moves dragged items into `destinationFolder`, exactly as a paste would, with
    /// the same questions, progress and Undo. The clipboard is not involved.
    @discardableResult
    func drop(_ sources: [URL], into destinationFolder: URL, moving: Bool, window: NSWindow?) async -> [URL] {
        await beginDrop(sources, into: destinationFolder, moving: moving, window: window)?.value ?? []
    }

    /// Starts a drop there and then, so that a drag can be told at once whether its drop was
    /// taken. Nil when it was refused because a copy or move is under way.
    @discardableResult
    func beginDrop(_ sources: [URL], into destinationFolder: URL, moving: Bool, window: NSWindow?)
        -> Task<[URL], Never>?
    {
        start { await self.transfer(sources, moving: moving, into: destinationFolder, window: window).produced }
    }

    /// Starts a paste or a drop, unless a copy or move is under way: then it is refused (nil).
    private func start(_ work: @escaping @MainActor () async -> [URL]) -> Task<[URL], Never>? {
        guard !isTransferring else { return nil }
        let transfer = Task { @MainActor in
            let produced = await work()
            self.runningTransfer = nil
            return produced
        }
        runningTransfer = transfer
        return transfer
    }

    private func performPaste(into destinationFolder: URL, forceMove: Bool, window: NSWindow?) async -> [URL] {
        clipboard.syncWithPasteboard()
        let sources = clipboard.fileURLs()
        guard !sources.isEmpty else { return [] }
        let moving = forceMove || clipboard.isCutMode
        let clipboardVersion = clipboard.changeCount

        let outcome = await transfer(sources, moving: moving, into: destinationFolder, window: window)
        if moving {
            if outcome.moved == sources.count {
                // Everything on the clipboard has been moved away from where it says.
                clipboard.clearAfterMove(ifUnchangedSince: clipboardVersion)
            } else if outcome.moved > 0 || outcome.wereAlreadyThere {
                clipboard.cancelCut()
            }
        }
        return outcome.produced
    }

    /// What a copy or move did.
    private struct TransferOutcome {
        /// The items now at the destination.
        var produced: [URL] = []
        /// How many items were moved, and can be moved back by Undo.
        var moved = 0
        /// A move of items that were all in the destination folder already: nothing to do.
        var wereAlreadyThere = false
    }

    /// Copies or moves `sources` into `destinationFolder`: the work shared by Paste and by a drop.
    private func transfer(_ sources: [URL], moving: Bool, into destinationFolder: URL, window: NSWindow?) async
        -> TransferOutcome
    {
        guard !sources.isEmpty else { return TransferOutcome() }
        let destCanonical = FolderIdentity.canonicalPath(of: destinationFolder) ?? destinationFolder.path

        if moving, let protected = sources.first(where: Self.isProtectedItem) {
            await showError(
                message: String(localized: "“\(protected.lastPathComponent)” can’t be moved because macOS requires it."),
                detail: nil, revealURLs: [], window: window)
            return TransferOutcome()
        }

        // Same-folder paste: Move is a clean no-op; Copy makes "name copy" via native duplicate/copy.
        let allSameFolder = sources.allSatisfy {
            let parent = FolderIdentity.canonicalPath(of: $0.deletingLastPathComponent()) ?? $0.deletingLastPathComponent().path
            return parent == destCanonical
        }
        if allSameFolder {
            if moving { return TransferOutcome(wereAlreadyThere: true) }
            return TransferOutcome(produced: await duplicate(sources, window: window))
        }

        let record = UndoRecord(actionName: moving ? String(localized: "Move") : String(localized: "Copy"))
        var produced: [URL] = []
        var affectedFolders: Set<URL> = [destinationFolder]
        var rememberedConflict: ConflictChoice?
        /// A failed copy could not remove what it had made: the folder still has to refresh.
        var leftPartialCopy = false

        let session = TransferSession(title: Self.transferTitle(moving: moving, sources: sources), window: window)
        transferWillBegin?(session)
        measure(sources, moving: moving, into: destinationFolder, for: session)

        items: for (index, source) in sources.enumerated() {
            if session.cancel.isSet { break }
            let remaining = sources.count - index - 1
            let srcCanonical = FolderIdentity.canonicalPath(of: source) ?? source.path

            // Prevent copying or moving a folder into itself.
            if FolderPath.isAtOrInsideCaseInsensitive(destCanonical, srcCanonical) {
                session.hide()
                await showError(
                    message: moving
                        ? String(localized: "“\(source.lastPathComponent)” can’t be moved into itself.")
                        : String(localized: "“\(source.lastPathComponent)” can’t be copied into itself."),
                    detail: nil, revealURLs: [], window: window)
                break
            }

            let srcParent = source.deletingLastPathComponent()
            let srcParentCanonical = FolderIdentity.canonicalPath(of: srcParent) ?? srcParent.path
            var targetURL = destinationFolder.appendingPathComponent(source.lastPathComponent)
            /// The item Replace moved out of the way, to put back if the paste then fails.
            var replaced: TrashSlot?

            if srcParentCanonical == destCanonical {
                if moving { continue }
                targetURL = Self.copyNameURL(for: source, in: destinationFolder)
            } else if Self.itemExists(at: targetURL) {
                let choice: ConflictChoice
                if let rememberedConflict {
                    choice = rememberedConflict
                } else {
                    session.hide()
                    let decision = await askConflict(name: source.lastPathComponent, remaining: remaining, window: window)
                    choice = decision.choice
                    if decision.applyToAll { rememberedConflict = choice }
                }

                switch choice {
                case .stop:
                    break items
                case .skip:
                    continue
                case .keepBoth:
                    targetURL = Self.keepBothURL(for: targetURL)
                case .replace:
                    if Self.isProtectedItem(targetURL) {
                        session.hide()
                        await showError(
                            message: String(localized: "“\(targetURL.lastPathComponent)” can’t be replaced because macOS requires it."),
                            detail: nil, revealURLs: [], window: window)
                        continue
                    }
                    // A folder can't be replaced by something it contains: sending the folder
                    // to the Trash would take the item being pasted along with it.
                    let targetCanonical = FolderIdentity.canonicalPath(of: targetURL) ?? targetURL.path
                    if FolderPath.isAtOrInsideCaseInsensitive(srcCanonical, targetCanonical) {
                        session.hide()
                        await showError(
                            message: String(localized: "“\(targetURL.lastPathComponent)” can’t be replaced by an item it contains."),
                            detail: nil, revealURLs: [], window: window)
                        continue
                    }
                    // Safe Replace: the existing item goes to the Trash, never straight to deletion.
                    let mark = Self.mark(at: targetURL)
                    let outcome = await backend.recycle([targetURL])
                    guard let inTrash = outcome.result(for: targetURL) else {
                        session.hide()
                        await showError(
                            message: String(localized: "“\(targetURL.lastPathComponent)” couldn’t be replaced."),
                            detail: outcome.error?.localizedDescription,
                            revealURLs: [targetURL],
                            window: window)
                        continue
                    }
                    replaced = TrashSlot(home: targetURL, inTrash: inTrash, mark: mark)
                }
            }

            session.show()
            do {
                let finalTarget = targetURL
                let progress = session.progress
                let cancel = session.cancel
                try await run(on: transferQueue) {
                    if moving {
                        try FileTransfer.move(from: source, to: finalTarget, progress: progress, cancel: cancel)
                    } else {
                        try FileTransfer.copy(from: source, to: finalTarget, progress: progress, cancel: cancel)
                    }
                }
                produced.append(finalTarget)
                if let replaced { record.trashed.append(replaced) }
                if moving {
                    record.moves.append(MoveSlot(from: source, to: finalTarget, mark: Self.mark(at: finalTarget)))
                    affectedFolders.insert(srcParent)
                } else {
                    record.created.append(TrashSlot(home: finalTarget, inTrash: nil, mark: Self.mark(at: finalTarget)))
                }
            } catch let error as FileTransfer.SourceNotRemoved {
                // The item is complete at its destination; only the clean-up of the original
                // failed, and may have stopped half-way. No Undo is offered for this item:
                // it would send what may be the only complete copy to the Trash.
                session.hide()
                produced.append(targetURL)
                affectedFolders.insert(srcParent)
                var detail = error.localizedDescription
                if replaced != nil {
                    detail += "\n" + String(localized: "The item it replaced is in the Trash.")
                }
                await showError(
                    message: String(localized: "“\(source.lastPathComponent)” was copied, but the original couldn’t be removed."),
                    detail: detail,
                    revealURLs: [source],
                    window: window)
                break
            } catch {
                session.hide()
                let stopped = FileTransfer.isCancellation(error)
                var notes: [String] = stopped ? [] : [error.localizedDescription]
                var reveal = [source]
                // Nothing was pasted for this item, so the item Replace displaced goes back.
                if let replaced, let failure = await putBack(replaced) {
                    notes += [failure, String(localized: "The item that was being replaced is in the Trash.")]
                }
                if let left = error as? FileTransfer.PartialCopyLeft {
                    notes.append(String(localized: "An incomplete copy was left behind because it couldn’t be removed."))
                    reveal = [left.partial]
                    leftPartialCopy = true
                }
                // A Stop that cleaned up after itself needs no message.
                if stopped && notes.isEmpty { break }
                await showError(
                    message: moving
                        ? String(localized: "“\(source.lastPathComponent)” couldn’t be moved.")
                        : String(localized: "“\(source.lastPathComponent)” couldn’t be copied."),
                    detail: notes.joined(separator: "\n"),
                    revealURLs: reveal,
                    window: window)
                break
            }
        }

        session.finish()
        if !produced.isEmpty {
            register(record)
        }
        if !produced.isEmpty || leftPartialCopy {
            notifyChanged(
                folders: Array(affectedFolders),
                select: produced.isEmpty ? nil : produced.map(\.lastPathComponent),
                targetFolder: destinationFolder)
        }
        return TransferOutcome(produced: produced, moved: record.moves.count)
    }

    private static func transferTitle(moving: Bool, sources: [URL]) -> String {
        if sources.count == 1 {
            let name = sources[0].lastPathComponent
            return moving ? String(localized: "Moving “\(name)”…") : String(localized: "Copying “\(name)”…")
        }
        return moving
            ? String(localized: "Moving \(sources.count) items…")
            : String(localized: "Copying \(sources.count) items…")
    }

    /// Adds up, off to the side, what the paste has to write, so the progress bar can fill.
    private func measure(_ sources: [URL], moving: Bool, into folder: URL, for session: TransferSession) {
        let progress = session.progress
        let stop = session.stopMeasuring
        DispatchQueue.global(qos: .utility).async {
            // A move within one volume is a rename: there is nothing to write.
            let written = moving ? sources.filter { !FileTransfer.onSameVolume($0, folder) } : sources
            guard !written.isEmpty, let total = FileTransfer.totalBytes(of: written, cancel: stop), total > 0 else { return }
            progress.update { $0.totalBytes = total }
        }
    }

    // MARK: Reveal in Finder

    func revealInFinder(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        backend.revealInFinder(urls)
    }

    // MARK: Undo / Redo

    /// An item with a home on disk, and its place in the Trash while it is there.
    private final class TrashSlot {
        let home: URL
        var inTrash: URL?
        /// Which item this is, so that nothing else is ever trashed or put back in its name.
        /// Nil if it could not be found when it was recorded: then nothing is ever taken for it.
        var mark: Mark?

        init(home: URL, inTrash: URL?, mark: Mark?) {
            self.home = home
            self.inTrash = inTrash
            self.mark = mark
        }
    }

    private final class MoveSlot {
        let from: URL
        let to: URL
        var mark: Mark?

        init(from: URL, to: URL, mark: Mark?) {
            self.from = from
            self.to = to
            self.mark = mark
        }
    }

    /// Everything one user action did, in a form that can be reversed and replayed.
    ///
    /// Undo: `created` goes to the Trash, `moves` go back, `trashed` is put back.
    /// Redo: `trashed` goes to the Trash again, `moves` are replayed, `created` is put back.
    /// In that order, so that an item put back always finds its place free.
    private final class UndoRecord {
        let actionName: String
        /// Items the action sent to the Trash (Move to Trash, or the item a Replace displaced).
        var trashed: [TrashSlot] = []
        /// Items the action moved or renamed.
        var moves: [MoveSlot] = []
        /// Items the action created (New Folder, New File, copies, duplicates).
        var created: [TrashSlot] = []

        init(actionName: String) {
            self.actionName = actionName
        }

        var isEmpty: Bool { trashed.isEmpty && moves.isEmpty && created.isEmpty }
    }

    private enum UndoDirection {
        case undo, redo

        var opposite: UndoDirection { self == .undo ? .redo : .undo }
    }

    /// What one undo or redo changed and what it could not do.
    private final class UndoOutcome {
        var failures: [String] = []
        var folders: Set<URL> = []
        var appeared: [URL] = []
    }

    /// What an undo or redo could not do, to tell the user once its file work is over.
    private struct UndoReport {
        let message: String
        let detail: String
    }

    private func enqueueUndoWork(_ work: @escaping @MainActor () async -> UndoReport?) {
        let previous = undoChain
        let transfer = runningTransfer
        pendingUndoWork += 1
        undoChain = Task { @MainActor in
            // After the paste or drop under way, and after earlier undo work, in order.
            _ = await transfer?.value
            await previous?.value
            let report = await work()
            // The file work is over: Paste is available again while the alert is read.
            self.pendingUndoWork -= 1
            if let report {
                await self.showError(message: report.message, detail: report.detail, revealURLs: [], window: NSApp.mainWindow)
            }
        }
    }

    /// Registers an undo/redo step. New user actions get their own discrete undo group so rapid
    /// async operations never coalesce; inverse steps registered during `undo()`/`redo()` join
    /// AppKit's active undo/redo stack cleanly.
    private func registerUndoStep(actionName: String, _ handler: @escaping @MainActor (FileOperations) -> Void) {
        let grouped = undoManager.groupsByEvent
        let needsManualGroup = !undoManager.isUndoing && !undoManager.isRedoing
        if needsManualGroup {
            undoManager.groupsByEvent = false
            undoManager.beginUndoGrouping()
        }
        undoManager.registerUndo(withTarget: self, handler: handler)
        undoManager.setActionName(actionName)
        if needsManualGroup {
            undoManager.endUndoGrouping()
            undoManager.groupsByEvent = grouped
        }
    }

    private func registerCreation(of urls: [URL], actionName: String) {
        let record = UndoRecord(actionName: actionName)
        record.created = urls.map { TrashSlot(home: $0, inTrash: nil, mark: Self.mark(at: $0)) }
        register(record)
    }

    private func register(_ record: UndoRecord, as direction: UndoDirection = .undo) {
        guard !record.isEmpty else { return }
        registerUndoStep(actionName: record.actionName) { target in
            // The opposite step is registered at once, while the undo manager is still undoing
            // or redoing; the file work itself follows in order on the undo chain.
            target.register(record, as: direction.opposite)
            target.enqueueUndoWork {
                await target.apply(record, direction)
            }
        }
    }

    private func apply(_ record: UndoRecord, _ direction: UndoDirection) async -> UndoReport? {
        let outcome = UndoOutcome()
        // Moving something back across volumes is a copy and can take a while: it is shown,
        // like a paste, once it has been going for a moment. It cannot be stopped half-way.
        let session = TransferSession(
            title: direction == .undo ? String(localized: "Undoing…") : String(localized: "Redoing…"),
            window: NSApp.mainWindow, allowsStop: false)
        session.show()
        switch direction {
        case .undo:
            await sendToTrash(record.created, outcome)
            for slot in record.moves.reversed() { await relocate(slot, undoing: true, session, outcome) }
            for slot in record.trashed { await restore(slot, outcome) }
        case .redo:
            await sendToTrash(record.trashed, outcome)
            for slot in record.moves { await relocate(slot, undoing: false, session, outcome) }
            for slot in record.created { await restore(slot, outcome) }
        }
        session.finish()

        if !outcome.folders.isEmpty {
            notifyChanged(
                folders: Array(outcome.folders),
                select: outcome.appeared.isEmpty ? nil : outcome.appeared.map(\.lastPathComponent),
                targetFolder: outcome.appeared.first?.deletingLastPathComponent())
        }
        guard !outcome.failures.isEmpty else { return nil }
        let verb = direction == .undo ? "Undo" : "Redo"
        for failure in outcome.failures {
            Log.files.error("\(verb, privacy: .public) failed: \(failure, privacy: .public)")
        }
        var detail = outcome.failures.prefix(5).joined(separator: "\n")
        if outcome.failures.count > 5 {
            detail += "\n" + String(localized: "…and \(outcome.failures.count - 5) more.")
        }
        return UndoReport(
            message: direction == .undo
                ? String(localized: "Undo couldn’t be completed.")
                : String(localized: "Redo couldn’t be completed."),
            detail: detail)
    }

    /// Sends the items that are at home to the Trash, in one batch.
    private func sendToTrash(_ slots: [TrashSlot], _ outcome: UndoOutcome) async {
        var going: [TrashSlot] = []
        for slot in slots {
            if let inTrash = slot.inTrash, Self.itemExists(at: inTrash) { continue }
            let name = slot.home.lastPathComponent
            guard Self.itemExists(at: slot.home) else {
                outcome.failures.append(String(localized: "“\(name)” can’t be found."))
                continue
            }
            guard slot.mark?.isStill(at: slot.home) == true else {
                outcome.failures.append(String(localized: "“\(name)” has changed since, so it was left alone."))
                continue
            }
            going.append(slot)
        }
        guard !going.isEmpty else { return }

        let result = await backend.recycle(going.map(\.home))
        for slot in going {
            if let inTrash = result.result(for: slot.home) {
                slot.inTrash = inTrash
                slot.mark = Self.mark(at: inTrash)
                outcome.folders.insert(slot.home.deletingLastPathComponent())
            } else {
                let name = slot.home.lastPathComponent
                let reason = result.error?.localizedDescription ?? String(localized: "The item couldn’t be moved to the Trash.")
                outcome.failures.append(String(localized: "“\(name)”: \(reason)"))
            }
        }
    }

    private func restore(_ slot: TrashSlot, _ outcome: UndoOutcome) async {
        let wasInTrash = slot.inTrash != nil
        if let failure = await putBack(slot) {
            outcome.failures.append(failure)
        } else if wasInTrash {
            outcome.folders.insert(slot.home.deletingLastPathComponent())
            outcome.appeared.append(slot.home)
        }
    }

    /// Moves an item out of the Trash back to its home. Returns why it could not, or nil.
    private func putBack(_ slot: TrashSlot) async -> String? {
        let name = slot.home.lastPathComponent
        guard let inTrash = slot.inTrash else {
            return Self.itemExists(at: slot.home) ? nil : String(localized: "“\(name)” can’t be found.")
        }
        guard Self.itemExists(at: inTrash) else {
            // Put back by other means in the meantime (Finder's Put Back): nothing left to do.
            if case .item = slot.mark, slot.mark?.isStill(at: slot.home) == true {
                slot.inTrash = nil
                return nil
            }
            return String(localized: "“\(name)” is no longer in the Trash.")
        }
        // The Trash may have been emptied and another item of the same name trashed since:
        // only the very item that was sent there is taken out.
        guard slot.mark?.isStill(at: inTrash) == true else {
            return String(localized: "“\(name)” is no longer in the Trash.")
        }
        guard !Self.itemExists(at: slot.home) else {
            return String(localized: "“\(name)” couldn’t be put back because an item with the same name is in the way.")
        }
        do {
            let home = slot.home
            try await run(on: transferQueue) {
                try Self.moveWithoutReplacing(from: inTrash, to: home)
            }
            slot.inTrash = nil
            slot.mark = Self.mark(at: home)
            return nil
        } catch {
            return String(localized: "“\(name)”: \(error.localizedDescription)")
        }
    }

    private func relocate(_ slot: MoveSlot, undoing: Bool, _ session: TransferSession, _ outcome: UndoOutcome) async {
        let current = undoing ? slot.to : slot.from
        let wanted = undoing ? slot.from : slot.to
        let name = current.lastPathComponent
        guard Self.itemExists(at: current) else {
            // Already where it should be: nothing to do.
            if case .item = slot.mark, slot.mark?.isStill(at: wanted) == true { return }
            outcome.failures.append(String(localized: "“\(name)” can’t be found."))
            return
        }
        guard slot.mark?.isStill(at: current) == true else {
            outcome.failures.append(String(localized: "“\(name)” has changed since, so it was left alone."))
            return
        }
        do {
            // On the transfer queue: across volumes this is a copy, which must not hold up
            // renames elsewhere.
            let progress = session.progress
            try await run(on: transferQueue) {
                try Self.moveWithoutReplacing(from: current, to: wanted, progress: progress)
            }
            slot.mark = Self.mark(at: wanted)
            outcome.folders.insert(current.deletingLastPathComponent())
            outcome.folders.insert(wanted.deletingLastPathComponent())
            outcome.appeared.append(wanted)
        } catch {
            outcome.failures.append(String(localized: "“\(name)”: \(error.localizedDescription)"))
        }
    }

    // MARK: Prompts & Helpers

    private func askPermanentDelete(_ urls: [URL], window: NSWindow?) async -> Bool {
        if let confirmPermanentDelete { return await confirmPermanentDelete(urls, window) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if urls.count == 1 {
            let name = urls[0].lastPathComponent
            alert.messageText = String(localized: "Are you sure you want to delete “\(name)”?")
            alert.informativeText = String(localized: "This item will be deleted immediately. You can’t undo this action.")
        } else {
            alert.messageText = String(localized: "Are you sure you want to delete \(urls.count) items?")
            alert.informativeText = String(localized: "These items will be deleted immediately. You can’t undo this action.")
        }
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1B}"
        let delete = alert.addButton(withTitle: String(localized: "Delete"))
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        let response = await runModal(alert, in: window)
        return response == .alertSecondButtonReturn
    }

    private func askLeadingDot(window: NSWindow?) async -> Bool {
        if let confirmLeadingDot { return await confirmLeadingDot(window) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Are you sure you want to use a name that begins with a dot “.”?")
        alert.informativeText = String(localized: "These names are reserved for the system. If you go ahead, the item will be hidden.")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Use “.”"))
        let response = await runModal(alert, in: window)
        return response == .alertSecondButtonReturn
    }

    private func askConflict(name: String, remaining: Int, window: NSWindow?) async -> ConflictDecision {
        if let resolveConflict { return await resolveConflict(name, remaining, window) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "An item named “\(name)” already exists in this location.")
        alert.informativeText = String(localized: "Do you want to keep both items, skip this item, or replace the existing item (moving it to the Trash)?")
        alert.addButton(withTitle: String(localized: "Keep Both"))
        alert.addButton(withTitle: String(localized: "Replace"))
        alert.addButton(withTitle: String(localized: "Skip"))
        alert.addButton(withTitle: String(localized: "Stop"))
        if remaining > 0 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "Apply to All")
        }
        let response = await runModal(alert, in: window)
        let applyToAll = alert.suppressionButton?.state == .on
        switch response {
        case .alertFirstButtonReturn: return ConflictDecision(choice: .keepBoth, applyToAll: applyToAll)
        case .alertSecondButtonReturn: return ConflictDecision(choice: .replace, applyToAll: applyToAll)
        case .alertThirdButtonReturn: return ConflictDecision(choice: .skip, applyToAll: applyToAll)
        default: return ConflictDecision(choice: .stop, applyToAll: false)
        }
    }

    private func showError(message: String, detail: String?, revealURLs: [URL], window: NSWindow?) async {
        if let presentError {
            await presentError(message, detail, revealURLs, window)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if let detail { alert.informativeText = detail }
        alert.addButton(withTitle: String(localized: "OK"))
        if !revealURLs.isEmpty {
            alert.addButton(withTitle: String(localized: "Show in Finder"))
        }
        let response = await runModal(alert, in: window)
        if response == .alertSecondButtonReturn && !revealURLs.isEmpty {
            backend.revealInFinder(revealURLs)
        }
    }

    private func runModal(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        // A test that forgot a hook must not put an alert on the screen and wait on it.
        if AppEnvironment.isRunningTests { return .abort }
        guard let window, window.isVisible else {
            return alert.runModal()
        }
        return await alert.beginSheetModal(for: window)
    }

    private func onWorker<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await run(on: workerQueue, work)
    }

    private func run<T: Sendable>(
        on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func notifyChanged(folders: [URL], select: [String]?, targetFolder: URL?) {
        var info: [AnyHashable: Any] = [
            "folders": folders.map { FolderPath.normalised(FolderIdentity.fileSystemPath($0)) }
        ]
        if let select { info["select"] = select }
        if let targetFolder { info["targetFolder"] = FolderPath.normalised(FolderIdentity.fileSystemPath(targetFolder)) }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self, userInfo: info)
    }
}
