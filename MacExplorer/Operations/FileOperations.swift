import AppKit
import Darwin
import Foundation
import os

/// Abstraction over macOS Finder/Workspace file APIs so tests never touch real `~/.Trash` or
/// trigger system UI, while production builds lean directly on native `NSWorkspace` & `FileManager`.
nonisolated protocol FileOperationBackend: Sendable {
    func recycle(_ urls: [URL]) async throws -> [URL: URL]
    func duplicate(_ urls: [URL]) async throws -> [URL: URL]
    @MainActor func revealInFinder(_ urls: [URL])
}

nonisolated struct MacOSFileBackend: FileOperationBackend {
    func recycle(_ urls: [URL]) async throws -> [URL: URL] {
        try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.recycle(urls) { newURLs, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: newURLs)
                }
            }
        }
    }

    func duplicate(_ urls: [URL]) async throws -> [URL: URL] {
        try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.duplicate(urls) { newURLs, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: newURLs)
                }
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

/// Lean, reliable native macOS file-operations layer built on `NSWorkspace` and `FileManager`.
///
/// - Move to Trash → `NSWorkspace.shared.recycle` (native sound, cross-volume Trash, Finder Put Back)
/// - Duplicate → `NSWorkspace.shared.duplicate` (native copy naming & APFS copy-on-write clones)
/// - New Folder / New File / Rename / Copy / Move / Delete Immediately → `FileManager.default` off
///   the main thread with safe non-destructive conflict resolution (Replace recycles old item first)
///   and `Reveal in Finder` fallback when permissions/locks refuse an action.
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
    private var undoChain: Task<Void, Never>?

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
            registerUndoForCreation(url: created, isFolder: true, actionName: String(localized: "New Folder"))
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
            registerUndoForCreation(url: created, isFolder: false, actionName: String(localized: "New File"))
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
                    try Self.performSafeRename(from: url, expectedFileID: expectedFileID, to: destination)
                }
                registerUndoForRename(from: url, to: destination)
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

    private nonisolated static func performSafeRename(from source: URL, expectedFileID: UInt64?, to destination: URL) throws {
        var srcInfo = stat()
        guard lstat(source.path, &srcInfo) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if let expectedFileID, UInt64(srcInfo.st_ino) != expectedFileID {
            throw NSError(
                domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError,
                userInfo: [NSLocalizedDescriptionKey: String(localized: "The item changed before it could be renamed.")])
        }

        // Check whether destination already exists as a *different* item.
        var dstInfo = stat()
        if lstat(destination.path, &dstInfo) == 0 {
            let isSameItem = (dstInfo.st_dev == srcInfo.st_dev && dstInfo.st_ino == srcInfo.st_ino)
            let isCaseOnlyChange =
                source.lastPathComponent.caseInsensitiveCompare(destination.lastPathComponent) == .orderedSame
            guard isSameItem && isCaseOnlyChange else {
                throw NSError(
                    domain: NSCocoaErrorDomain, code: NSFileWriteFileExistsError,
                    userInfo: [
                        NSLocalizedDescriptionKey: String(
                            localized: "The name “\(destination.lastPathComponent)” is already taken.")
                    ])
            }
        }

        try FileManager.default.moveItem(at: source, to: destination)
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

        let affectedFolders = Array(Set(urls.map { $0.deletingLastPathComponent() }))
        do {
            let trashedMap = try await backend.recycle(urls)
            clipboard.syncWithPasteboard()
            registerUndoForTrash(trashedMap: trashedMap)
            notifyChanged(folders: affectedFolders, select: nil, targetFolder: nil)
            return Array(trashedMap.keys)
        } catch {
            await showError(
                message: String(localized: "The item couldn’t be moved to the Trash."),
                detail: error.localizedDescription,
                revealURLs: urls,
                window: window)
            return []
        }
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

        let confirmed = await askPermanentDelete(urls, window: window)
        guard confirmed else { return [] }

        let affectedFolders = Array(Set(urls.map { $0.deletingLastPathComponent() }))
        var deleted: [URL] = []
        var firstError: (URL, Error)?

        for url in urls {
            do {
                try await onWorker {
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
        let affectedFolders = Array(Set(urls.map { $0.deletingLastPathComponent() }))
        do {
            let duplicatedMap = try await backend.duplicate(urls)
            let created = Array(duplicatedMap.values)
            if !created.isEmpty {
                registerUndoForCopies(created, actionName: String(localized: "Duplicate"))
                let primaryFolder = affectedFolders.first
                notifyChanged(
                    folders: affectedFolders,
                    select: created.map(\.lastPathComponent),
                    targetFolder: primaryFolder)
            }
            return created
        } catch {
            await showError(
                message: String(localized: "The item couldn’t be duplicated."),
                detail: error.localizedDescription,
                revealURLs: urls,
                window: window)
            return []
        }
    }

    // MARK: Paste (Copy or Windows-like Cut/Move)

    @discardableResult
    func paste(into destinationFolder: URL, forceMove: Bool = false, window: NSWindow?) async -> [URL] {
        clipboard.syncWithPasteboard()
        let sources = clipboard.fileURLs()
        guard !sources.isEmpty else { return [] }
        let moving = forceMove || clipboard.isCutMode

        let destCanonical = FolderIdentity.canonicalPath(of: destinationFolder) ?? destinationFolder.path

        if moving, let protected = sources.first(where: Self.isProtectedItem) {
            await showError(
                message: String(localized: "“\(protected.lastPathComponent)” can’t be moved because macOS requires it."),
                detail: nil, revealURLs: [], window: window)
            return []
        }

        // Same-folder paste: Move is a clean no-op; Copy makes "name copy" via native duplicate/copy.
        let allSameFolder = sources.allSatisfy {
            let parent = FolderIdentity.canonicalPath(of: $0.deletingLastPathComponent()) ?? $0.deletingLastPathComponent().path
            return parent == destCanonical
        }
        if allSameFolder {
            if moving {
                clipboard.cancelCut()
                return []
            }
            return await duplicate(sources, window: window)
        }

        var produced: [URL] = []
        var movedPairs: [(from: URL, to: URL)] = []
        var copiedURLs: [URL] = []
        var affectedFolders: Set<URL> = [destinationFolder]
        var rememberedConflict: ConflictChoice?

        for (index, source) in sources.enumerated() {
            let remaining = sources.count - index - 1
            let srcCanonical = FolderIdentity.canonicalPath(of: source) ?? source.path

            // Prevent copying or moving a folder into itself.
            if FolderPath.isAtOrInsideCaseInsensitive(destCanonical, srcCanonical) {
                await showError(
                    message: String(localized: "“\(source.lastPathComponent)” can’t be pasted inside itself."),
                    detail: nil, revealURLs: [], window: window)
                break
            }

            let srcParent = source.deletingLastPathComponent()
            let srcParentCanonical = FolderIdentity.canonicalPath(of: srcParent) ?? srcParent.path
            var targetURL = destinationFolder.appendingPathComponent(source.lastPathComponent)

            if srcParentCanonical == destCanonical {
                if moving { continue }
                targetURL = Self.copyNameURL(for: source, in: destinationFolder)
            } else if Self.itemExists(at: targetURL) {
                let choice: ConflictChoice
                if let rememberedConflict {
                    choice = rememberedConflict
                } else {
                    let decision = await askConflict(name: source.lastPathComponent, remaining: remaining, window: window)
                    choice = decision.choice
                    if decision.applyToAll { rememberedConflict = choice }
                }

                switch choice {
                case .stop:
                    if !produced.isEmpty {
                        finishPaste(
                            moving: moving, movedPairs: movedPairs, copiedURLs: copiedURLs,
                            affectedFolders: Array(affectedFolders), destinationFolder: destinationFolder,
                            produced: produced)
                    }
                    return produced
                case .skip:
                    continue
                case .keepBoth:
                    targetURL = Self.keepBothURL(for: targetURL)
                case .replace:
                    if Self.isProtectedItem(targetURL) {
                        await showError(
                            message: String(localized: "“\(targetURL.lastPathComponent)” can’t be replaced because macOS requires it."),
                            detail: nil, revealURLs: [], window: window)
                        continue
                    }
                    // Safe Replace: recycle existing item to Trash first via NSWorkspace, never blind delete.
                    do {
                        _ = try await backend.recycle([targetURL])
                    } catch {
                        await showError(
                            message: String(localized: "“\(targetURL.lastPathComponent)” couldn’t be replaced."),
                            detail: error.localizedDescription,
                            revealURLs: [targetURL],
                            window: window)
                        continue
                    }
                }
            }

            do {
                let finalTarget = targetURL
                try await onWorker {
                    if moving {
                        try FileManager.default.moveItem(at: source, to: finalTarget)
                    } else {
                        try FileManager.default.copyItem(at: source, to: finalTarget)
                    }
                }
                produced.append(finalTarget)
                if moving {
                    movedPairs.append((from: source, to: finalTarget))
                    affectedFolders.insert(srcParent)
                } else {
                    copiedURLs.append(finalTarget)
                }
            } catch {
                await showError(
                    message: moving
                        ? String(localized: "“\(source.lastPathComponent)” couldn’t be moved.")
                        : String(localized: "“\(source.lastPathComponent)” couldn’t be copied."),
                    detail: error.localizedDescription,
                    revealURLs: [source],
                    window: window)
                break
            }
        }

        if moving && !movedPairs.isEmpty {
            clipboard.cancelCut()
        }
        if !produced.isEmpty {
            finishPaste(
                moving: moving, movedPairs: movedPairs, copiedURLs: copiedURLs,
                affectedFolders: Array(affectedFolders), destinationFolder: destinationFolder,
                produced: produced)
        }
        return produced
    }

    private func finishPaste(
        moving: Bool,
        movedPairs: [(from: URL, to: URL)],
        copiedURLs: [URL],
        affectedFolders: [URL],
        destinationFolder: URL,
        produced: [URL]
    ) {
        if moving {
            registerUndoForMove(pairs: movedPairs)
        } else {
            registerUndoForCopies(copiedURLs, actionName: String(localized: "Copy"))
        }
        notifyChanged(
            folders: affectedFolders,
            select: produced.map(\.lastPathComponent),
            targetFolder: destinationFolder)
    }

    // MARK: Reveal in Finder

    func revealInFinder(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        backend.revealInFinder(urls)
    }

    // MARK: Undo / Redo

    /// Reference boxes let synchronous Undo/Redo registration share trash destinations produced
    /// asynchronously by the serialized undo chain.
    private final class TrashURLBox {
        var url: URL?
    }

    private final class TrashMapBox {
        var map: [URL: URL] = [:]
    }

    private func enqueueUndoWork(_ work: @escaping @MainActor () async -> Void) {
        let previous = undoChain
        undoChain = Task { @MainActor in
            await previous?.value
            await work()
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

    private func registerUndoForCreation(url: URL, isFolder: Bool, actionName: String) {
        registerUndoStep(actionName: actionName) { target in
            let box = TrashURLBox()
            // Register Redo synchronously while `undoManager.isUndoing == true`.
            target.registerRedoForCreation(originalURL: url, trashBox: box, isFolder: isFolder, actionName: actionName)
            target.enqueueUndoWork {
                await target.undoCreation(url: url, trashBox: box)
            }
        }
    }

    private func registerRedoForCreation(originalURL: URL, trashBox: TrashURLBox, isFolder: Bool, actionName: String) {
        registerUndoStep(actionName: actionName) { target in
            target.registerUndoForCreation(url: originalURL, isFolder: isFolder, actionName: actionName)
            target.enqueueUndoWork {
                await target.redoCreation(originalURL: originalURL, trashedURL: trashBox.url, isFolder: isFolder)
            }
        }
    }

    private func undoCreation(url: URL, trashBox: TrashURLBox) async {
        guard Self.itemExists(at: url) else { return }
        let folder = url.deletingLastPathComponent()
        do {
            let trashed = try await backend.recycle([url])
            trashBox.url = trashed[url]
            notifyChanged(folders: [folder], select: nil, targetFolder: nil)
        } catch {
            Log.files.error("Undo creation failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func redoCreation(originalURL: URL, trashedURL: URL?, isFolder: Bool) async {
        let folder = originalURL.deletingLastPathComponent()
        guard !Self.itemExists(at: originalURL) else { return }
        do {
            try await onWorker {
                if let trashedURL, Self.itemExists(at: trashedURL) {
                    try FileManager.default.moveItem(at: trashedURL, to: originalURL)
                } else if isFolder {
                    try FileManager.default.createDirectory(at: originalURL, withIntermediateDirectories: false)
                } else {
                    FileManager.default.createFile(atPath: originalURL.path, contents: Data())
                }
            }
            notifyChanged(folders: [folder], select: [originalURL.lastPathComponent], targetFolder: folder)
        } catch {
            Log.files.error("Redo creation failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func registerUndoForRename(from oldURL: URL, to newURL: URL) {
        let actionName = String(localized: "Rename")
        registerUndoStep(actionName: actionName) { target in
            // Register symmetric Redo synchronously while `isUndoing`/`isRedoing` is active.
            target.registerUndoForRename(from: newURL, to: oldURL)
            target.enqueueUndoWork {
                await target.performUndoRename(currentURL: newURL, restoreURL: oldURL)
            }
        }
    }

    private func performUndoRename(currentURL: URL, restoreURL: URL) async {
        guard Self.itemExists(at: currentURL) else { return }
        let folder = currentURL.deletingLastPathComponent()
        do {
            try await onWorker {
                try Self.performSafeRename(from: currentURL, expectedFileID: nil, to: restoreURL)
            }
            notifyChanged(folders: [folder], select: [restoreURL.lastPathComponent], targetFolder: folder)
        } catch {
            Log.files.error("Undo rename failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func registerUndoForMove(pairs: [(from: URL, to: URL)]) {
        guard !pairs.isEmpty else { return }
        let actionName = String(localized: "Move")
        let reversedPairs = pairs.reversed().map { (from: $0.to, to: $0.from) }
        registerUndoStep(actionName: actionName) { target in
            target.registerUndoForMove(pairs: reversedPairs)
            target.enqueueUndoWork {
                await target.performUndoMove(pairs: pairs)
            }
        }
    }

    private func performUndoMove(pairs: [(from: URL, to: URL)]) async {
        var movedBack: [URL] = []
        var folders: Set<URL> = []
        for pair in pairs.reversed() {
            guard Self.itemExists(at: pair.to), !Self.itemExists(at: pair.from) else { continue }
            do {
                try await onWorker {
                    try FileManager.default.moveItem(at: pair.to, to: pair.from)
                }
                movedBack.append(pair.from)
                folders.insert(pair.from.deletingLastPathComponent())
                folders.insert(pair.to.deletingLastPathComponent())
            } catch {
                Log.files.error("Undo move failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if !movedBack.isEmpty {
            let primary = movedBack.first?.deletingLastPathComponent()
            notifyChanged(folders: Array(folders), select: movedBack.map(\.lastPathComponent), targetFolder: primary)
        }
    }

    private func registerUndoForCopies(_ created: [URL], actionName: String) {
        guard !created.isEmpty else { return }
        registerUndoStep(actionName: actionName) { target in
            let box = TrashMapBox()
            target.registerUndoForTrashBox(box, actionName: actionName)
            target.enqueueUndoWork {
                let existing = created.filter { Self.itemExists(at: $0) }
                guard !existing.isEmpty else { return }
                let folders = Array(Set(existing.map { $0.deletingLastPathComponent() }))
                if let trashed = try? await target.backend.recycle(existing) {
                    box.map = trashed
                    target.notifyChanged(folders: folders, select: nil, targetFolder: nil)
                }
            }
        }
    }

    private func registerUndoForTrash(trashedMap: [URL: URL], actionName: String = String(localized: "Move to Trash")) {
        guard !trashedMap.isEmpty else { return }
        let box = TrashMapBox()
        box.map = trashedMap
        registerUndoForTrashBox(box, actionName: actionName)
    }

    private func registerUndoForTrashBox(_ box: TrashMapBox, actionName: String) {
        registerUndoStep(actionName: actionName) { target in
            let expectedRestored = Array(box.map.keys)
            if !expectedRestored.isEmpty {
                target.registerUndoForCopies(expectedRestored, actionName: actionName)
            }
            target.enqueueUndoWork {
                var restored: [URL] = []
                var folders: Set<URL> = []
                for (original, trashed) in box.map {
                    guard Self.itemExists(at: trashed), !Self.itemExists(at: original) else { continue }
                    do {
                        try await target.onWorker {
                            try FileManager.default.moveItem(at: trashed, to: original)
                        }
                        restored.append(original)
                        folders.insert(original.deletingLastPathComponent())
                    } catch {
                        Log.files.error("Undo trash (put back) failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
                if !restored.isEmpty {
                    let primary = restored.first?.deletingLastPathComponent()
                    target.notifyChanged(
                        folders: Array(folders),
                        select: restored.map(\.lastPathComponent),
                        targetFolder: primary)
                }
            }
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
        guard let window, window.isVisible else {
            return alert.runModal()
        }
        return await alert.beginSheetModal(for: window)
    }

    private func onWorker<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            workerQueue.async {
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
