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
    /// Names the mock Trash refuses, as the real one does for some items of a batch.
    let refusedNames = Mutex<Set<String>>([])

    init(trashDir: URL) throws {
        self.trashDir = trashDir
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
    }

    func recycle(_ urls: [URL]) async -> BackendResult {
        if let err = recycleFailure.withLock({ $0 }) { return BackendResult(error: err) }
        let refused = refusedNames.withLock { $0 }
        var result = BackendResult()
        for url in urls {
            if refused.contains(url.lastPathComponent) {
                result.error = CocoaError(.fileWriteNoPermission)
                continue
            }
            let dest = FileOperations.nextAvailableURL(in: trashDir, base: url.lastPathComponent)
            do {
                try FileManager.default.moveItem(at: url, to: dest)
                result.urls[url] = dest
            } catch {
                result.error = error
            }
        }
        return result
    }

    func duplicate(_ urls: [URL]) async -> BackendResult {
        var result = BackendResult()
        for url in urls {
            let dest = FileOperations.copyNameURL(for: url, in: url.deletingLastPathComponent())
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                result.urls[url] = dest
            } catch {
                result.error = error
            }
        }
        return result
    }

    @MainActor func revealInFinder(_ urls: [URL]) {
        revealed.withLock { $0.append(urls) }
    }
}

/// The errors the operations showed during a test: (message, detail).
@MainActor final class ShownErrors {
    var entries: [(String, String?)] = []
}

@Suite("Native file operations")
@MainActor
struct FileOperationsTests {
    let scratch: Scratch
    let backend: MockFileBackend
    let pasteboard: NSPasteboard
    let ops: FileOperations
    let errors = ShownErrors()

    init() throws {
        scratch = try Scratch()
        backend = try MockFileBackend(trashDir: scratch.url(".MockTrash"))
        pasteboard = NSPasteboard.withUniqueName()
        ops = FileOperations(clipboard: FileClipboard(pasteboard: pasteboard), backend: backend)
        ops.presentError = { [errors] message, detail, _, _ in errors.entries.append((message, detail)) }
    }

    private func waitUndo() async {
        await ops.waitForPendingUndoWork()
    }

    private var shownErrors: [(String, String?)] { errors.entries }

