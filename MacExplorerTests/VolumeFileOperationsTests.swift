import AppKit
import Darwin
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

/// Opt-in (`MX_VOLUME_TESTS=1`, with `MX_VOLUME_DIR` a scratch folder and `MX_FAT_IMAGE` a FAT or
/// exFAT disk image, as in `SubfolderScannerTests`): copies, moves and the Trash on a second
/// volume of the kind a USB stick has, where nothing is cloned and a move is a copy.
///
/// The image is copied and mounted out of sight for each test, so the image itself stays blank.
@Suite(
    "File operations on another volume",
    .enabled(if: ProcessInfo.processInfo.environment["MX_VOLUME_TESTS"] == "1"),
    .serialized)
@MainActor
struct VolumeFileOperationsTests {
    /// A copy of the image, mounted for as long as this object lives.
    nonisolated final class MountedImage {
        let root: URL
        let volume: URL

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            let directory = try #require(environment["MX_VOLUME_DIR"])
            let image = try #require(environment["MX_FAT_IMAGE"])
            root = URL(fileURLWithPath: directory).appendingPathComponent("volume-\(UUID().uuidString)")
            volume = root.appendingPathComponent("stick")
            try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
            let copy = root.appendingPathComponent("image.dmg")
            try FileManager.default.copyItem(at: URL(fileURLWithPath: image), to: copy)
            try Self.hdiutil(["attach", "-nobrowse", "-noautoopen", "-mountpoint", volume.path, copy.path])
        }

        deinit {
            try? Self.hdiutil(["detach", volume.path, "-force"])
            try? FileManager.default.removeItem(at: root)
        }

        private static func hdiutil(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
    }

    let image: MountedImage
    let backend = RealTrashTests.RecordingBackend()
    let ops: FileOperations
    let errors = ShownErrors()

    init() throws {
        image = try MountedImage()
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

    @discardableResult
    private func makeFile(_ relative: String, bytes: Int, fill: UInt8 = 0) throws -> URL {
        let url = image.root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: fill, count: bytes).write(to: url)
        return url
    }

