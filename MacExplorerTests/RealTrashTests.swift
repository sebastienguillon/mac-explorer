import AppKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Opt-in (`MX_REAL_TRASH_TESTS=1`): the file operations against the real Trash, through
/// `NSWorkspace` as the app runs them, on throwaway files made here.
///
/// The other suites use a stand-in for the Trash, so this is the only place that shows the real
/// one behaves as the code assumes: items can be moved back out of it, and what the system
/// reports for a folder is found again. Whatever a test sends to the Trash is taken out before
/// it ends, put back by Undo or removed.
@Suite(
    "File operations against the real Trash",
    .enabled(if: ProcessInfo.processInfo.environment["MX_REAL_TRASH_TESTS"] == "1"),
    .serialized)
@MainActor
struct RealTrashTests {
    /// The real backend, noting where each trashed item went so the test can clean up.
    final class RecordingBackend: FileOperationBackend, @unchecked Sendable {
        let real = MacOSFileBackend()
        let trashed = Mutex<[URL]>([])

        func recycle(_ urls: [URL]) async -> BackendResult {
            let result = await real.recycle(urls)
            trashed.withLock { $0.append(contentsOf: result.urls.values) }
            return result
        }

        func duplicate(_ urls: [URL]) async -> BackendResult {
            await real.duplicate(urls)
        }

        @MainActor func revealInFinder(_ urls: [URL]) {}
    }

    let scratch: Scratch
    let backend = RecordingBackend()
    let ops: FileOperations
    let errors = ShownErrors()

    init() throws {
        scratch = try Scratch()
        ops = FileOperations(clipboard: FileClipboard(pasteboard: NSPasteboard.withUniqueName()), backend: backend)
        ops.presentError = { [errors] message, detail, _, _ in errors.entries.append((message, detail)) }
    }

    private var shownErrors: [String] {
        errors.entries.map { [$0.0, $0.1].compactMap { $0 }.joined(separator: " | ") }
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func size(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
    }

    private func undo() async {
        ops.undoManager.undo()
        await ops.waitForPendingUndoWork()
    }

    private func redo() async {
        ops.undoManager.redo()
        await ops.waitForPendingUndoWork()
    }

    /// What this test still has in the Trash. (An item trashed twice can get the same place twice.)
    private var leftInTrash: [URL] {
        var seen: Set<String> = []
        return backend.trashed.withLock { $0 }.filter { seen.insert($0.path).inserted && exists($0) }
    }

    /// Removes this test's leftovers from the Trash; returns the names it could not remove.
    private func emptyOwnTrash() -> [String] {
        for url in leftInTrash { try? FileManager.default.removeItem(at: url) }
        return leftInTrash.map(\.lastPathComponent)
    }

    @Test func aFileAndAFolderGoToTheTrashAndComeBack() async throws {
        let file = try scratch.makeFile("MacExplorer test/MacExplorer test document.txt", bytes: 25)
        let folder = try scratch.makeFolder("MacExplorer test/MacExplorer test folder")
        let child = try scratch.makeFile("MacExplorer test/MacExplorer test folder/inside.txt", bytes: 7)

        let gone = await ops.moveToTrash([file, folder], window: nil)
        #expect(gone.count == 2)
        #expect(!exists(file))
        #expect(!exists(folder))
        #expect(leftInTrash.count == 2)
        #expect(leftInTrash.allSatisfy { $0.path.contains("/.Trash") })

        await undo()
        #expect(size(file) == 25)
        #expect(size(child) == 7)
        #expect(leftInTrash.isEmpty)

        await redo()
        #expect(!exists(file))
        #expect(!exists(folder))
        #expect(leftInTrash.count == 2)

        await undo()
        #expect(size(file) == 25)
        #expect(size(child) == 7)
        #expect(shownErrors.isEmpty)
        #expect(emptyOwnTrash().isEmpty)
    }

    @Test func replaceSendsTheOldItemToTheTrashAndUndoBringsItBack() async throws {
        let destination = try scratch.makeFolder("MacExplorer test/destination")
        let new = try scratch.makeFile("MacExplorer test/source/MacExplorer test report.txt", bytes: 11)
        let old = try scratch.makeFile("MacExplorer test/destination/MacExplorer test report.txt", bytes: 100)
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .replace, applyToAll: false) }

        ops.clipboard.copy([new])
        #expect(await ops.paste(into: destination, window: nil).count == 1)
        #expect(size(old) == 11)
        #expect(leftInTrash.count == 1)

        await undo()
        #expect(size(old) == 100)
        #expect(size(new) == 11)

        await redo()
        #expect(size(old) == 11)

        await undo()
        #expect(size(old) == 100)
        #expect(shownErrors.isEmpty)
        // The undone copy is what remains in the Trash.
        #expect(leftInTrash.count == 1)
        #expect(emptyOwnTrash().isEmpty)
    }

    @Test func newFolderAndDuplicateUndoThroughTheTrash() async throws {
        let home = try scratch.makeFolder("MacExplorer test")
        let created = try #require(await ops.newFolder(in: home, window: nil))
        let file = try scratch.makeFile("MacExplorer test/MacExplorer test original.txt", bytes: 10)
        let folder = try scratch.makeFolder("MacExplorer test/MacExplorer test album")
        try scratch.makeFile("MacExplorer test/MacExplorer test album/photo.bin", bytes: 64)

        // The system's own Duplicate, for a file and for a folder.
        let copies = await ops.duplicate([file, folder], window: nil)
        #expect(copies.count == 2)
        #expect(copies.allSatisfy(exists))

        await undo()
        #expect(!copies.contains(where: exists))
        #expect(leftInTrash.count == 2)
        await redo()
        #expect(copies.allSatisfy(exists))
        #expect(leftInTrash.isEmpty)

        await undo()  // the duplicates
        await undo()  // the new folder
        #expect(!exists(created))
        await redo()
        #expect(exists(created))

        #expect(exists(file))
        #expect(exists(folder))
        #expect(shownErrors.isEmpty)
        #expect(emptyOwnTrash().isEmpty)
    }
}