    private func size(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private var trashNames: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: backend.trashDir.path)) ?? []).sorted()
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

    // MARK: Replace, Undo that cannot be done, Stop

    @Test func undoAfterReplaceBringsBackTheReplacedItemAndRedoReplacesItAgain() async throws {
        let dst = try scratch.makeFolder("rdst")
        let new = try scratch.makeFile("rsrc/one.txt", bytes: 11)
        let old = try scratch.makeFile("rdst/one.txt", bytes: 100)
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .replace, applyToAll: false) }

        ops.clipboard.copy([new])
        #expect(await ops.paste(into: dst, window: nil).map(\.path) == [old.path])
        #expect(size(old) == 11)
        #expect(trashNames.count == 1)

        // Undo: the copy goes to the Trash and the replaced item comes back.
        ops.undoManager.undo()
        await waitUndo()
        #expect(size(old) == 100)
        #expect(size(new) == 11)
        #expect(trashNames.count == 1)

        ops.undoManager.redo()
        await waitUndo()
        #expect(size(old) == 11)
        #expect(trashNames.count == 1)

        ops.undoManager.undo()
        await waitUndo()
        #expect(size(old) == 100)
        #expect(shownErrors.isEmpty)
    }

    @Test func undoAfterAReplacingMoveRestoresBothItems() async throws {
        let dst = try scratch.makeFolder("mdst")
        let new = try scratch.makeFile("msrc/one.txt", bytes: 11)
        let old = try scratch.makeFile("mdst/one.txt", bytes: 100)
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .replace, applyToAll: false) }

        ops.clipboard.cut([new])
        #expect(await ops.paste(into: dst, window: nil).count == 1)
        #expect(!exists(new))
        #expect(size(old) == 11)

        ops.undoManager.undo()
        await waitUndo()
        #expect(size(new) == 11)
        #expect(size(old) == 100)
        #expect(trashNames.isEmpty)

        ops.undoManager.redo()
        await waitUndo()
        #expect(!exists(new))
        #expect(size(old) == 11)
        #expect(shownErrors.isEmpty)
    }

    @Test func aReplaceThatFailsPutsTheReplacedItemBack() async throws {
        let dst = try scratch.makeFolder("fdst")
        let new = try scratch.makeFile("fsrc/one.txt", bytes: 11)
        let old = try scratch.makeFile("fdst/one.txt", bytes: 100)
        // The source vanishes while the question is on screen, so the copy fails after the
        // existing item has already gone to the Trash.
        ops.resolveConflict = { _, _, _ in
            try? FileManager.default.removeItem(at: new)
            return ConflictDecision(choice: .replace, applyToAll: false)
        }

        ops.clipboard.copy([new])
        #expect(await ops.paste(into: dst, window: nil).isEmpty)
        #expect(size(old) == 100)
        #expect(trashNames.isEmpty)
        #expect(shownErrors.count == 1)
        #expect(!ops.undoManager.canUndo)
    }

    @Test func stoppingDuringAReplacePutsTheReplacedItemBack() async throws {
        let dst = try scratch.makeFolder("cdst2")
        let new = try scratch.makeFile("csrc2/one.txt", bytes: 11)
        let old = try scratch.makeFile("cdst2/one.txt", bytes: 100)
        var session: TransferSession?
        ops.transferWillBegin = { session = $0 }
        // Stop is pressed just as Replace is chosen: the copy is abandoned as it starts.
        ops.resolveConflict = { _, _, _ in
            session?.cancel.set()
            return ConflictDecision(choice: .replace, applyToAll: false)
        }

        ops.clipboard.copy([new])
        #expect(await ops.paste(into: dst, window: nil).isEmpty)
        #expect(size(old) == 100)
        #expect(size(new) == 11)
        #expect(trashNames.isEmpty)
        #expect(shownErrors.isEmpty)
    }

    @Test func aFolderCannotBeReplacedByAnItemItContains() async throws {
        let outer = try scratch.makeFolder("nest/foo")
        let inner = try scratch.makeFolder("nest/foo/foo")
        try scratch.makeFile("nest/foo/keep.txt", bytes: 5)
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .replace, applyToAll: false) }

        // Pasting nest/foo/foo into nest collides with nest/foo, the folder that holds it.
        ops.clipboard.copy([inner])
        #expect(await ops.paste(into: scratch.url("nest"), window: nil).isEmpty)
        #expect(exists(outer.appendingPathComponent("keep.txt")))
        #expect(exists(inner))
        #expect(trashNames.isEmpty)
        #expect(shownErrors.count == 1)
    }

    @Test func stoppingAPasteLeavesNothingHalfDone() async throws {
        let dst = try scratch.makeFolder("sdst")
        let tree = try scratch.makeFolder("ssrc/tree")
        try scratch.makeFile("ssrc/tree/a.bin", bytes: 4096)
        ops.transferWillBegin = { session in session.cancel.set() }

        ops.clipboard.copy([tree])
        #expect(await ops.paste(into: dst, window: nil).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path).isEmpty)

        ops.clipboard.cut([tree])
        #expect(await ops.paste(into: dst, window: nil).isEmpty)
        #expect(exists(tree.appendingPathComponent("a.bin")))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dst.path).isEmpty)
        #expect(shownErrors.isEmpty)
        #expect(!ops.undoManager.canUndo)
    }

    @Test func anUndoThatCannotBeDoneSaysSo() async throws {
        let file = try scratch.makeFile("und/doc.txt", bytes: 25)
        #expect(await ops.moveToTrash([file], window: nil).count == 1)
        // Something else takes the name before the undo.
        try scratch.makeFile("und/doc.txt", bytes: 3)

        ops.undoManager.undo()
        await waitUndo()
        #expect(size(file) == 3)  // the newcomer is untouched
        #expect(trashNames == ["doc.txt"])  // and the trashed item is still safe in the Trash
        #expect(shownErrors.count == 1)
        #expect(shownErrors.first?.0 == String(localized: "Undo couldn’t be completed."))
    }

    @Test func undoLeavesAloneAnItemThatIsNotTheOneItMade() async throws {
        let dst = try scratch.makeFolder("idst")
        let source = try scratch.makeFile("isrc/a.txt", bytes: 10)
        ops.clipboard.copy([source])
        let copy = try #require(await ops.paste(into: dst, window: nil).first)
        // The copy is deleted and another file takes its name.
        try FileManager.default.removeItem(at: copy)
        try scratch.makeFile("idst/a.txt", bytes: 77)

        ops.undoManager.undo()
        await waitUndo()
        #expect(size(copy) == 77)
        #expect(trashNames.isEmpty)
        #expect(shownErrors.count == 1)
    }

    @Test func aBatchTheTrashOnlyPartlyTakesIsReportedAndStillUndoable() async throws {
        let a = try scratch.makeFile("part/a.txt", bytes: 1)
        let b = try scratch.makeFile("part/b.txt", bytes: 2)
        backend.refusedNames.withLock { $0 = ["b.txt"] }

        let gone = await ops.moveToTrash([a, b], window: nil)
        #expect(gone.map(\.lastPathComponent) == ["a.txt"])
        #expect(!exists(a))
        #expect(exists(b))
        #expect(shownErrors.count == 1)

        ops.undoManager.undo()
        await waitUndo()
        #expect(exists(a))
        #expect(shownErrors.count == 1)
    }

    @Test func deleteImmediatelyLeavesAnItemSwappedWhileTheQuestionIsUp() async throws {
        let file = try scratch.makeFile("swap/doc.txt", bytes: 8)
        ops.confirmPermanentDelete = { _, _ in
            try? FileManager.default.removeItem(at: file)
            try? Data(count: 500).write(to: file)
            return true
        }
        #expect(await ops.deleteImmediately([file], window: nil).isEmpty)
        #expect(size(file) == 500)
        #expect(shownErrors.count == 1)
    }

    @Test func undoAndRedoInQuickSuccessionEndWhereTheyShould() async throws {
        let file = try scratch.makeFile("quick/doc.txt", bytes: 25)
        #expect(await ops.moveToTrash([file], window: nil).count == 1)
        // No waiting in between: the file work queues up and runs in order.
        ops.undoManager.undo()
        ops.undoManager.redo()
        ops.undoManager.undo()
        await waitUndo()
        #expect(exists(file))
        #expect(trashNames.isEmpty)
        #expect(shownErrors.isEmpty)
    }

    @Test func duplicateIsUndoable() async throws {
        let file = try scratch.makeFile("dup/a.txt", bytes: 10)
        let copy = try #require(await ops.duplicate([file], window: nil).first)
        #expect(size(copy) == 10)
        ops.undoManager.undo()
        await waitUndo()
        #expect(!exists(copy))
        #expect(exists(file))
        ops.undoManager.redo()
        await waitUndo()
        #expect(size(copy) == 10)
        #expect(shownErrors.isEmpty)
    }

    // MARK: Found in review

    @Test func aPasteAskedForWhileAnotherRunsIsRefused() async throws {
        let dst = try scratch.makeFolder("serial-dst")
        let source = try scratch.makeFile("serial-src/one.txt", bytes: 11)
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .replace, applyToAll: false) }
        let log = ShownErrors()
        ops.transferWillBegin = { _ in log.entries.append(("begin", nil)) }
        ops.clipboard.copy([source])

        // The same paste twice at once, as from ⌘V pressed twice. The second must not run
        // alongside the first: it would take the first's half-made copy for an existing item.
        // It is refused, not queued, so nothing gets pasted later than it was asked for.
        let ops = ops
        let first = Task { @MainActor in
            let made = await ops.paste(into: dst, window: nil)
            log.entries.append(("end", nil))
            return made
        }
        let second = Task { @MainActor in
            let made = await ops.paste(into: dst, window: nil)
            log.entries.append(("end", nil))
            return made
        }
        let made = await (first.value, second.value)
        #expect(made.0.count == 1 && made.1.isEmpty)
        // Only one of the two ever began copying.
        #expect(log.entries.map(\.0).sorted() == ["begin", "end", "end"])
        #expect(size(dst.appendingPathComponent("one.txt")) == 11)
        #expect(trashNames.isEmpty)
        #expect(size(source) == 11)
        #expect(shownErrors.isEmpty)
        #expect(!ops.isTransferring)

        // And once it is over, Paste works again.
        #expect(await ops.paste(into: dst, window: nil).count == 1)
        #expect(trashNames.count == 1)
    }

    @Test func aPasteIsRefusedWhileAnUndoIsStillAtWork() async throws {
        let dst = try scratch.makeFolder("busy-dst")
        let source = try scratch.makeFile("busy-src/one.txt", bytes: 11)
        let other = try scratch.makeFile("busy-src/other.txt", bytes: 5)
        #expect(await ops.moveToTrash([other], window: nil).count == 1)
        ops.clipboard.copy([source])

        // Undo's file work is queued but has not run: a paste now could cross it.
        ops.undoManager.undo()
        #expect(ops.isTransferring)
        #expect(await ops.paste(into: dst, window: nil).isEmpty)
        await waitUndo()
        #expect(exists(other))
        #expect(!ops.isTransferring)
        #expect(await ops.paste(into: dst, window: nil).count == 1)
        #expect(shownErrors.isEmpty)
    }

    @Test func aCutPastedTwiceMovesOnce() async throws {
        let dst = try scratch.makeFolder("twice-dst")
        let source = try scratch.makeFile("twice-src/one.txt", bytes: 11)
        ops.clipboard.cut([source])
        async let first = ops.paste(into: dst, window: nil)
        async let second = ops.paste(into: dst, window: nil)
        let made = await (first, second)
        // One of them moved the item; the other was refused.
        #expect(made.0.count + made.1.count == 1)
        #expect(size(dst.appendingPathComponent("one.txt")) == 11)
        #expect(!exists(source))
        // The item is no longer where the clipboard said, so there is nothing left to paste.
        #expect(!ops.clipboard.hasFiles)
        #expect(await ops.paste(into: dst, window: nil).isEmpty)
        #expect(shownErrors.isEmpty)
    }

    @Test func aMoveLeavesTheClipboardAloneIfSomethingElseWasCopiedMeanwhile() async throws {
        let dst = try scratch.makeFolder("keep-dst")
        let source = try scratch.makeFile("keep-src/one.txt", bytes: 11)
        ops.clipboard.cut([source])
        ops.transferWillBegin = { [pasteboard] _ in
            pasteboard.clearContents()
            pasteboard.setString("copied elsewhere during the move", forType: .string)
        }
        #expect(await ops.paste(into: dst, window: nil).count == 1)
        #expect(pasteboard.string(forType: .string) == "copied elsewhere during the move")
        #expect(!ops.clipboard.isCutMode)
    }

    @Test func undoOnlyTakesOutOfTheTrashTheItemThatWasSentThere() async throws {
        let file = try scratch.makeFile("same-name/report.txt", bytes: 25)
        #expect(await ops.moveToTrash([file], window: nil).count == 1)
        // The Trash is emptied, and another item of the same name is trashed from elsewhere.
        let inTrash = backend.trashDir.appendingPathComponent("report.txt")
        try FileManager.default.removeItem(at: inTrash)
        try Data(count: 999).write(to: inTrash)

        ops.undoManager.undo()
        await waitUndo()
        #expect(!exists(file))
        #expect(size(inTrash) == 999)
        #expect(shownErrors.count == 1)
    }

    @Test func theSystemsAnswerIsMatchedToWhatWasAskedHoweverItIsSpelled() {
        let folder = URL(fileURLWithPath: "/tmp/mx/album", isDirectory: false)
        let file = URL(fileURLWithPath: "/tmp/mx/a.txt")
        let answered = BackendResult(urls: [
            URL(fileURLWithPath: "/tmp/mx/album", isDirectory: true): URL(fileURLWithPath: "/trash/album"),
            file: URL(fileURLWithPath: "/trash/a.txt"),
        ]).keyed(by: [folder, file])
        #expect(answered.urls[folder]?.path == "/trash/album")
        #expect(answered.urls[file]?.path == "/trash/a.txt")

        // One asked for, one answered under a name that cannot be matched: it is that one.
        let single = BackendResult(urls: [URL(fileURLWithPath: "/elsewhere/spelled/differently"): URL(fileURLWithPath: "/trash/x")])
            .keyed(by: [file])
        #expect(single.urls[file]?.path == "/trash/x")
        // Two asked for: nothing is guessed.
        let two = BackendResult(urls: [URL(fileURLWithPath: "/elsewhere/odd"): URL(fileURLWithPath: "/trash/x")])
            .keyed(by: [folder, file])
        #expect(two.urls.isEmpty)
    }
}
