import AppKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Safe in-scratch backend standing in for `NSWorkspace.recycle` / `duplicate` / `activateFileViewerSelecting`
/// so tests never touch the real `~/.Trash` or launch Finder UI.
final class MockFileBackend: FileOperationBackend, @unchecked Sendable {
    let trashDir: URL
    let revealed = Mutex<[[URL]]>([])
    let recycleFailure = Mutex<(any Error)?>(nil)

    init(trashDir: URL) throws {
        self.trashDir = trashDir
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
    }

    func recycle(_ urls: [URL]) async throws -> [URL: URL] {
        if let err = recycleFailure.withLock({ $0 }) { throw err }
        var moved: [URL: URL] = [:]
        for url in urls {
            let dest = FileOperations.nextAvailableURL(in: trashDir, base: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: dest)
            moved[url] = dest
        }
        return moved
    }

    func duplicate(_ urls: [URL]) async throws -> [URL: URL] {
        var created: [URL: URL] = [:]
        for url in urls {
            let dest = FileOperations.copyNameURL(for: url, in: url.deletingLastPathComponent())
            try FileManager.default.copyItem(at: url, to: dest)
            created[url] = dest
        }
        return created
    }

    @MainActor func revealInFinder(_ urls: [URL]) {
        revealed.withLock { $0.append(urls) }
    }
}

@Suite("Native file operations")
@MainActor
struct FileOperationsTests {
    let scratch: Scratch
    let backend: MockFileBackend
    let pasteboard: NSPasteboard
    let ops: FileOperations

    init() throws {
        scratch = try Scratch()
        backend = try MockFileBackend(trashDir: scratch.url(".MockTrash"))
        pasteboard = NSPasteboard.withUniqueName()
        ops = FileOperations(clipboard: FileClipboard(pasteboard: pasteboard), backend: backend)
        ops.presentError = { _, _, _, _ in }
    }

    private func waitUndo() async {
        await ops.waitForPendingUndoWork()
    }

    // MARK: New Folder & New File + Undo/Redo

    @Test func newFolderAndNewFileIncrementNamesAndSupportUndoRedo() async throws {
        let dir = try scratch.makeFolder("work")
        let f1 = try #require(await ops.newFolder(in: dir, window: nil))
        let f2 = try #require(await ops.newFolder(in: dir, window: nil))
        #expect(FileManager.default.fileExists(atPath: f1.path))
        #expect(FileManager.default.fileExists(atPath: f2.path))
        #expect(f1.lastPathComponent != f2.lastPathComponent)

        let doc1 = try #require(await ops.newFile(in: dir, window: nil))
        let doc2 = try #require(await ops.newFile(in: dir, window: nil))
        #expect(doc1.pathExtension == "txt")
        #expect(doc2.pathExtension == "txt")
        #expect(doc1.lastPathComponent != doc2.lastPathComponent)

        // Undo removes doc2 to mock Trash, Redo restores it.
        ops.undoManager.undo()
        await waitUndo()
        #expect(!FileManager.default.fileExists(atPath: doc2.path))

        ops.undoManager.redo()
        await waitUndo()
        #expect(FileManager.default.fileExists(atPath: doc2.path))
    }

    // MARK: Rename

    @Test func renameValidatesSlashColonCaseOnlyAndFileID() async throws {
        let dir = try scratch.makeFolder("ren")
        let file = try scratch.makeFile("ren/hello.txt", bytes: 12)
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        let inode = UInt64(info.st_ino)

        // `/` maps to `:` on disk like Finder.
        #expect(FileOperations.validateRename(typed: "a/b.txt", currentDiskName: "hello.txt") == .valid("a:b.txt"))
        #expect(FileOperations.validateRename(typed: ".", currentDiskName: "hello.txt") != .unchanged)
        #expect(FileOperations.validateRename(typed: "..", currentDiskName: "hello.txt") != .unchanged)
        #expect(FileOperations.validateRename(typed: "hello.txt", currentDiskName: "hello.txt") == .unchanged)

        // Wrong expectedFileID refuses rename so a replaced file is never renamed silently.
        let refused = await ops.rename(url: file, expectedFileID: inode &+ 999, to: "changed.txt", window: nil)
        #expect(refused == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // Valid rename + case-only rename + Undo.
        let renamed = try #require(await ops.rename(url: file, expectedFileID: inode, to: "World.txt", window: nil))
        #expect(renamed.lastPathComponent == "World.txt")
        #expect(FileManager.default.fileExists(atPath: renamed.path))

        let caseOnly = try #require(await ops.rename(url: renamed, expectedFileID: inode, to: "world.txt", window: nil))
        #expect(caseOnly.lastPathComponent == "world.txt")

        ops.undoManager.undo()
        await waitUndo()
        let namesAfterUndo = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(namesAfterUndo.contains("World.txt"))
    }

