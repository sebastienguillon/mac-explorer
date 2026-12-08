import Darwin

#if DEBUG
    import Synchronization
#endif

/// Lists a directory with `getattrlistbulk(2)`: one system call returns many entries with the
/// attributes asked for, without a `stat` per entry. Used by Apply to Subfolders' scan, and
/// meant for the folder-size walker too.
///
/// One reader per thread: it owns the buffer the entries are read into. Entries are valid only
/// inside the callback (the name points into the buffer).
nonisolated final class BulkDirectoryReader {
    /// One entry of a listing, as packed by the kernel.
    nonisolated struct Entry {
        /// The name on disk, NUL-terminated, inside the reader's buffer.
        let namePointer: UnsafePointer<CChar>
        /// `ATTR_CMN_ERROR`: non-zero when the kernel could not read this entry's attributes.
        let error: UInt32
        let device: Int32
        /// `fsobj_type_t` (`VDIR`, `VREG`, `VLNK`…).
        let type: UInt32
        /// `st_flags` (`UF_HIDDEN`, `SF_DATALESS`, `SF_FIRMLINK`…).
        let flags: UInt32
        let fileID: UInt64
        /// The Finder flags of the item's Finder info (0 unless asked for).
        let finderFlags: UInt16
        /// Directories only: `DIR_MNTSTATUS_MNTPOINT`, `DIR_MNTSTATUS_TRIGGER`.
        let mountStatus: UInt32
        /// Non-directories only, when sizes were asked for.
        let linkCount: UInt32
        /// The logical size of all the item's forks: data plus resource fork (a link's own
        /// length; a compressed file's uncompressed length).
        let totalSize: Int64

        var name: String { String(cString: namePointer) }
        var isDirectory: Bool { type == UInt32(VDIR.rawValue) }
        var isSymbolicLink: Bool { type == UInt32(VLNK.rawValue) }
        /// Another volume (a mount point) or an automounter trigger.
        var isMountPoint: Bool {
            mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER) != 0
        }
    }

    /// The Finder flag of a package folder (`kHasBundle`).
    static let hasBundleFlag: UInt16 = 0x2000

    private let finderInfo: Bool
    private let fileSizes: Bool
    private let bufferSize: Int
    private let buffer: UnsafeMutableRawPointer
    private var attributes = attrlist()

    /// `finderInfo` adds each item's Finder flags (`ATTR_CMN_FNDRINFO`); `fileSizes` adds the
    /// link count and logical size of non-directories.
    init(finderInfo: Bool = false, fileSizes: Bool = false, bufferSize: Int = 128 * 1024) {
        self.finderInfo = finderInfo
        self.fileSizes = fileSizes
        self.bufferSize = bufferSize
        buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var common =
            ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS)
            | UInt32(ATTR_CMN_FILEID | ATTR_CMN_ERROR)
        if finderInfo { common |= UInt32(ATTR_CMN_FNDRINFO) }
        attributes.commonattr = common
        attributes.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS)
        // The two fork lengths rather than ATTR_FILE_TOTALSIZE: asked for along with
        // ATTR_CMN_OBJTYPE, the total leaves the resource fork out (1,000 instead of 6,000 for a
        // 1,000-byte file with a 5,000-byte resource fork) while RSRCLENGTH is right; a
        // compressed file's data length is its uncompressed size, its hidden fork 0 (measured
        // on macOS 27.2; `SizeWalkerTests` checks both).
        attributes.fileattr = fileSizes ? UInt32(ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH | ATTR_FILE_RSRCLENGTH) : 0
    }

    deinit {
        buffer.deallocate()
    }

    /// Lists the directory open at `fd`, calling `body` for each entry. After every system call
    /// (each fills the buffer once), `shouldContinue` is asked, so a cancel is seen even inside
    /// one huge directory. Returns 0, or the `errno` that ended the listing early.
    @discardableResult
    func forEachEntry(in fd: Int32, shouldContinue: () -> Bool = { true }, _ body: (Entry) -> Void) -> Int32 {
        #if DEBUG
            let end = Self.listingEnd(of: fd)
            var given = 0
        #endif
        while true {
            let count = getattrlistbulk(fd, &attributes, buffer, bufferSize, UInt64(FSOPT_PACK_INVAL_ATTRS))
            if count < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if count == 0 {
                #if DEBUG
                    if let end, given >= end.after { return end.error }
                #endif
                return 0
            }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                #if DEBUG
                    if let end, given >= end.after { return end.error }
                    given += 1
                #endif
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                body(parse(entry))
                entry += length
            }
            if !shouldContinue() { return ECANCELED }
        }
    }

    #if DEBUG
        /// Tests: the directory with this device and inode is listed as a volume that fails part
        /// way through it lists it: its first `after` entries are given, then the listing ends
        /// with `error`. By directory and behind a lock: tests run side by side, and other
        /// readers list other directories meanwhile.
        nonisolated static let listingEndsForTesting = Mutex<[ListedDirectory: (after: Int, error: Int32)]>([:])

        nonisolated struct ListedDirectory: Hashable, Sendable {
            let device: Int32
            let inode: UInt64
        }

        private static func listingEnd(of fd: Int32) -> (after: Int, error: Int32)? {
            guard listingEndsForTesting.withLock({ !$0.isEmpty }) else { return nil }
            var info = stat()
            guard fstat(fd, &info) == 0 else { return nil }
            return listingEndsForTesting.withLock { $0[ListedDirectory(device: info.st_dev, inode: UInt64(info.st_ino))] }
        }
    #endif

    /// The layout (measured): length, the returned-attributes set, ATTR_CMN_ERROR right after
    /// it, then the common attributes in bit order (NAME, DEVID, OBJTYPE, FNDRINFO, FLAGS,
    /// FILEID). Then MOUNTSTATUS for directories only, and LINKCOUNT, DATALENGTH and RSRCLENGTH
    /// for the other types only, even with FSOPT_PACK_INVAL_ATTRS: the type decides what follows
    /// FILEID.
    private func parse(_ start: UnsafeRawPointer) -> Entry {
        var field = start + 4 + MemoryLayout<attribute_set_t>.size
        let error = field.loadUnaligned(as: UInt32.self)
        field += 4
        let nameReference = field.loadUnaligned(as: attrreference_t.self)
        let namePointer = (field + Int(nameReference.attr_dataoffset)).assumingMemoryBound(to: CChar.self)
        field += MemoryLayout<attrreference_t>.size
        let device = field.loadUnaligned(as: Int32.self)
        field += 4
        let type = field.loadUnaligned(as: UInt32.self)
        field += 4
        var finderFlags: UInt16 = 0
        if finderInfo {
            // FileInfo / FolderInfo: the Finder flags are big-endian, at byte 8 of 32.
            finderFlags = UInt16(bigEndian: (field + 8).loadUnaligned(as: UInt16.self))
            field += 32
        }
        let flags = field.loadUnaligned(as: UInt32.self)
        field += 4
        let fileID = field.loadUnaligned(as: UInt64.self)
        field += 8
        var mountStatus: UInt32 = 0
        var linkCount: UInt32 = 1
        var totalSize: Int64 = 0
        if type == UInt32(VDIR.rawValue) {
            mountStatus = field.loadUnaligned(as: UInt32.self)
        } else if fileSizes {
            linkCount = field.loadUnaligned(as: UInt32.self)
            totalSize = (field + 4).loadUnaligned(as: Int64.self) + (field + 12).loadUnaligned(as: Int64.self)
        }
        return Entry(
            namePointer: namePointer, error: error, device: device, type: type, flags: flags, fileID: fileID,
            finderFlags: finderFlags, mountStatus: mountStatus, linkCount: linkCount, totalSize: totalSize)
    }
}

