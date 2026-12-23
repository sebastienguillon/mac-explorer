import Darwin
import Foundation
import Synchronization

/// Live figures of a running copy or move: written by the worker, read by the progress sheet.
nonisolated final class TransferProgress: Sendable {
    nonisolated struct Snapshot: Sendable, Equatable {
        var bytesDone: Int64 = 0
        /// Nil until the sources have been measured.
        var totalBytes: Int64?
        var currentName = ""
    }

    private let state = Mutex(Snapshot())

    init() {}

    var snapshot: Snapshot { state.withLock { $0 } }

    func update(_ change: (inout Snapshot) -> Void) {
        state.withLock { change(&$0) }
    }
}

/// Which item sits at a path: its volume and its number on it. A name can pass from one item
/// to another; this cannot, so it is what gets checked before anything is removed or moved back.
nonisolated struct FileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    /// Nil when nothing is at `path`. A symbolic link is identified as itself, not its target.
    init?(path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
    }

    init?(_ url: URL) {
        self.init(path: url.path)
    }
}

/// Copies and moves through `copyfile(3)`, the system call `FileManager` and Finder copy with,
/// used directly for the two things `FileManager` does not offer: progress and stopping.
///
/// Nothing here overwrites: a destination that exists is an error. A copy that fails or is
/// stopped removes what it made, and only what it made.
///
/// Two things `FileManager` does around `copyfile` are done here too:
/// - On volumes that cannot keep extended attributes themselves (FAT, exFAT, some network
///   shares), macOS keeps them in a "._name" file next to each item. Those files are not copied
///   as files: the attributes they hold travel with the item they belong to. Copied as files
///   they would litter a Mac's disk, and collide with the ones macOS writes on another such
///   volume. (A "._name" file with no "name" beside it belongs to nothing and is copied.)
/// - A folder that is read-only or locked can still be filled while it is being copied.
nonisolated enum FileTransfer {
    /// The copy went through, but the original could not be removed afterwards.
    nonisolated struct SourceNotRemoved: LocalizedError {
        let underlying: any Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    /// The copy failed or was stopped, and what it had made so far could not be removed.
    nonisolated struct PartialCopyLeft: LocalizedError {
        let partial: URL
        let cause: any Error
        var errorDescription: String? { cause.localizedDescription }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if let left = error as? PartialCopyLeft { return isCancellation(left.cause) }
        return (error as? CocoaError)?.code == .userCancelled
    }

    /// Copies `source` to `destination`, a path where nothing exists yet. Symbolic links are
    /// copied as links. Files are cloned where the volume allows (APFS), so such copies are instant.
    ///
    /// The last three parameters are for tests: `allowClone` forces the byte-by-byte path,
    /// `checkingDestination` lets a test reach the guards that hold when a destination appears
    /// between the check and the copy, and `inspecting` is called at each step of the copy.
    static func copy(
        from source: URL, to destination: URL,
        progress: TransferProgress? = nil, cancel: CancelFlag? = nil,
        allowClone: Bool = true, checkingDestination: Bool = true,
        inspecting observer: ((_ what: Int32, _ stage: Int32) -> Void)? = nil
    ) throws {
        if cancel?.isSet == true { throw CocoaError(.userCancelled) }
        let sourcePath = source.path
        let destinationPath = destination.path
        var info = stat()
        guard lstat(sourcePath, &info) == 0 else { throw error(errno, path: sourcePath, reading: true) }
        if checkingDestination, lstat(destinationPath, &info) == 0 {
            throw error(EEXIST, path: destinationPath, reading: false)
        }

        guard let state = copyfile_state_alloc() else { throw error(ENOMEM, path: sourcePath, reading: true) }
        defer { copyfile_state_free(state) }
        let context = Context(destinationPath: destinationPath, progress: progress, cancel: cancel, observer: observer)
        context.skipsAttributeFiles = !volumeKeepsExtendedAttributes(atPath: sourcePath)
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(context).toOpaque())

        var flags =
            COPYFILE_ACL | COPYFILE_STAT | COPYFILE_XATTR | COPYFILE_DATA | COPYFILE_RECURSIVE | COPYFILE_EXCL
            | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST
        if allowClone { flags |= COPYFILE_CLONE }

        let result = withExtendedLifetime(context) {
            copyfile(sourcePath, destinationPath, state, copyfile_flags_t(flags))
        }
        let resultError = errno
        if result == 0 { return }

        let cause: any Error
        if context.cancelled {
            cause = CocoaError(.userCancelled)
        } else {
            let code = context.errorNumber != 0 ? context.errorNumber : (resultError != 0 ? resultError : EIO)
            cause = error(
                code, path: context.failedPath ?? sourcePath, reading: context.madeIdentity == nil && code != EEXIST)
        }
        // Remove what this copy made, and only that: the item at the destination must still be
        // the very one the copy created there, not something that has taken its name since.
        // (On FAT and exFAT a file's number changes as it gets its first bytes, so for a file
        // there, the name is all there is to go by. Folders keep their number everywhere.)
        if let made = context.madeIdentity, let found = FileIdentity(path: destinationPath),
            found == made || (isRegularFile(destinationPath) && !volumeGivesLastingNumbers(to: destination)),
            !removeOwnPartialCopy(at: destination)
        {
            throw PartialCopyLeft(partial: destination, cause: cause)
        }
        throw cause
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// False on FAT and exFAT, where an item's number can change when it is renamed or filled.
    private static func volumeGivesLastingNumbers(to item: URL) -> Bool {
        let volume = try? item.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsPersistentIDsKey])
        return volume?.volumeSupportsPersistentIDs != false
    }

    /// Moves `source` to `destination`, a path where nothing exists yet. On one volume this is
    /// an atomic rename. Across volumes it is a copy followed by removing the original, which is
    /// only touched once the copy is complete. (`treatingAsAnotherVolume` lets a test take that
    /// second path without a second volume.)
    static func move(
        from source: URL, to destination: URL,
        progress: TransferProgress? = nil, cancel: CancelFlag? = nil, treatingAsAnotherVolume: Bool = false
    ) throws {
        if cancel?.isSet == true { throw CocoaError(.userCancelled) }
        // A mounted volume is not a folder to move: taken for one, it would be copied whole
        // and then emptied.
        guard !isMountPoint(source) else {
            throw CocoaError(
                .fileWriteUnknown,
                userInfo: [
                    NSFilePathErrorKey: source.path,
                    NSLocalizedDescriptionKey: String(localized: "This is a volume, not a folder, so it can’t be moved or renamed here."),
                ])
        }
        if !treatingAsAnotherVolume, onSameVolume(source.deletingLastPathComponent(), destination.deletingLastPathComponent()) {
            try rename(source, to: destination)
            return
        }

        let original = FileIdentity(source)
        try copy(from: source, to: destination, progress: progress, cancel: cancel)
        do {
            // The original is removed only if it is still the item that was copied.
            guard let original, FileIdentity(source) == original else {
                throw error(ENOENT, path: source.path, reading: true)
            }
            try FileManager.default.removeItem(at: source)
        } catch {
            throw SourceNotRemoved(underlying: error)
        }
    }

    /// Renames within one volume without ever replacing anything.
    private static func rename(_ source: URL, to destination: URL) throws {
        // Atomic and exclusive where the volume can do it (APFS, HFS+): even an item that
        // appears at the destination at the last moment is not replaced.
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        if errno == EEXIST {
            // The one "existing" destination allowed is the item itself, when only the case
            // of its name changes.
            let sameFolder = source.deletingLastPathComponent().path == destination.deletingLastPathComponent().path
            let caseOnly = source.lastPathComponent.caseInsensitiveCompare(destination.lastPathComponent) == .orderedSame
            guard sameFolder, caseOnly, let item = FileIdentity(source), FileIdentity(destination) == item else {
                throw error(EEXIST, path: destination.path, reading: false)
            }
        }
        // Volumes that cannot rename exclusively (FAT, exFAT, network shares), a change of
        // case, and every other error: FileManager's move, which checks the destination first
        // and words its errors well.
        try FileManager.default.moveItem(at: source, to: destination)
    }

    /// True when both folders are on one volume.
    static func onSameVolume(_ folder: URL, _ other: URL) -> Bool {
        var folderInfo = stat()
        var otherInfo = stat()
        guard stat(folder.path, &folderInfo) == 0, stat(other.path, &otherInfo) == 0 else { return true }
        return folderInfo.st_dev == otherInfo.st_dev
    }

    /// True for a folder that is the root of a mounted volume: it is on another device than
    /// the folder that holds it.
    static func isMountPoint(_ url: URL) -> Bool {
        var info = stat()
        var parentInfo = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            stat(url.deletingLastPathComponent().path, &parentInfo) == 0
        else { return false }
        return info.st_dev != parentInfo.st_dev
    }

    /// True when the volume holding `path` stores extended attributes itself (APFS, HFS+).
    /// False where macOS has to keep them in "._name" files (FAT, exFAT, some network shares).
    static func volumeKeepsExtendedAttributes(atPath path: String) -> Bool {
        var volume = statfs()
        guard statfs(path, &volume) == 0 else { return true }
        let root = withUnsafePointer(to: &volume.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        var reply = VolumeCapabilitiesReply()
        guard getattrlist(root, &request, &reply, MemoryLayout<VolumeCapabilitiesReply>.size, 0) == 0 else { return true }
        let bit = UInt32(VOL_CAP_INT_EXTENDED_ATTR)
        // Index 1 of each set is VOL_CAPABILITIES_INTERFACES.
        return reply.capabilities.valid.1 & bit != 0 && reply.capabilities.capabilities.1 & bit != 0
    }

    /// What `getattrlist` returns for `ATTR_VOL_CAPABILITIES`: a length, then the capabilities.
    private nonisolated struct VolumeCapabilitiesReply {
        var length: UInt32 = 0
        var capabilities = vol_capabilities_attr_t()
    }

    /// The bytes a copy of `sources` has to write, for the progress bar. Nil if stopped.
    static func totalBytes(of sources: [URL], cancel: CancelFlag) -> Int64? {
        var total: Int64 = 0
        for source in sources {
            var info = stat()
            guard lstat(source.path, &info) == 0 else { continue }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFREG {
                total += Int64(info.st_size)
                continue
            }
            guard kind == S_IFDIR,
                let walker = FileManager.default.enumerator(
                    at: source, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [],
                    errorHandler: { _, _ in true })
            else { continue }
            for case let item as URL in walker {
                if cancel.isSet { return nil }
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
            }
        }
        return total
    }

    /// Removes a partial copy this code made. It is our own unfinished work, so whatever the
    /// copy carried over that would keep it from being removed is lifted first: folders
    /// copied read-only get their owner's access back, and locks are cleared.
    private static func removeOwnPartialCopy(at url: URL) -> Bool {
        if (try? FileManager.default.removeItem(at: url)) != nil { return true }
        makeRemovable(url.path)
        var info = stat()
        // Only a real folder is walked: a symbolic link would lead out of the copy.
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            let walker = FileManager.default.enumerator(atPath: url.path)
        {
            // A folder is listed before its contents are read, so it is opened up in time.
            for case let relative as String in walker { makeRemovable(url.path + "/" + relative) }
        }
        return (try? FileManager.default.removeItem(at: url)) != nil
    }

    private static func makeRemovable(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        if info.st_flags & locks != 0 { lchflags(path, info.st_flags & ~locks) }
        if info.st_mode & S_IFMT == S_IFDIR, info.st_mode & S_IRWXU != S_IRWXU {
            chmod(path, (info.st_mode & 0o7777) | S_IRWXU)
        }
    }

    // MARK: copyfile callback

    /// State shared with the callback. Only ever touched on the thread running `copyfile`.
    private nonisolated final class Context {
        let destinationPath: String
        let progress: TransferProgress?
        let cancel: CancelFlag?
        let observer: ((Int32, Int32) -> Void)?
        /// The source volume keeps extended attributes in "._name" files: leave those out.
        var skipsAttributeFiles = false
        var sawFirstObject = false
        /// The item this copy created at the destination, once it has. Nil means the copy has
        /// made nothing, so there is nothing of its own to clean up.
        var madeIdentity: FileIdentity?
        var cancelled = false
        var errorNumber: Int32 = 0
        var failedPath: String?
        var finishedBytes: Int64 = 0
        var currentFileSize: Int64 = 0
        /// Folders copied locked, unlocked while they are filled.
        var relockOnLeaving: Set<String> = []

        init(
            destinationPath: String, progress: TransferProgress?, cancel: CancelFlag?,
            observer: ((Int32, Int32) -> Void)?
        ) {
            self.destinationPath = destinationPath
            self.progress = progress
            self.cancel = cancel
            self.observer = observer
        }

        /// Notes the item now at the destination as this copy's own. Only called at points
        /// where the copy is known to have created it.
        func noteMade() {
            if madeIdentity == nil { madeIdentity = FileIdentity(path: destinationPath) }
        }
    }

    private static let callback: copyfile_callback_t = { what, stage, state, source, destination, raw in
        let failure = errno
        guard let raw else { return COPYFILE_CONTINUE }
        let context = Unmanaged<Context>.fromOpaque(raw).takeUnretainedValue()
        context.observer?(what, stage)

        let isObject = what == COPYFILE_RECURSE_FILE || what == COPYFILE_RECURSE_DIR
        let isObjectStart = isObject && stage == COPYFILE_START

        if stage == COPYFILE_ERR {
            if context.errorNumber == 0, !context.cancelled {
                context.errorNumber = failure != 0 ? failure : EIO
                context.failedPath = source.map { String(cString: $0) }
            }
            // Nothing is claimed here: after an error, what sits at the destination may be
            // something else that took the name while the copy was held up.
            return COPYFILE_QUIT
        }
        // Past an object's start, something of this copy's exists at the destination. This is
        // noted before Stop is looked at, so that a Stop at this very step still cleans up.
        if !isObjectStart { context.noteMade() }

        if context.cancel?.isSet == true {
            context.cancelled = true
            return COPYFILE_QUIT
        }

        if isObjectStart {
            if !context.sawFirstObject {
                context.sawFirstObject = true
                // Given a folder that already exists as its destination, copyfile copies INTO
                // it instead of failing. The first object's destination shows that, before
                // anything has been created.
                if let destination, String(cString: destination) != context.destinationPath {
                    context.sawFirstObject = false
                    context.errorNumber = EEXIST
                    context.failedPath = context.destinationPath
                    return COPYFILE_QUIT
                }
            } else if context.skipsAttributeFiles, what == COPYFILE_RECURSE_FILE, let source, isAttributeFile(source) {
                // Not the item asked for itself, only the ones met inside a folder, and only
                // those that belong to an item beside them.
                return COPYFILE_SKIP
            }
            if what == COPYFILE_RECURSE_FILE, let source {
                var info = stat()
                let isRegular = lstat(source, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
                context.currentFileSize = isRegular ? Int64(info.st_size) : 0
                if let progress = context.progress {
                    let name = (String(cString: source) as NSString).lastPathComponent
                    progress.update { $0.currentName = name }
                }
            }
            return COPYFILE_CONTINUE
        }

        if what == COPYFILE_RECURSE_DIR, stage == COPYFILE_FINISH, let destination {
            // The new folder has just been given the original's permissions. If those do not
            // let its owner fill it, nothing could be copied into it (and a partial copy could
            // not be removed). copyfile sets the original's permissions again when it leaves
            // the folder, at COPYFILE_RECURSE_DIR_CLEANUP.
            var info = stat()
            if lstat(destination, &info) == 0 {
                let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
                if info.st_flags & locks != 0 {
                    lchflags(destination, info.st_flags & ~locks)
                    context.relockOnLeaving.insert(String(cString: destination))
                }
                if info.st_mode & S_IRWXU != S_IRWXU {
                    chmod(destination, (info.st_mode & 0o7777) | S_IRWXU)
                }
            }
        } else if what == COPYFILE_RECURSE_DIR_CLEANUP, stage == COPYFILE_FINISH, let source, let destination,
            context.relockOnLeaving.remove(String(cString: destination)) != nil
        {
            // The folder is filled: it gets the original's lock back.
            var info = stat()
            if lstat(source, &info) == 0 { lchflags(destination, info.st_flags) }
        } else if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            let done = context.finishedBytes + Int64(copied)
            context.progress?.update { $0.bytesDone = done }
        } else if what == COPYFILE_RECURSE_FILE, stage == COPYFILE_FINISH {
            context.finishedBytes += context.currentFileSize
            context.currentFileSize = 0
            let done = context.finishedBytes
            context.progress?.update { $0.bytesDone = done }
        }
        return COPYFILE_CONTINUE
    }

    /// True for "._name" with an item called "name" beside it: the file macOS keeps that
    /// item's extended attributes in.
    private static func isAttributeFile(_ path: UnsafePointer<CChar>) -> Bool {
        let full = String(cString: path) as NSString
        let name = full.lastPathComponent
        guard name.hasPrefix("._"), name.count > 2 else { return false }
        let owner = (full.deletingLastPathComponent as NSString).appendingPathComponent(String(name.dropFirst(2)))
        var info = stat()
        return lstat(owner, &info) == 0
    }

    /// A Cocoa error where one says it better than the bare POSIX text, the POSIX error otherwise.
    private static func error(_ code: Int32, path: String, reading: Bool) -> any Error {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
        let cocoa: CocoaError.Code?
        switch code {
        case ENOSPC, EDQUOT: cocoa = .fileWriteOutOfSpace
        case EROFS: cocoa = .fileWriteVolumeReadOnly
        case EEXIST: cocoa = .fileWriteFileExists
        case ENOENT: cocoa = reading ? .fileReadNoSuchFile : .fileNoSuchFile
        case EACCES, EPERM: cocoa = reading ? .fileReadNoPermission : .fileWriteNoPermission
        case ENAMETOOLONG: cocoa = .fileWriteInvalidFileName
        default: cocoa = nil
        }
        guard let cocoa else { return posix }
        return CocoaError(cocoa, userInfo: [NSFilePathErrorKey: path, NSUnderlyingErrorKey: posix])
    }
}
