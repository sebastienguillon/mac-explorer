import Darwin
import Foundation
import Testing

@testable import MacExplorer

/// `FileTransfer`: the copy and move that paste runs, with progress and Stop.
@Suite("Copying and moving with progress")
struct FileTransferTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private static let attribute = "com.sebastienguillon.MacExplorer.test"

    /// A small tree with one of everything a copy has to carry over.
    private func makeTree(_ name: String) throws -> URL {
        let root = try scratch.makeFolder(name)
        try scratch.makeFolder("\(name)/sub/deep")
        try scratch.makeFolder("\(name)/empty")
        let text = root.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: text)
        try Data(repeating: 7, count: 300_000).write(to: root.appendingPathComponent("sub/b.bin"))
        try Data("hidden".utf8).write(to: root.appendingPathComponent(".hidden"))
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("link").path, withDestinationPath: "a.txt")
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("dangling").path, withDestinationPath: "/nonexistent/target")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
            ofItemAtPath: text.path)
        let value = Array("tagged".utf8)
        try #require(setxattr(text.path, Self.attribute, value, value.count, 0, 0) == 0)
        return root
    }

    /// The bytes of regular files in `makeTree`'s tree.
    private let treeBytes: Int64 = 5 + 300_000 + 6

    /// Everything about a tree that a copy must reproduce, one line per item.
    private func describe(_ root: URL) throws -> [String] {
        var lines: [String] = []
        for path in try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted() {
            let full = root.appendingPathComponent(path).path
            var info = stat()
            try #require(lstat(full, &info) == 0)
            var line = "\(path) mode=\(String(info.st_mode, radix: 8))"
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                line += " -> \(try FileManager.default.destinationOfSymbolicLink(atPath: full))"
            case S_IFREG:
                let data = try Data(contentsOf: URL(fileURLWithPath: full))
                line += " size=\(data.count) hash=\(data.hashValue) modified=\(info.st_mtimespec.tv_sec)"
                var buffer = [UInt8](repeating: 0, count: 64)
                let length = getxattr(full, Self.attribute, &buffer, buffer.count, 0, 0)
                if length > 0 { line += " attribute=\(String(decoding: buffer[..<length], as: UTF8.self))" }
            default:
                break
            }
            lines.append(line)
        }
        return lines
    }

    private func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func inode(_ url: URL) throws -> ino_t {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return info.st_ino
    }

    @Test func aCopyCarriesOverWhatFileManagersCopyDoes() throws {
        let tree = try makeTree("tree")
        let reference = scratch.url("by-filemanager")
        try FileManager.default.copyItem(at: tree, to: reference)
        let cloned = scratch.url("by-transfer")
        try FileTransfer.copy(from: tree, to: cloned)
        let written = scratch.url("by-transfer-written")
        try FileTransfer.copy(from: tree, to: written, allowClone: false)

        let expected = try describe(reference)
        #expect(expected.count == 8)
        #expect(try describe(tree) == expected)
        #expect(try describe(cloned) == expected)
        #expect(try describe(written) == expected)
    }

    @Test func aSingleFileCopies() throws {
        let file = try makeTree("one").appendingPathComponent("a.txt")
        let target = scratch.url("copied.txt")
        let progress = TransferProgress()
        try FileTransfer.copy(from: file, to: target, progress: progress, allowClone: false)
        #expect(try Data(contentsOf: target) == Data("hello".utf8))
        #expect(progress.snapshot.bytesDone == 5)
    }

    @Test func aCopyNeverLandsOnOrInsideSomethingThatExists() throws {
        let tree = try makeTree("src")
        let file = tree.appendingPathComponent("a.txt")
        let existingFolder = try scratch.makeFolder("existing-folder")
        let existingFile = try scratch.makeFile("existing-file", bytes: 5)

        // With the check, and without it: as when something takes the name between the check
        // and the copy. The system call would copy INTO an existing folder; this must not.
        for checking in [true, false] {
            for (source, destination) in [
                (tree, existingFolder), (file, existingFolder), (tree, existingFile), (file, existingFile),
            ] {
                let error = #expect(throws: CocoaError.self) {
                    try FileTransfer.copy(from: source, to: destination, checkingDestination: checking)
                }
                #expect(error?.code == .fileWriteFileExists)
            }
            // What was there is untouched: nothing copied in, nothing cleaned away.
            #expect(try FileManager.default.contentsOfDirectory(atPath: existingFolder.path).isEmpty)
            #expect(try Data(contentsOf: existingFile).count == 5)
        }
    }

    @Test func aMissingSourceIsAnErrorAndCreatesNothing() throws {
        let target = scratch.url("from-nothing")
        let error = #expect(throws: CocoaError.self) {
            try FileTransfer.copy(from: scratch.url("no-such-item"), to: target)
        }
        #expect(error?.code == .fileReadNoSuchFile)
        #expect(!exists(target))
    }

    @Test func aCopyStoppedBeforeItStartsCreatesNothing() throws {
        let tree = try makeTree("stop-src")
        let cancel = CancelFlag()
        cancel.set()
        let target = scratch.url("stop-dst")
        let error = #expect(throws: (any Error).self) {
            try FileTransfer.copy(from: tree, to: target, cancel: cancel)
        }
        #expect(error.map(FileTransfer.isCancellation) == true)
        #expect(!exists(target))
    }

    @Test func stoppingInTheMiddleOfAFileRemovesThePartialCopy() throws {
        let tree = try scratch.makeFolder("mid-src")
        try scratch.makeFile("mid-src/a-first.txt", bytes: 10)
        try scratch.makeFile("mid-src/big.bin", bytes: 16 << 20)
        let target = scratch.url("mid-dst")

        let progress = TransferProgress()
        let cancel = CancelFlag()
        // Stop as soon as the big file's bytes start to flow.
        let error = #expect(throws: (any Error).self) {
            try FileTransfer.copy(
                from: tree, to: target, progress: progress, cancel: cancel, allowClone: false,
                inspecting: { what, stage in
                    if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS { cancel.set() }
                })
        }
        #expect(error.map(FileTransfer.isCancellation) == true)
        #expect(progress.snapshot.bytesDone < 16 << 20)
        #expect(!exists(target))
        #expect(exists(tree.appendingPathComponent("big.bin")))
    }

    @Test func aStopRightAfterTheFirstItemIsMadeStillCleansUp() throws {
        let tree = try makeTree("first-src")
        // A cloned file is whole at the very step where Stop is noticed, and a folder exists
        // before anything is in it: both must go.
        for (name, source) in [("first-file", tree.appendingPathComponent("a.txt")), ("first-folder", tree)] {
            let cancel = CancelFlag()
            let target = scratch.url(name)
            let error = #expect(throws: (any Error).self) {
                try FileTransfer.copy(
                    from: source, to: target, cancel: cancel,
                    inspecting: { what, stage in
                        let isItemStart =
                            stage == COPYFILE_START && (what == COPYFILE_RECURSE_FILE || what == COPYFILE_RECURSE_DIR)
                        if !isItemStart { cancel.set() }
                    })
            }
            #expect(error.map(FileTransfer.isCancellation) == true)
            #expect(!exists(target))
        }
    }

    /// Gives every folder under `root` its owner's access back and clears locks, so the
    /// scratch folder can be removed when the test ends.
    private func unlock(_ root: URL) {
        var paths = [root.path]
        while let path = paths.popLast() {
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            if info.st_flags != 0 { lchflags(path, 0) }
            guard info.st_mode & S_IFMT == S_IFDIR else { continue }
            chmod(path, 0o755)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { paths.append(path + "/" + name) }
        }
    }

    @Test func aTreeHoldingAReadOnlyFolderCopiesAsFileManagerCopiesIt() throws {
        defer { unlock(scratch.root) }
        let tree = try scratch.makeFolder("ro-src")
        try scratch.makeFile("ro-src/sealed/inner/file.bin", bytes: 2000)
        try scratch.makeFile("ro-src/other.bin", bytes: 10)
        #expect(chmod(tree.appendingPathComponent("sealed/inner").path, 0o555) == 0)
        #expect(chmod(tree.appendingPathComponent("sealed").path, 0o555) == 0)

        let reference = scratch.url("ro-by-filemanager")
        try FileManager.default.copyItem(at: tree, to: reference)
        let expected = try describe(reference)
        #expect(expected.contains { $0.hasPrefix("sealed mode=40555") })
        for allowClone in [true, false] {
            let copy = scratch.url("ro-copy-\(allowClone)")
            try FileTransfer.copy(from: tree, to: copy, allowClone: allowClone)
            #expect(try describe(copy) == expected)
        }

        // Stopped at its very last step, when the read-only folders are complete: the partial
        // copy is this code's own work and is removed all the same.
        var steps = 0
        try FileTransfer.copy(from: tree, to: scratch.url("ro-counted"), inspecting: { _, _ in steps += 1 })
        let cancel = CancelFlag()
        var step = 0
        let target = scratch.url("ro-stopped")
        let error = #expect(throws: (any Error).self) {
            try FileTransfer.copy(
                from: tree, to: target, cancel: cancel,
                inspecting: { _, _ in
                    step += 1
                    if step == steps { cancel.set() }
                })
        }
        #expect(error.map(FileTransfer.isCancellation) == true)
        #expect(!exists(target))
    }

    @Test func aTreeHoldingALockedFolderCopiesAsFileManagerCopiesIt() throws {
        defer { unlock(scratch.root) }
        let tree = try scratch.makeFolder("locked-src")
        try scratch.makeFile("locked-src/vault/inside.bin", bytes: 2000)
        #expect(chflags(tree.appendingPathComponent("vault").path, UInt32(UF_IMMUTABLE)) == 0)

        func isLocked(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0
        }
        let reference = scratch.url("locked-by-filemanager")
        try FileManager.default.copyItem(at: tree, to: reference)
        for allowClone in [true, false] {
            let copy = scratch.url("locked-copy-\(allowClone)")
            try FileTransfer.copy(from: tree, to: copy, allowClone: allowClone)
            #expect(try describe(copy) == describe(reference))
            #expect(isLocked(copy.appendingPathComponent("vault")) == isLocked(reference.appendingPathComponent("vault")))
        }
    }

    @Test func aFailedCopyNeverRemovesSomethingThatTookItsPlace() throws {
        defer { unlock(scratch.root) }
        // The source cannot be read, so the copy fails at its first step, and meanwhile
        // something else has appeared under the destination's name.
        let tree = try scratch.makeFolder("unreadable-src")
        try scratch.makeFile("unreadable-src/a.bin", bytes: 10)
        #expect(chmod(tree.path, 0o000) == 0)
        let target = scratch.url("taken")
        #expect(throws: (any Error).self) {
            try FileTransfer.copy(
                from: tree, to: target,
                inspecting: { _, _ in
                    if !FileManager.default.fileExists(atPath: target.path) {
                        try? Data(count: 77).write(to: target)
                        chflags(target.path, UInt32(UF_IMMUTABLE))
                    }
                })
        }
        var info = stat()
        #expect(lstat(target.path, &info) == 0)
        #expect(info.st_size == 77)
        #expect(info.st_flags & UInt32(UF_IMMUTABLE) != 0)
    }

    @Test func aPartialCopyThatCannotBeRemovedIsReported() throws {
        defer { unlock(scratch.root) }
        let tree = try makeTree("left-src")
        let parent = try scratch.makeFolder("left-parent")
        let target = parent.appendingPathComponent("copy")
        let cancel = CancelFlag()
        // The folder being copied into turns read-only mid-copy: nothing can be removed from it.
        let error = #expect(throws: FileTransfer.PartialCopyLeft.self) {
            try FileTransfer.copy(
                from: tree, to: target, cancel: cancel,
                inspecting: { what, stage in
                    if what == COPYFILE_RECURSE_FILE, stage == COPYFILE_FINISH {
                        chmod(parent.path, 0o555)
                        cancel.set()
                    }
                })
        }
        #expect(error?.partial.path == target.path)
        #expect(error.map(FileTransfer.isCancellation) == true)
        #expect(exists(target))
    }

    @Test func aMoveNeverReplacesAFileAndCanChangeTheCaseOfAName() throws {
        let folder = try scratch.makeFolder("excl")
        let one = try scratch.makeFile("excl/one.txt", bytes: 1)
        let two = try scratch.makeFile("excl/two.txt", bytes: 2)
        let error = #expect(throws: CocoaError.self) { try FileTransfer.move(from: one, to: two) }
        #expect(error?.code == .fileWriteFileExists)
        #expect(try Data(contentsOf: one).count == 1)
        #expect(try Data(contentsOf: two).count == 2)

        try FileTransfer.move(from: one, to: folder.appendingPathComponent("ONE.txt"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["ONE.txt", "two.txt"])
    }

    @Test func anOriginalThatCannotBeRemovedIsReportedAndTheCopyIsWhole() throws {
        defer { unlock(scratch.root) }
        let tree = try makeTree("stuck-src")
        let expected = try describe(tree)
        #expect(chflags(tree.appendingPathComponent("a.txt").path, UInt32(UF_IMMUTABLE)) == 0)
        let target = scratch.url("stuck-dst")
        #expect(throws: FileTransfer.SourceNotRemoved.self) {
            try FileTransfer.move(from: tree, to: target, treatingAsAnotherVolume: true)
        }
        #expect(exists(tree.appendingPathComponent("a.txt")))
        unlock(target)
        #expect(try describe(target) == expected)
    }

    @Test func anOrdinaryFolderIsNotAMountPoint() throws {
        let folder = try scratch.makeFolder("plain")
        #expect(!FileTransfer.isMountPoint(folder))
        #expect(!FileTransfer.isMountPoint(scratch.url("no-such-folder")))
        #expect(FileTransfer.onSameVolume(folder, scratch.root))
        #expect(FileTransfer.volumeKeepsExtendedAttributes(atPath: folder.path))
    }

    @Test func progressAddsUpToTheMeasuredTotal() throws {
        let tree = try makeTree("prog")
        #expect(FileTransfer.totalBytes(of: [tree], cancel: CancelFlag()) == treeBytes)
        #expect(FileTransfer.totalBytes(of: [tree.appendingPathComponent("a.txt")], cancel: CancelFlag()) == 5)
        let stopped = CancelFlag()
        stopped.set()
        #expect(FileTransfer.totalBytes(of: [tree], cancel: stopped) == nil)

        // Cloned files report no bytes written, but the bar must fill all the same.
        for allowClone in [true, false] {
            let progress = TransferProgress()
            try FileTransfer.copy(
                from: tree, to: scratch.url("prog-\(allowClone)"), progress: progress, allowClone: allowClone)
            #expect(progress.snapshot.bytesDone == treeBytes)
        }
    }

    @Test func aMoveWithinAVolumeIsARename() throws {
        let tree = try makeTree("rename-src")
        let before = try inode(tree)
        let target = scratch.url("rename-dst")
        try FileTransfer.move(from: tree, to: target)
        #expect(!exists(tree))
        #expect(try inode(target) == before)

        // And it never lands on something that exists.
        let other = try scratch.makeFolder("rename-other")
        #expect(throws: (any Error).self) { try FileTransfer.move(from: target, to: other) }
        #expect(exists(target))
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    @Test func aMoveAcrossVolumesCopiesThenRemovesTheOriginal() throws {
        let tree = try makeTree("across-src")
        let expected = try describe(tree)
        let target = scratch.url("across-dst")

        // Stopped: the original is intact and nothing is left at the destination.
        let cancel = CancelFlag()
        cancel.set()
        let error = #expect(throws: (any Error).self) {
            try FileTransfer.move(from: tree, to: target, cancel: cancel, treatingAsAnotherVolume: true)
        }
        #expect(error.map(FileTransfer.isCancellation) == true)
        #expect(try describe(tree) == expected)
        #expect(!exists(target))

        let progress = TransferProgress()
        try FileTransfer.move(from: tree, to: target, progress: progress, treatingAsAnotherVolume: true)
        #expect(!exists(tree))
        #expect(try describe(target) == expected)
        #expect(progress.snapshot.bytesDone == treeBytes)
    }

    @Test func theSheetShowsABarOnceTheTotalIsKnown() {
        var snapshot = TransferProgress.Snapshot()
        #expect(TransferSession.status(snapshot).fraction == nil)
        #expect(TransferSession.status(snapshot).text.isEmpty)
        snapshot.bytesDone = 250
        #expect(TransferSession.status(snapshot).fraction == nil)
        #expect(!TransferSession.status(snapshot).text.isEmpty)
        snapshot.totalBytes = 1000
        #expect(TransferSession.status(snapshot).fraction == 0.25)
        snapshot.bytesDone = 5000  // the sources grew after they were measured
        #expect(TransferSession.status(snapshot).fraction == 1)
    }
}