/// The thread I/O policies a walk of the file system runs under (Apply to Subfolders' scan,
/// the folder-size walker), so that nothing it does makes macOS download or mount anything.
/// The reader of Date Last Opened, Version and Comments runs under them too: it opens files
/// inside packages, which may be evicted to the cloud.
///
/// The walkers already skip cloud placeholders (`SF_DATALESS`) and automounter triggers
/// (`DIR_MNTSTATUS_TRIGGER`) before opening them; these policies are the safety net for what
/// slips past a check (a folder evicted to the cloud between its listing and its opening).
/// They are set per thread and the previous values are put back before returning: GCD reuses
/// its threads, and the next work item there must not inherit them.
nonisolated enum WalkIOPolicy {
    /// Runs `body` with dataless files and folders never materialized on this thread, and with
    /// automounter triggers never resolved where the system lets a thread ask for it.
    static func run<Result>(_ body: () throws -> Result) rethrows -> Result {
        let materialize = ThreadPolicy.set(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, to: IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        // macOS 27.2 refuses this one at thread scope (EINVAL from both calls) [measured:
        // `wp3-fix-spike/iopol`], and process scope would stop the user's own navigation from
        // mounting a share. Asked anyway, for a system that accepts it; until then the trigger
        // check before every open is the guard.
        let triggers = ThreadPolicy.set(IOPOL_TYPE_VFS_TRIGGER_RESOLVE, to: IOPOL_VFS_TRIGGER_RESOLVE_OFF)
        defer {
            triggers?.restore()
            materialize?.restore()
        }
        return try body()
    }

    /// The value one policy had on this thread before it was changed.
    private struct ThreadPolicy {
        let type: Int32
        let previous: Int32

        /// Nil when the policy cannot be read or set at thread scope (nothing to put back).
        static func set(_ type: Int32, to value: Int32) -> ThreadPolicy? {
            let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
            guard previous >= 0, setiopolicy_np(type, IOPOL_SCOPE_THREAD, value) == 0 else { return nil }
            return ThreadPolicy(type: type, previous: previous)
        }

        func restore() {
            setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous)
        }
    }
}
