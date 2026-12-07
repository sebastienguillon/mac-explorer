import CoreServices
import Foundation
import Synchronization

// LateAttribute is declared in Model/ListColumn.swift (WP1).

/// The values read after the listing for one item. nil means the item has none (or it was not
/// asked for): "--" for Date Last Opened, a blank cell for Version and Comments.
nonisolated struct LateValues: Sendable, Equatable {
    var lastOpened: Date?
    var version: String?
    var comment: String?

    init(lastOpened: Date? = nil, version: String? = nil, comment: String? = nil) {
        self.lastOpened = lastOpened
        self.version = version
        self.comment = comment
    }
}

/// What the reader needs to know of a row: where it is, and whether it is a package (it may
/// have a version) or a symbolic link (nothing behind it is ever read).
nonisolated struct ItemRef: Sendable, Equatable {
    let path: String
    let isPackage: Bool
    let isSymbolicLink: Bool

    init(path: String, isPackage: Bool, isSymbolicLink: Bool) {
        self.path = path
        self.isPackage = isPackage
        self.isSymbolicLink = isSymbolicLink
    }

    init(_ entry: FileEntry) {
        self.init(path: entry.path, isPackage: entry.isPackage, isSymbolicLink: entry.isSymbolicLink)
    }
}

/// Reads Date Last Opened, Version and Comments. Off the main actor: the store runs it on a
/// background queue, and tests replace it with a spy.
nonisolated protocol ItemAttributeReading: Sendable {
    /// Blocking; never call it on the main actor or the cooperative pool. Every item passed in
    /// has an entry in the result (all nil when it has none of the values).
    func read(_ items: [ItemRef], wanted: Set<LateAttribute>) -> [String: LateValues]
}