    @Test func renameLeadingDotRespectsConfirmationHook() async throws {
        let file = try scratch.makeFile("dot/visible.txt", bytes: 5)
        ops.confirmLeadingDot = { _ in false }
        #expect(await ops.rename(url: file, expectedFileID: nil, to: ".hidden", window: nil) == nil)
        #expect(FileManager.default.fileExists(atPath: file.path))

        ops.confirmLeadingDot = { _ in true }
        let hidden = try #require(await ops.rename(url: file, expectedFileID: nil, to: ".hidden", window: nil))
        #expect(hidden.lastPathComponent == ".hidden")
    }

    // MARK: Windows-like Cut & Paste, Copy & Paste, Conflicts

    @Test func windowsLikeCutMovesOnPasteAndCancelsOnEscapeOrExternalCopy() async throws {
        let src = try scratch.makeFolder("src")
        let dst = try scratch.makeFolder("dst")
        let file = try scratch.makeFile("src/report.txt", bytes: 64)

        // Cut marks file as cut.
        ops.clipboard.cut([file])
        #expect(ops.clipboard.isCutMode)
        #expect(ops.clipboard.isCut(path: file.path))

        // External clipboard write auto-cancels cut mode.
        pasteboard.clearContents()
        pasteboard.setString("some text from another app", forType: .string)
        ops.clipboard.syncWithPasteboard()
        #expect(!ops.clipboard.isCutMode)
        #expect(!ops.clipboard.isCut(path: file.path))

        // Cut again, cancel explicitly (Escape).
        ops.clipboard.cut([file])
        #expect(ops.clipboard.isCutMode)
        ops.clipboard.cancelCut()
        #expect(!ops.clipboard.isCutMode)

        // Cut again and Paste into dst -> file moves, cut clears, Undo moves it back.
        ops.clipboard.cut([file])
        let moved = await ops.paste(into: dst, window: nil)
        #expect(moved.count == 1)
        #expect(!ops.clipboard.isCutMode)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("report.txt").path))

        ops.undoManager.undo()
        await waitUndo()
        #expect(FileManager.default.fileExists(atPath: src.appendingPathComponent("report.txt").path))
        #expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("report.txt").path))
    }

    @Test func copyAndPasteHandlesSameFolderCrossFolderAndSelfNesting() async throws {
        let src = try scratch.makeFolder("csrc/nested")
        let dst = try scratch.makeFolder("cdst")
        let file = try scratch.makeFile("csrc/a.txt", bytes: 10)

        // Cross-folder copy leaves original intact.
        ops.clipboard.copy([file])
        let copied = await ops.paste(into: dst, window: nil)
        #expect(copied.count == 1)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("a.txt").path))

        // Same-folder copy duplicates cleanly.
        let sameFolder = await ops.paste(into: file.deletingLastPathComponent(), window: nil)
        #expect(sameFolder.count == 1)
        #expect(sameFolder[0].lastPathComponent != "a.txt")

        // Pasting a folder inside itself is refused.
        let parent = src.deletingLastPathComponent()
        ops.clipboard.copy([parent])
        let nested = await ops.paste(into: src, window: nil)
        #expect(nested.isEmpty)
    }

