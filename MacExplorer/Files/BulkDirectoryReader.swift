import Darwin

/// Lists a directory with `getattrlistbulk(2)`: one syscall returns many entries with requested
/// attributes without a per-entry `stat`.
///
/// One reader per thread (owns its scratch buffer). Entries are valid only inside the callback.
nonisolated final class BulkDirectoryReader {
    nonisolated struct Entry {
        let name: String
        let error: UInt32
        let device: Int32
        let type: UInt32
        let flags: UInt32
        let fileID: UInt64
        let finderFlags: UInt16
        let mountStatus: UInt32
        /// Logical size of all forks (data + resource fork).
        let totalSize: Int64

        var isDirectory: Bool { type == UInt32(VDIR.rawValue) }
        var isSymbolicLink: Bool { type == UInt32(VLNK.rawValue) }
        var isMountPoint: Bool {
            mountStatus & UInt32(DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER) != 0
        }
    }

    static let hasBundleFlag: UInt16 = 0x2000

    private let bufferSize: Int
    private let buffer: UnsafeMutableRawPointer
    private var attributes = attrlist()

    init(finderInfo: Bool = false, fileSizes: Bool = false, bufferSize: Int = 128 * 1024) {
        self.bufferSize = bufferSize
        buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        var common =
            ATTR_CMN_RETURNED_ATTRS
            | UInt32(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_FILEID | ATTR_CMN_ERROR)
        if finderInfo { common |= UInt32(ATTR_CMN_FNDRINFO) }
        attributes.commonattr = common
        attributes.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS)
        // Request data and resource fork lengths separately so resource forks are always counted.
        attributes.fileattr = fileSizes ? UInt32(ATTR_FILE_DATALENGTH | ATTR_FILE_RSRCLENGTH) : 0
    }

    deinit {
        buffer.deallocate()
    }

    @discardableResult
    func forEachEntry(in fd: Int32, shouldContinue: () -> Bool = { true }, _ body: (Entry) -> Void) -> Int32 {
        while true {
            // Omit FSOPT_PACK_INVAL_ATTRS and parse strictly according to returned attribute_set_t
            // bitmasks and entry length bounds so short error entries never read out of bounds.
            let count = getattrlistbulk(fd, &attributes, buffer, bufferSize, 0)
            if count < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if count == 0 { return 0 }

            let bufferEnd = UnsafeRawPointer(buffer) + bufferSize
            var cursor = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                guard cursor + 4 <= bufferEnd else { return EIO }
                let length = Int(cursor.loadUnaligned(as: UInt32.self))
                guard length >= 4 + MemoryLayout<attribute_set_t>.size, cursor + length <= bufferEnd else {
                    return EIO
                }
                if let entry = parse(cursor, end: cursor + length) {
                    body(entry)
                }
                cursor += length
            }
            if !shouldContinue() { return ECANCELED }
        }
    }

    /// Parses one packed entry in kernel attribute bit order while respecting `returned` bitmasks
    /// and strict `[start, end)` bounds.
    private func parse(_ start: UnsafeRawPointer, end: UnsafeRawPointer) -> Entry? {
        var field = start + 4
        let returned = field.loadUnaligned(as: attribute_set_t.self)
        field += MemoryLayout<attribute_set_t>.size

        let common = returned.commonattr
        var error: UInt32 = 0
        var name = ""
        var device: Int32 = 0
        var type: UInt32 = UInt32(VNON.rawValue)
        var finderFlags: UInt16 = 0
        var flags: UInt32 = 0
        var fileID: UInt64 = 0

        // Per man 2 getattrlistbulk, ATTR_CMN_ERROR is placed immediately after ATTR_CMN_RETURNED_ATTRS.
        if common & UInt32(ATTR_CMN_ERROR) != 0 {
            guard field + 4 <= end else { return nil }
            error = field.loadUnaligned(as: UInt32.self)
            field += 4
        }
        if common & UInt32(ATTR_CMN_NAME) != 0 {
            guard field + MemoryLayout<attrreference_t>.size <= end else { return nil }
            let ref = field.loadUnaligned(as: attrreference_t.self)
            let offset = Int(ref.attr_dataoffset)
            let byteLength = Int(ref.attr_length)
            if offset >= 0, byteLength > 0, field + offset + byteLength <= end {
                let raw = UnsafeBufferPointer(
                    start: (field + offset).assumingMemoryBound(to: UInt8.self),
                    count: byteLength)
                let slice = raw.prefix { $0 != 0 }
                name = String(decoding: slice, as: UTF8.self)
            }
            field += MemoryLayout<attrreference_t>.size
        }
        if common & UInt32(ATTR_CMN_DEVID) != 0 {
            guard field + 4 <= end else { return nil }
            device = field.loadUnaligned(as: Int32.self)
            field += 4
        }
        if common & UInt32(ATTR_CMN_OBJTYPE) != 0 {
            guard field + 4 <= end else { return nil }
            type = field.loadUnaligned(as: UInt32.self)
            field += 4
        }
        if common & UInt32(ATTR_CMN_FNDRINFO) != 0 {
            guard field + 32 <= end else { return nil }
            finderFlags = UInt16(bigEndian: (field + 8).loadUnaligned(as: UInt16.self))
            field += 32
        }
        if common & UInt32(ATTR_CMN_FLAGS) != 0 {
            guard field + 4 <= end else { return nil }
            flags = field.loadUnaligned(as: UInt32.self)
            field += 4
        }
        if common & UInt32(ATTR_CMN_FILEID) != 0 {
            guard field + 8 <= end else { return nil }
            fileID = field.loadUnaligned(as: UInt64.self)
            field += 8
        }

        var mountStatus: UInt32 = 0
        if returned.dirattr & UInt32(ATTR_DIR_MOUNTSTATUS) != 0 {
            guard field + 4 <= end else { return nil }
            mountStatus = field.loadUnaligned(as: UInt32.self)
            field += 4
        }

        var totalSize: Int64 = 0
        if returned.fileattr & UInt32(ATTR_FILE_DATALENGTH) != 0 {
            guard field + 8 <= end else { return nil }
            let dataLen = max(0, field.loadUnaligned(as: Int64.self))
            totalSize = dataLen
            field += 8
        }
        if returned.fileattr & UInt32(ATTR_FILE_RSRCLENGTH) != 0 {
            guard field + 8 <= end else { return nil }
            let rsrcLen = max(0, field.loadUnaligned(as: Int64.self))
            let (sum, overflow) = totalSize.addingReportingOverflow(rsrcLen)
            totalSize = overflow ? Int64.max : sum
            field += 8
        }

        return Entry(
            name: name, error: error, device: device, type: type, flags: flags, fileID: fileID,
            finderFlags: finderFlags, mountStatus: mountStatus, totalSize: totalSize)
    }
}

/// Sets per-thread I/O policies so background directory walks never materialize cloud placeholders
/// (`SF_DATALESS`) or trigger automounter mounts.
nonisolated enum WalkIOPolicy {
    static func run<Result>(_ body: () throws -> Result) rethrows -> Result {
        let materialize = ThreadPolicy.set(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, to: IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let triggers = ThreadPolicy.set(IOPOL_TYPE_VFS_TRIGGER_RESOLVE, to: IOPOL_VFS_TRIGGER_RESOLVE_OFF)
        defer {
            triggers?.restore()
            materialize?.restore()
        }
        return try body()
    }

    private struct ThreadPolicy {
        let type: Int32
        let previous: Int32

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