/// Every path the reader touches and how, so tests can show that nothing behind a symbolic
/// link or inside a protected folder was read, and that nothing was read while the thread
/// could still download a cloud placeholder.
nonisolated final class AttributeReadTrace: Sendable {
    enum Access: Sendable, Equatable {
        /// Given to Spotlight (`MDItemsCreateWithURLs`), which would look through a link.
        case spotlight
        /// An extended attribute read with `XATTR_NOFOLLOW`.
        case attribute
        /// A file opened (`O_NOFOLLOW_ANY`).
        case file
    }

    private struct Record {
        let access: Access
        let path: String
        /// The thread had dataless files materialized on access (the system's default).
        let mayDownload: Bool
    }

    private let accesses = Mutex<[Record]>([])

    init() {}

    func record(_ access: Access, _ path: String) {
        let policy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        let record = Record(access: access, path: path, mayDownload: policy != IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        accesses.withLock { $0.append(record) }
    }

    /// Every path touched, whatever the access.
    var recorded: [String] { accesses.withLock { $0.map(\.path) } }

    func paths(_ access: Access) -> [String] { accesses.withLock { $0.filter { $0.access == access }.map(\.path) } }

    /// Paths touched while the thread would have downloaded a cloud placeholder.
    var pathsTouchedWhileDownloadsAllowed: [String] { accesses.withLock { $0.filter(\.mayDownload).map(\.path) } }
}

/// The real reader:
/// - Date Last Opened from Spotlight, but only for an item Spotlight indexes: for any other
///   item `MDItem` makes the date up from the modification date [measured]. Unindexed items and
///   symbolic links read the `com.apple.lastuseddate#PS` attribute instead, which is what
///   opening a document writes.
/// - Comments from the `com.apple.metadata:kMDItemFinderComment` attribute, which Finder writes
///   (Spotlight drops it on unindexed items).
/// - Version from a package's own Info.plist only: Spotlight's value is stale for apps that
///   update themselves, and on PDFs and fonts it is a file-format version [measured].
///
/// No read ever follows a symbolic link (D24): attributes are read with `XATTR_NOFOLLOW`, links
/// never go to Spotlight (which would look at what they point to), and Info.plist is opened
/// with `O_NOFOLLOW_ANY`, so a package whose `Contents` is a link gives no version.
///
/// No read ever downloads a cloud placeholder: the workers run under `WalkIOPolicy`, as the
/// walkers do. By default macOS fetches an evicted (dataless) file or folder from the cloud
/// when it is opened or looked into, so showing Version in iCloud Drive would otherwise
/// download the Info.plist of every package on screen. Under the policy that open fails, and
/// the package shows a blank Version.
nonisolated struct ItemAttributeReader: ItemAttributeReading {
    /// Items per Spotlight call: the best size measured (`columns/mxspike-cols-mdbulk`).
    static let chunkSize = 256
    /// Chunk groups run at once: more gave nothing on 10k items [measured].
    static let maximumWorkers = 4

    static let lastUsedDateAttribute = "com.apple.lastuseddate#PS"
    static let commentAttribute = "com.apple.metadata:kMDItemFinderComment"
    /// Present on every item Spotlight indexes and absent on the others. An attribute name,
    /// not a private call; if it ever disappears every item falls back to the xattr (R9).
    static let indexedMarker = "kMDItemInterestingDate_Ranking"

    let trace: AttributeReadTrace?

    init(trace: AttributeReadTrace? = nil) {
        self.trace = trace
    }

    func read(_ items: [ItemRef], wanted: Set<LateAttribute>) -> [String: LateValues] {
        guard !items.isEmpty, !wanted.isEmpty else {
            return Dictionary(items.map { ($0.path, LateValues()) }, uniquingKeysWith: { first, _ in first })
        }
        let chunks = stride(from: 0, to: items.count, by: Self.chunkSize).map {
            Array(items[$0..<min($0 + Self.chunkSize, items.count)])
        }
        let workers = min(Self.maximumWorkers, chunks.count)
        let results = Mutex<[String: LateValues]>([:])
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            // Set per thread and put back before returning: one worker runs on the caller's
            // thread, and GCD reuses the others.
            WalkIOPolicy.run {
                for index in stride(from: worker, to: chunks.count, by: workers) {
                    let values = readChunk(chunks[index], wanted: wanted)
                    results.withLock { $0.merge(values) { first, _ in first } }
                }
            }
        }
        return results.withLock { $0 }
    }

    /// One Spotlight call for the chunk's items that are not links, then the attributes and
    /// Info.plist files one by one.
    private func readChunk(_ items: [ItemRef], wanted: Set<LateAttribute>) -> [String: LateValues] {
        var spotlight: [String: SpotlightLastOpened] = [:]
        if wanted.contains(.lastOpened) {
            let candidates = items.filter { !$0.isSymbolicLink }
            spotlight = spotlightLastOpened(candidates.map(\.path))
        }
        var values: [String: LateValues] = [:]
        for item in items {
            var value = LateValues()
            if wanted.contains(.lastOpened) {
                switch spotlight[item.path] ?? .unindexed {
                case .indexed(let date): value.lastOpened = date
                case .unindexed: value.lastOpened = lastUsedDate(item.path)
                }
            }
            if wanted.contains(.comments) { value.comment = comment(item.path) }
            if wanted.contains(.version), item.isPackage, !item.isSymbolicLink { value.version = version(item.path) }
            values[item.path] = value
        }
        return values
    }

    // MARK: Spotlight

    /// What Spotlight says of one item's last-opened date.
    enum SpotlightLastOpened: Equatable {
        /// Spotlight indexes the item: its date (nil: never opened).
        case indexed(Date?)
        /// Spotlight does not index it (or there is no MDItem): its value would be made up.
        case unindexed
    }

    private func spotlightLastOpened(_ paths: [String]) -> [String: SpotlightLastOpened] {
        guard !paths.isEmpty else { return [:] }
        for path in paths { trace?.record(.spotlight, path) }
        let urls = paths.map { URL(fileURLWithPath: $0) } as CFArray
        let names = [kMDItemLastUsedDate as String, Self.indexedMarker] as CFArray
        guard let items = MDItemsCreateWithURLs(nil, urls), let results = MDItemsCopyAttributes(items, names)
        else { return [:] }
        let list = results as NSArray
        var answers: [String: SpotlightLastOpened] = [:]
        answers.reserveCapacity(paths.count)
        for (index, path) in paths.enumerated() where index < list.count {
            answers[path] = Self.parseSpotlightResult(list.object(at: index))
        }
        return answers
    }

    /// One item's result from `MDItemsCopyAttributes`, in either shape: the header promises an
    /// array of values per item (in the order asked: last used date, then the marker), and a
    /// dictionary keyed by attribute name was measured. `kCFNull` (no MDItem for that URL)
    /// counts as unindexed.
    ///
    /// Read through `NSDictionary`/`NSArray`, without bridging each result to a Swift collection
    /// (a copy per item, which a sort of a large folder pays thousands of times).
    static func parseSpotlightResult(_ result: Any?) -> SpotlightLastOpened {
        func present(_ value: Any?) -> Any? { value is NSNull ? nil : value }
        switch present(result) {
        case let dictionary as NSDictionary:
            guard present(dictionary.object(forKey: indexedMarker)) != nil else { return .unindexed }
            return .indexed(present(dictionary.object(forKey: kMDItemLastUsedDate as String)) as? Date)
        case let array as NSArray:
            guard array.count > 1, present(array.object(at: 1)) != nil else { return .unindexed }
            return .indexed(present(array.object(at: 0)) as? Date)
        default:
            return .unindexed
        }
    }

    // MARK: Extended attributes (never through a link)

    /// The date opening the item last wrote: 16 bytes, seconds then nanoseconds since 1970,
    /// little-endian. nil without the attribute (never opened by an app that records it).
    private func lastUsedDate(_ path: String) -> Date? {
        guard let data = extendedAttribute(Self.lastUsedDateAttribute, of: path, maximum: 16), data.count == 16
        else { return nil }
        return Self.lastUsedDate(from: data)
    }

    static func lastUsedDate(from data: Data) -> Date? {
        guard data.count == 16 else { return nil }
        let seconds = data.prefix(8).withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(as: Int64.self)) }
        let nanoseconds = data.suffix(8).withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(as: Int64.self)) }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1e9)
    }

    /// Finder's comment: a property-list string. An empty comment is none.
    private func comment(_ path: String) -> String? {
        guard let data = extendedAttribute(Self.commentAttribute, of: path, maximum: 64 * 1024),
            let text = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? String,
            !text.isEmpty
        else { return nil }
        return text
    }

    private func extendedAttribute(_ name: String, of path: String, maximum: Int) -> Data? {
        trace?.record(.attribute, path)
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0, size <= maximum else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard read > 0 else { return nil }
        return data.prefix(read)
    }

    // MARK: Version (packages only)

    /// `CFBundleShortVersionString` from `Contents/Info.plist`, else from a flat bundle's
    /// `Info.plist`. Each is opened with `O_NOFOLLOW_ANY`, so no link anywhere in the path is
    /// followed (the package's path is canonical, so a link can only be inside it). Not
    /// `CFBundleCopyInfoDictionaryForURL`, which follows a `Contents` link, and never
    /// `Bundle(url:)`, which stays cached for the life of the process [measured].
    private func version(_ package: String) -> String? {
        for relative in ["Contents/Info.plist", "Info.plist"] {
            guard let data = readFile(FolderPath.child(package, relative), maximum: 4 * 1024 * 1024) else { continue }
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
            let version = (plist as? [String: Any])?["CFBundleShortVersionString"] as? String
            return version.flatMap { $0.isEmpty ? nil : $0 }
        }
        return nil
    }

    /// A regular file's bytes. `O_NONBLOCK` and the type check keep a FIFO named Info.plist from
    /// blocking the reader.
    private func readFile(_ path: String, maximum: Int) -> Data? {
        trace?.record(.file, path)
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) <= maximum,
            let data = try? handle.read(upToCount: maximum + 1), data.count <= maximum
        else { return nil }
        return data
    }
}