    /// Names, kinds, sizes and contents of a tree, one line per item.
    private func describe(_ root: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted().map { path in
            let full = root.appendingPathComponent(path).path
            var info = stat()
            try #require(lstat(full, &info) == 0)
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                return "\(path) -> \(try FileManager.default.destinationOfSymbolicLink(atPath: full))"
            case S_IFREG:
                let data = try Data(contentsOf: URL(fileURLWithPath: full))
                return "\(path) size=\(data.count) hash=\(data.hashValue)"
            default:
                return "\(path)/"
            }
        }
    }

    /// Every name under `root` as the directory itself lists them, "._" files included.
    private func trueNames(_ root: URL, prefix: String = "") throws -> [String] {
        let directory = try #require(opendir(root.path))
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        var lines: [String] = []
        for name in names.sorted() {
            lines.append(prefix + name)
            var info = stat()
            let url = root.appendingPathComponent(name)
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                lines += try trueNames(url, prefix: prefix + name + "/")
            }
        }
        return lines
    }

    private func undo() async {
        ops.undoManager.undo()
        await ops.waitForPendingUndoWork()
    }

    private func redo() async {
        ops.undoManager.redo()
        await ops.waitForPendingUndoWork()
    }

    @Test func aCopyOntoTheVolumeMatchesFileManagersAndComesBackWhole() throws {
        #expect(!FileTransfer.onSameVolume(image.root, image.volume))
        let tree = image.root.appendingPathComponent("tree")
        try makeFile("tree/a.txt", bytes: 5, fill: 1)
        try makeFile("tree/sub/b.bin", bytes: 300_000, fill: 7)
        try makeFile("tree/.hidden", bytes: 6, fill: 2)
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("link").path, withDestinationPath: "a.txt")
        let value = Array("tagged".utf8)
        try #require(setxattr(tree.appendingPathComponent("a.txt").path, "com.sebastienguillon.MacExplorer.test", value, value.count, 0, 0) == 0)

        // Whatever FileManager's copy makes of this tree on this volume, ours makes the same.
        let reference = image.volume.appendingPathComponent("by-filemanager")
        try FileManager.default.copyItem(at: tree, to: reference)
        let mine = image.volume.appendingPathComponent("by-transfer")
        let progress = TransferProgress()
        try FileTransfer.copy(from: tree, to: mine, progress: progress)
        let onVolume = (ours: try describe(mine), fileManagers: try describe(reference))
        #expect(onVolume.ours == onVolume.fileManagers, "ours: \(onVolume.ours) FileManager's: \(onVolume.fileManagers)")
        #expect(progress.snapshot.bytesDone == 5 + 300_000 + 6)

        // The volume keeps extended attributes in "._name" files. FileManager's own listing
        // leaves them out, so the true contents are read here.
        #expect(!FileTransfer.volumeKeepsExtendedAttributes(atPath: image.volume.path))
        #expect(FileTransfer.volumeKeepsExtendedAttributes(atPath: image.root.path))
        #expect(try trueNames(mine) == trueNames(reference))
        #expect(try trueNames(mine).contains("._a.txt"))

        // From the volume to another folder on it: those files must not be copied as files,
        // or they collide with the ones macOS writes for the copies.
        let again = image.volume.appendingPathComponent("again")
        try FileTransfer.copy(from: mine, to: again)
        let referenceAgain = image.volume.appendingPathComponent("reference-again")
        try FileManager.default.copyItem(at: reference, to: referenceAgain)
        #expect(try trueNames(again) == trueNames(referenceAgain))
        #expect(try describe(again) == describe(referenceAgain))

        // And back onto the Mac's disk, where none of them may land.
        let back = image.root.appendingPathComponent("back")
        try FileTransfer.copy(from: mine, to: back)
        let referenceBack = image.root.appendingPathComponent("reference-back")
        try FileManager.default.copyItem(at: reference, to: referenceBack)
        #expect(try trueNames(back) == trueNames(referenceBack))
        #expect(try !trueNames(back).contains { $0.hasPrefix("._") || $0.contains("/._") })
        var buffer = [UInt8](repeating: 0, count: 64)
        let attribute = getxattr(back.appendingPathComponent("a.txt").path, "com.sebastienguillon.MacExplorer.test", &buffer, buffer.count, 0, 0)
        #expect(attribute == 6)  // "tagged" made the round trip
        let onDisk = (ours: try describe(back), fileManagers: try describe(referenceBack))
        #expect(onDisk.ours == onDisk.fileManagers, "ours: \(onDisk.ours) FileManager's: \(onDisk.fileManagers)")
        #expect(try Data(contentsOf: back.appendingPathComponent("sub/b.bin")) == Data(repeating: 7, count: 300_000))
    }

    /// Dragged to another volume, items are copied; with ⌘ held they are moved. Within the
    /// volume they are moved.
    @Test func aDropOnAnotherVolumeCopiesUnlessCommandIsHeld() async throws {
        let original = try makeFile("disk/report.txt", bytes: 70_000, fill: 7)
        let copies = image.volume.appendingPathComponent("Copies")
        let moves = image.volume.appendingPathComponent("Moves")
        for folder in [copies, moves] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let drops = FileDropCoordinator()
        drops.operations = ops

        let drag = FakeDrag([original])
        #expect(drops.dragOperation(for: drag, onto: copies) == .copy)
        #expect(drops.acceptDrop(drag, onto: copies))
        let copy = copies.appendingPathComponent("report.txt")
        #expect(await eventually { !ops.isTransferring && size(copy) == 70_000 })
        #expect(exists(original))

        let withCommand = FakeDrag([original], allowed: .generic)
        #expect(drops.dragOperation(for: withCommand, onto: moves) == .generic)
        #expect(drops.acceptDrop(withCommand, onto: moves))
        #expect(await eventually { !ops.isTransferring && size(moves.appendingPathComponent("report.txt")) == 70_000 })
        #expect(!exists(original))

        let onTheVolume = FakeDrag([copy])
        #expect(drops.dragOperation(for: onTheVolume, onto: moves) == .move)
        #expect(drops.dragOperation(for: onTheVolume, onto: copies) == [])  // it is there already
        #expect(shownErrors.isEmpty)

        ops.undoManager.undo()
        await ops.waitForPendingUndoWork()
        #expect(size(original) == 70_000)
        #expect(!exists(moves.appendingPathComponent("report.txt")))
        #expect(shownErrors.isEmpty)
    }

    @Test func aMountedVolumeIsNeverMovedOrRenamedAsIfItWereAFolder() async throws {
        let inside = image.volume.appendingPathComponent("keep.txt")
        try Data(count: 9).write(to: inside)
        #expect(FileTransfer.isMountPoint(image.volume))
        #expect(!FileTransfer.isMountPoint(image.root))
        #expect(FileOperations.isProtectedItem(image.volume))

        // Taken for a folder on another disk, it would be copied whole and then emptied.
        let renamed = image.root.appendingPathComponent("renamed")
        #expect(throws: (any Error).self) { try FileTransfer.move(from: image.volume, to: renamed) }
        #expect(!exists(renamed))
        #expect(size(inside) == 9)

        #expect(await ops.rename(url: image.volume, expectedFileID: nil, to: "renamed", window: nil) == nil)
        #expect(await ops.moveToTrash([image.volume], window: nil).isEmpty)
        #expect(!exists(renamed))
        #expect(size(inside) == 9)
        #expect(shownErrors.count == 2)
    }

    /// On FAT and exFAT an empty file gets a new number at every rename, so Undo cannot go by
    /// numbers there. New File makes exactly such a file, and is renamed straight away.
    @Test func aNewEmptyFileOnTheVolumeCanBeRenamedAndUndone() async throws {
        let folder = image.volume.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let made = try #require(await ops.newFile(in: folder, window: nil))
        let renamed = try #require(await ops.rename(url: made, expectedFileID: nil, to: "todo.txt", window: nil))
        #expect(size(renamed) == 0)

        await undo()  // the rename
        #expect(exists(made))
        #expect(!exists(renamed))
        await undo()  // the new file: to the volume's Trash
        #expect(!exists(made))
        await redo()
        #expect(exists(made))
        await redo()
        #expect(exists(renamed))

        // The same through the Trash and back, twice.
        #expect(await ops.moveToTrash([renamed], window: nil).count == 1)
        await undo()
        await redo()
        await undo()
        #expect(exists(renamed))
        #expect(shownErrors.isEmpty)
    }

    @Test func aMoveOntoTheVolumeOnlyRemovesTheOriginalOnceTheCopyIsWhole() throws {
        let big = try makeFile("movie.bin", bytes: 48 << 20, fill: 9)
        let target = image.volume.appendingPathComponent("movie.bin")

        // Stopped part-way: the original is intact and the volume holds nothing.
        let progress = TransferProgress()
        let cancel = CancelFlag()
        let watcher = Thread {
            while !cancel.isSet {
                if progress.snapshot.bytesDone >= 1 << 20 { cancel.set() }
                usleep(100)
            }
        }
        watcher.start()
        let error = #expect(throws: (any Error).self) {
            try FileTransfer.move(from: big, to: target, progress: progress, cancel: cancel)
        }
        cancel.set()
        #expect(error.map(FileTransfer.isCancellation) == true)
        #expect(size(big) == 48 << 20)
        #expect(!exists(target))

        let whole = TransferProgress()
        try FileTransfer.move(from: big, to: target, progress: whole)
        #expect(!exists(big))
        #expect(size(target) == 48 << 20)
        #expect(whole.snapshot.bytesDone == 48 << 20)
    }

    @Test func pasteReplaceAndTheTrashWorkOnTheVolume() async throws {
        let new = try makeFile("source/report.txt", bytes: 11, fill: 1)
        let folder = image.volume.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appendingPathComponent("report.txt")
        try Data(repeating: 2, count: 100).write(to: old)
        ops.resolveConflict = { _, _, _ in ConflictDecision(choice: .replace, applyToAll: false) }

        // Replace: the old item goes to the volume's own Trash, and Undo brings it back.
        ops.clipboard.copy([new])
        #expect(await ops.paste(into: folder, window: nil).count == 1)
        #expect(size(old) == 11)
        let trashed = backend.trashed.withLock { $0 }
        #expect(trashed.count == 1)
        #expect(trashed.allSatisfy { $0.path.hasPrefix(image.volume.path) })

        await undo()
        #expect(size(old) == 100)
        await redo()
        #expect(size(old) == 11)
        await undo()
        #expect(size(old) == 100)

        // Move to Trash and put back.
        #expect(await ops.moveToTrash([old], window: nil).count == 1)
        #expect(!exists(old))
        await undo()
        #expect(size(old) == 100)

        // A cut and paste from the volume to the Mac's disk, and back by Undo.
        let inbox = image.root.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        ops.clipboard.cut([old])
        #expect(await ops.paste(into: inbox, window: nil).count == 1)
        #expect(!exists(old))
        #expect(size(inbox.appendingPathComponent("report.txt")) == 100)
        await undo()
        #expect(size(old) == 100)
        #expect(!exists(inbox.appendingPathComponent("report.txt")))

        #expect(shownErrors.isEmpty)
    }
}