    @Test func pasteConflictChoicesKeepBothSkipReplaceAndApplyToAll() async throws {
        try scratch.makeFolder("ksrc")
        let dst = try scratch.makeFolder("kdst")
        let s1 = try scratch.makeFile("ksrc/one.txt", bytes: 11)
        let s2 = try scratch.makeFile("ksrc/two.txt", bytes: 22)
        try scratch.makeFile("kdst/one.txt", bytes: 100)
        try scratch.makeFile("kdst/two.txt", bytes: 200)

        // Keep Both + Apply to All -> only prompted once, both original and " 2" exist.
        var promptCount = 0
        ops.resolveConflict = { _, _, _ in
            promptCount += 1
            return ConflictDecision(choice: .keepBoth, applyToAll: true)
        }
        ops.clipboard.copy([s1, s2])
        let kept = await ops.paste(into: dst, window: nil)
        #expect(promptCount == 1)
        #expect(kept.count == 2)
        #expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("one 2.txt").path))
        #expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("two 2.txt").path))

        // Skip leaves destination untouched.
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .skip, applyToAll: false) }
        ops.clipboard.copy([s1])
        let skipped = await ops.paste(into: dst, window: nil)
        #expect(skipped.isEmpty)

        // Replace recycles existing item into Trash safely (never unlinking blindly) and copies new file.
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .replace, applyToAll: false) }
        ops.clipboard.copy([s1])
        let replaced = await ops.paste(into: dst, window: nil)
        #expect(replaced.count == 1)
        let attrs = try FileManager.default.attributesOfItem(atPath: dst.appendingPathComponent("one.txt").path)
        #expect((attrs[.size] as? Int) == 11)
        let trashedItems = try FileManager.default.contentsOfDirectory(atPath: backend.trashDir.path)
        #expect(trashedItems.contains("one.txt"))
    }

    // MARK: Trash, Duplicate, Delete Immediately, Protected Paths, Broken Symlinks

    @Test func moveToTrashAndUndoPutBack() async throws {
        let file = try scratch.makeFile("tr/doc.txt", bytes: 25)
        let trashed = await ops.moveToTrash([file], window: nil)
        #expect(trashed == [file])
        #expect(!FileManager.default.fileExists(atPath: file.path))

        ops.undoManager.undo()
        await waitUndo()
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func deleteImmediatelyRequiresConfirmationAndNeverStripsLocks() async throws {
        let file = try scratch.makeFile("del/secret.txt", bytes: 8)
        ops.confirmPermanentDelete = { _, _ in false }
        #expect(await ops.deleteImmediately([file], window: nil).isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path))

        // Locked file (UF_IMMUTABLE) must fail deletion WITHOUT stripping its user-immutable flag!
        #expect(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(file.path, 0) }
        ops.confirmPermanentDelete = { _, _ in true }
        let deletedLocked = await ops.deleteImmediately([file], window: nil)
        #expect(deletedLocked.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path))
        var st = stat()
        try #require(lstat(file.path, &st) == 0)
        #expect((st.st_flags & UInt32(UF_IMMUTABLE)) != 0)

        // Unlock and delete normally.
        #expect(chflags(file.path, 0) == 0)
        let deleted = await ops.deleteImmediately([file], window: nil)
        #expect(deleted == [file])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func protectedPathsCannotBeRenamedTrashedOrDeleted() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(FileOperations.isProtectedItem(URL(fileURLWithPath: "/")))
        #expect(FileOperations.isProtectedItem(URL(fileURLWithPath: "/Applications")))
        #expect(FileOperations.isProtectedItem(URL(fileURLWithPath: "/System")))
        #expect(FileOperations.isProtectedItem(home))
        #expect(FileOperations.isProtectedItem(home.appendingPathComponent("Desktop")))
        #expect(FileOperations.isProtectedItem(home.appendingPathComponent("Library")))
        #expect(FileOperations.isProtectedItem(URL(fileURLWithPath: "/System/Volumes/Data/Applications")))
        #expect(!FileOperations.isProtectedItem(scratch.url("normal-folder")))
    }

    @Test func nextAvailableURLDetectsDanglingSymlinks() throws {
        let dir = try scratch.makeFolder("sym")
        let linkURL = dir.appendingPathComponent("untitled folder")
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "/nonexistent/target")
        let next = FileOperations.nextAvailableURL(in: dir, base: "untitled folder")
        #expect(next.lastPathComponent == "untitled folder 2")
    }
}
