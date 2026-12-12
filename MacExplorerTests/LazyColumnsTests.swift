import AppKit
import Foundation
import Synchronization
import Testing

@testable import MacExplorer

// MARK: - Helpers

/// A reader that records the paths it is given and answers from a function, optionally held
/// until the test lets it go. Stands in for `ItemAttributeReader` wherever a test needs to know
/// what was read, or to keep a read in flight.
nonisolated final class SpyAttributeReader: ItemAttributeReading {
    private let calls = Mutex<[[String]]>([])
    private let isOpen: Mutex<Bool>
    private let answer: @Sendable (String) -> LateValues

    init(held: Bool = false, answer: @escaping @Sendable (String) -> LateValues = { _ in LateValues() }) {
        isOpen = Mutex(!held)
        self.answer = answer
    }

    func read(_ items: [ItemRef], wanted: Set<LateAttribute>) -> [String: LateValues] {
        calls.withLock { $0.append(items.map(\.path)) }
        while !isOpen.withLock({ $0 }) { usleep(1000) }
        var result: [String: LateValues] = [:]
        for item in items {
            let full = answer(item.path)
            result[item.path] = LateValues(
                lastOpened: wanted.contains(.lastOpened) ? full.lastOpened : nil,
                version: wanted.contains(.version) ? full.version : nil,
                comment: wanted.contains(.comments) ? full.comment : nil)
        }
        return result
    }

    /// Lets held reads (and every later one) go.
    func release() { isOpen.withLock { $0 = true } }

    var paths: [String] { calls.withLock { $0.flatMap { $0 } } }
    var callCount: Int { calls.withLock { $0.count } }
}

/// The real path of a scratch folder (/var is a link to /private/var): the reader opens files
/// with `O_NOFOLLOW_ANY`, which refuses a link in any component, as the app's canonical paths
/// never have.
private func canonical(_ url: URL) -> String {
    guard let resolved = realpath(url.path, nil) else { return url.path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func setAttribute(_ name: String, _ data: Data, on path: String) throws {
    let result = data.withUnsafeBytes { setxattr(path, name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
    try #require(result == 0, "setxattr \(name) failed: \(errno)")
}

/// Finder's comment attribute: a binary property-list string.
private func setComment(_ text: String, on path: String) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: text, format: .binary, options: 0)
    try setAttribute(ItemAttributeReader.commentAttribute, data, on: path)
}

/// What opening a document writes: seconds and nanoseconds since 1970, little-endian.
private func setLastUsed(_ date: Date, on path: String) throws {
    var seconds = Int64(date.timeIntervalSince1970.rounded(.down)).littleEndian
    var nanoseconds = Int64(((date.timeIntervalSince1970 - date.timeIntervalSince1970.rounded(.down)) * 1e9).rounded())
        .littleEndian
    var data = Data(bytes: &seconds, count: 8)
    data.append(Data(bytes: &nanoseconds, count: 8))
    try setAttribute(ItemAttributeReader.lastUsedDateAttribute, data, on: path)
}

private func writeInfoPlist(_ version: String, at path: String) throws {
    let data = try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleShortVersionString": version, "CFBundleIdentifier": "test.x"], format: .xml,
        options: 0)
    try data.write(to: URL(fileURLWithPath: path))
}

/// 2023-11-14 10:00 UTC, the date S8 writes.
nonisolated private let november14 = Date(timeIntervalSince1970: 1_699_956_000)

// MARK: - The reader

/// Date Last Opened, Version and Comments as the reader finds them, on scratch files Spotlight
/// does not index (the temporary folder), so every date comes from the attribute.
@Suite("Lazy columns: the reader")
struct ItemAttributeReaderTests {
    let scratch: Scratch
    let root: String

    init() throws {
        scratch = try Scratch()
        root = canonical(scratch.root)
    }

    private func file(_ name: String) -> String {
        FileManager.default.createFile(atPath: root + "/" + name, contents: Data("x".utf8))
        return root + "/" + name
    }

    /// The reader is used off the main actor, on a background queue; this only compiles if it
    /// is nonisolated.
    private nonisolated enum Background {
        @concurrent
        static func read(_ items: [ItemRef], _ wanted: Set<LateAttribute>, trace: AttributeReadTrace? = nil) async
            -> [String: LateValues]
        {
            ItemAttributeReader(trace: trace).read(items, wanted: wanted)
        }

        /// The read, with the calling thread's dataless-file policy just before and after it
        /// (one of the reader's workers runs on the calling thread).
        @concurrent
        static func readReportingPolicy(_ items: [ItemRef], _ wanted: Set<LateAttribute>, trace: AttributeReadTrace)
            async -> (values: [String: LateValues], before: Int32, after: Int32)
        {
            let before = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            let values = ItemAttributeReader(trace: trace).read(items, wanted: wanted)
            let after = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            return (values, before, after)
        }
    }

    private static func ref(_ path: String, package: Bool = false, link: Bool = false) -> ItemRef {
        ItemRef(path: path, isPackage: package, isSymbolicLink: link)
    }

    @Test func lastOpenedFromXattrWhenUnindexed() async throws {
        let opened = file("a.txt")
        let never = file("b.txt")
        // An old modification date: an unindexed item's made-up Spotlight date would be this.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: never)
        try setLastUsed(november14, on: opened)

        let values = await Background.read([Self.ref(opened), Self.ref(never)], [.lastOpened])
        #expect(values[opened]?.lastOpened == november14)
        // No attribute: no date, not the modification date.
        #expect(values.keys.contains(never))
        #expect(values[never]?.lastOpened == nil)
        // What was not asked for is not read.
        #expect(values[opened]?.comment == nil && values[opened]?.version == nil)
    }

    @Test func lastUsedDateDecodesSecondsAndNanoseconds() {
        var data = Data()
        var seconds = Int64(1_709_281_800).littleEndian
        var nanoseconds = Int64(500_000_000).littleEndian
        data.append(Data(bytes: &seconds, count: 8))
        data.append(Data(bytes: &nanoseconds, count: 8))
        #expect(ItemAttributeReader.lastUsedDate(from: data) == Date(timeIntervalSince1970: 1_709_281_800.5))
        #expect(ItemAttributeReader.lastUsedDate(from: data.prefix(8)) == nil)
    }

    @Test func commentFromXattr() async throws {
        let commented = file("c.txt")
        let empty = file("e.txt")
        let none = file("n.txt")
        try setComment("Une remarque", on: commented)
        try setComment("", on: empty)
        let values = await Background.read([Self.ref(commented), Self.ref(empty), Self.ref(none)], [.comments])
        #expect(values[commented]?.comment == "Une remarque")
        #expect(values[empty]?.comment == nil)
        #expect(values[none]?.comment == nil)
    }

    @Test func versionFromPackageInfoPlistOnly() async throws {
        let app = root + "/x.app"
        try FileManager.default.createDirectory(atPath: app + "/Contents", withIntermediateDirectories: true)
        try writeInfoPlist("1.2.3", at: app + "/Contents/Info.plist")
        let flat = root + "/y.bundle"
        try FileManager.default.createDirectory(atPath: flat, withIntermediateDirectories: true)
        try writeInfoPlist("2.0", at: flat + "/Info.plist")
        let bare = root + "/z.app"
        try FileManager.default.createDirectory(atPath: bare + "/Contents", withIntermediateDirectories: true)
        // A PDF next to an Info.plist, and a plain folder holding one: neither is a package.
        let pdf = file("doc.pdf")
        let folder = root + "/plain"
        try FileManager.default.createDirectory(atPath: folder + "/Contents", withIntermediateDirectories: true)
        try writeInfoPlist("3.0", at: folder + "/Contents/Info.plist")

        let values = await Background.read(
            [
                Self.ref(app, package: true), Self.ref(flat, package: true), Self.ref(bare, package: true),
                Self.ref(pdf), Self.ref(folder),
            ], [.version])
        #expect(values[app]?.version == "1.2.3")
        #expect(values[flat]?.version == "2.0")
        #expect(values[bare]?.version == nil)
        #expect(values[pdf]?.version == nil)
        #expect(values[folder]?.version == nil)
    }

    @Test func versionNeverFollowsLinks() async throws {
        // A link in the scratch folder to an app in the fake home's Downloads (protected).
        let home = root + "/home"
        let target = home + "/Downloads/x.app"
        try FileManager.default.createDirectory(atPath: target + "/Contents", withIntermediateDirectories: true)
        try writeInfoPlist("9.9", at: target + "/Contents/Info.plist")
        let link = root + "/vl.app"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        // A package whose Contents is a link to a folder with a version.
        let elsewhere = root + "/elsewhere/Contents"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try writeInfoPlist("8.8", at: elsewhere + "/Info.plist")
        let package = root + "/cl.app"
        try FileManager.default.createDirectory(atPath: package, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: package + "/Contents", withDestinationPath: elsewhere)

        let trace = AttributeReadTrace()
        // The link is passed as a package on purpose: being a link wins.
        let values = await Background.read(
            [Self.ref(link, package: true, link: true), Self.ref(package, package: true)],
            [.version, .lastOpened, .comments], trace: trace)
        #expect(values[link] == LateValues())
        #expect(values[package]?.version == nil)
        #expect(!trace.recorded.isEmpty)
        #expect(!trace.recorded.contains { FolderPath.isAtOrInside($0, home + "/Downloads") })
        #expect(!trace.recorded.contains { FolderPath.isAtOrInside($0, root + "/elsewhere") })
        // The link's own attributes only: never given to Spotlight (which looks through links),
        // and nothing opened inside it.
        #expect(trace.paths(.attribute).contains(link))
        #expect(!trace.paths(.spotlight).contains(link))
        #expect(trace.paths(.spotlight).contains(package))
        #expect(trace.recorded.filter { FolderPath.isAtOrInside($0, link) }.allSatisfy { $0 == link })
        // The package's Info.plist was tried, and refused because Contents is a link.
        #expect(trace.paths(.file).contains(package + "/Contents/Info.plist"))

        // Through the store too, with the fake home's table: nothing under Downloads.
        let store = ItemAttributeStore(
            reader: ItemAttributeReader(trace: trace), locations: ProtectedLocations(home: home))
        let entries = try await FolderLoader.load(URL(fileURLWithPath: root, isDirectory: true))
        await store.load(entries, wanted: [.version, .lastOpened, .comments], context: root, qos: .userInitiated)
        let linkEntry = try #require(entries.first { $0.name == "vl.app" })
        #expect(linkEntry.isSymbolicLink)
        #expect(store.cell(linkEntry, .version, formatDate: { "\($0)" }) == .missing)
        #expect(!trace.recorded.contains { FolderPath.isAtOrInside($0, home + "/Downloads") })
    }

    @Test func resultShapesBothAccepted() {
        typealias Reader = ItemAttributeReader
        let used = Date(timeIntervalSince1970: 1_700_000_000)
        let ranking = Date(timeIntervalSince1970: 1_690_000_000)
        let usedKey = kMDItemLastUsedDate as String
        let marker = Reader.indexedMarker
        // A dictionary per item, keyed by attribute name (what macOS 27.2 returns).
        #expect(Reader.parseSpotlightResult([usedKey: used, marker: ranking] as NSDictionary) == .indexed(used))
        #expect(Reader.parseSpotlightResult([marker: ranking] as NSDictionary) == .indexed(nil))
        // Without the marker the date is made up from the modification date: unindexed.
        #expect(Reader.parseSpotlightResult([usedKey: used] as NSDictionary) == .unindexed)
        // An array per item, in the order asked (what the header documents).
        #expect(Reader.parseSpotlightResult([used, ranking] as NSArray) == .indexed(used))
        #expect(Reader.parseSpotlightResult([NSNull(), ranking] as NSArray) == .indexed(nil))
        #expect(Reader.parseSpotlightResult([used, NSNull()] as NSArray) == .unindexed)
        #expect(Reader.parseSpotlightResult([used] as NSArray) == .unindexed)
        // kCFNull: no MDItem for that URL, so the attribute is read instead.
        #expect(Reader.parseSpotlightResult(kCFNull) == .unindexed)
        #expect(Reader.parseSpotlightResult(NSNull()) == .unindexed)
        #expect(Reader.parseSpotlightResult(nil) == .unindexed)
    }

    @Test func manyItemsAreReadInChunksAndAllAnswered() async throws {
        // More than one chunk per worker: every item comes back, the dated one with its date.
        let folder = root + "/many"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var refs: [ItemRef] = []
        for index in 0..<(ItemAttributeReader.chunkSize * 5 + 3) {
            let path = folder + "/f\(index).txt"
            FileManager.default.createFile(atPath: path, contents: nil)
            refs.append(Self.ref(path))
        }
        try setLastUsed(november14, on: folder + "/f700.txt")
        let values = await Background.read(refs, [.lastOpened, .comments])
        #expect(values.count == refs.count)
        #expect(values.values.filter { $0.lastOpened != nil }.count == 1)
        #expect(values[folder + "/f700.txt"]?.lastOpened == november14)
    }

    /// No read can download a cloud placeholder: by default macOS fetches an evicted package's
    /// Info.plist from the cloud when it is opened. Every access (Info.plist opens included)
    /// runs with dataless files never materialized on its thread, and the calling thread gets
    /// its own policy back. The scratch area has no file provider to evict anything, so the
    /// policy in force at each access is what is checked.
    @Test func readsNeverDownloadCloudPlaceholders() async throws {
        let app = root + "/x.app"
        try FileManager.default.createDirectory(atPath: app + "/Contents", withIntermediateDirectories: true)
        try writeInfoPlist("1.2.3", at: app + "/Contents/Info.plist")
        let flat = root + "/y.bundle"
        try FileManager.default.createDirectory(atPath: flat, withIntermediateDirectories: true)
        try writeInfoPlist("2.0", at: flat + "/Info.plist")
        var refs = [Self.ref(app, package: true), Self.ref(flat, package: true)]
        // Several chunks, so every worker runs, each on its own thread.
        let folder = root + "/many"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for index in 0..<(ItemAttributeReader.chunkSize * ItemAttributeReader.maximumWorkers + 1) {
            let path = folder + "/f\(index).txt"
            FileManager.default.createFile(atPath: path, contents: nil)
            refs.append(Self.ref(path))
        }

        let trace = AttributeReadTrace()
        let result = await Background.readReportingPolicy(refs, [.version, .lastOpened, .comments], trace: trace)
        #expect(result.values[app]?.version == "1.2.3")
        #expect(result.values[flat]?.version == "2.0")
        #expect(trace.paths(.file).contains(app + "/Contents/Info.plist"))
        #expect(trace.paths(.file).contains(flat + "/Info.plist"))
        #expect(trace.paths(.attribute).count >= refs.count)
        // The threads started out able to download (the system's default), so this is the
        // reader's doing.
        #expect(result.before >= 0 && result.before != IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        #expect(trace.pathsTouchedWhileDownloadsAllowed.isEmpty)
        #expect(result.after == result.before)
    }
}

// MARK: - The store

/// The cache, the privacy skip and the per-area busy count.
@Suite("Lazy columns: the store", .serialized)
struct ItemAttributeStoreTests {
    let scratch: Scratch
    let root: String

    init() throws {
        scratch = try Scratch()
        root = canonical(scratch.root)
    }

    private func listing(_ path: String) async throws -> [FileEntry] {
        try await FolderLoader.load(URL(fileURLWithPath: path, isDirectory: true))
    }

    @Test func protectedRowIsNeverRead() async throws {
        let home = root + "/home"
        for folder in ["Documents", "Desktop", "dev", "Library/Containers/c", "Library/Caches", "Library/Fonts"] {
            try FileManager.default.createDirectory(atPath: home + "/" + folder, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: home + "/Documents/d.txt", contents: nil)
        FileManager.default.createFile(atPath: home + "/notes.txt", contents: nil)
        let spy = SpyAttributeReader { _ in LateValues(lastOpened: november14, version: nil, comment: "read") }
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: home))
        let all: Set<LateAttribute> = [.lastOpened, .version, .comments]

        // The home window: Documents, Desktop and Library are protected rows, never read.
        let homeRows = try await listing(home)
        await store.load(homeRows, wanted: all, context: home, qos: .userInitiated)
        for name in ["Documents", "Desktop", "Library"] {
            #expect(!spy.paths.contains(home + "/" + name), "\(name) was read")
            let entry = try #require(homeRows.first { $0.name == name })
            #expect(store.cell(entry, .lastOpened, formatDate: { "\($0)" }) == .missing)
            #expect(store.cell(entry, .comments, formatDate: { "\($0)" }) == .missing)
        }
        #expect(spy.paths.contains(home + "/dev"))
        #expect(spy.paths.contains(home + "/notes.txt"))

        // Library's window: Containers and Caches are protected app-data rows, Fonts is not.
        let libraryRows = try await listing(home + "/Library")
        await store.load(libraryRows, wanted: all, context: home + "/Library", qos: .userInitiated)
        #expect(!spy.paths.contains(home + "/Library/Containers"))
        #expect(!spy.paths.contains(home + "/Library/Caches"))
        #expect(spy.paths.contains(home + "/Library/Fonts"))
        // Inside Containers, each container is a protected row of its own.
        let containerRows = try await listing(home + "/Library/Containers")
        await store.load(containerRows, wanted: all, context: home + "/Library/Containers", qos: .userInitiated)
        #expect(!spy.paths.contains(home + "/Library/Containers/c"))

        // Inside Documents (the user opened it), its items are read.
        let documentRows = try await listing(home + "/Documents")
        await store.load(documentRows, wanted: all, context: home + "/Documents", qos: .userInitiated)
        #expect(spy.paths.contains(home + "/Documents/d.txt"))

        // A file area showing the home, sorted by Date Last Opened (every row is read): still
        // never Documents.
        let area = FileAreaViewController()
        area.attributes = store
        store.removeAll()
        var sorted = FolderViewSettings.defaults
        sorted.sortKey = .dateLastOpened
        sorted.sortAscending = false
        let before = spy.paths.count
        area.show(folder: try #require(FolderIdentity.resolve(URL(fileURLWithPath: home))), settings: sorted, selecting: [])
        try await waitUntilIdle(area)
        let readByTheArea = spy.paths.dropFirst(before)
        #expect(readByTheArea.contains(home + "/dev"))
        #expect(!readByTheArea.contains(home + "/Documents"))
        #expect(!readByTheArea.contains(home + "/Desktop"))
        #expect(!readByTheArea.contains(home + "/Library"))
    }

    @Test func cachedValuesFollowTheItemAndExpire() async throws {
        final class Clock { var now = Date(timeIntervalSince1970: 2_000_000_000) }
        let clock = Clock()
        let spy = SpyAttributeReader { path in LateValues(comment: (path as NSString).lastPathComponent) }
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: root + "/home"), now: { clock.now })
        let path = root + "/a.txt"
        FileManager.default.createFile(atPath: path, contents: nil)
        var entries = try await listing(root)
        let entry = try #require(entries.first)

        #expect(store.cached(entry, .comments) == nil)
        #expect(store.cell(entry, .comments, formatDate: { "\($0)" }) == .loading)
        await store.load(entries, wanted: [.comments], context: root, qos: .userInitiated)
        #expect(spy.callCount == 1)
        #expect(store.cached(entry, .comments)?.comment == "a.txt")
        #expect(store.cell(entry, .comments, formatDate: { "\($0)" }) == .value("a.txt"))
        // Another attribute was not read.
        #expect(store.cached(entry, .lastOpened) == nil)

        // Known values are not read again.
        await store.load(entries, wanted: [.comments], context: root, qos: .userInitiated)
        #expect(spy.callCount == 1)

        // An attribute change (a new comment) changes the inode change time: read again.
        try await Task.sleep(for: .milliseconds(20))
        try setComment("changed", on: path)
        entries = try await listing(root)
        let changed = try #require(entries.first)
        #expect(changed.attributeModified != entry.attributeModified)
        #expect(store.cached(changed, .comments) == nil)
        await store.load(entries, wanted: [.comments], context: root, qos: .userInitiated)
        #expect(spy.callCount == 2)

        // Ten minutes on, the value is read again (Spotlight-only changes leave no trace), but
        // the cell keeps showing the old value meanwhile.
        clock.now += ItemAttributeStore.maximumAge + 1
        #expect(store.cached(changed, .comments) == nil)
        #expect(store.cell(changed, .comments, formatDate: { "\($0)" }) == .value("a.txt"))
        await store.load(entries, wanted: [.comments], context: root, qos: .userInitiated)
        #expect(spy.callCount == 3)
    }

    @Test func theCacheKeepsAtMostItsCapacity() async throws {
        let spy = SpyAttributeReader()
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: root + "/home"))
        let entries = (0..<(ItemAttributeStore.capacity + 500)).map {
            FileEntry(url: URL(fileURLWithPath: "/nowhere/f\($0)"), values: nil)
        }
        await store.load(entries, wanted: [.comments], context: "/nowhere", qos: .userInitiated)
        #expect(store.count <= ItemAttributeStore.capacity)
        // The most recent ones are kept.
        #expect(store.cached(try #require(entries.last), .comments) != nil)
    }

    /// A load gives back the values of every row it was given, even when that is more rows
    /// than the store keeps (the verifier's 21,000-file folder), and with rows of another
    /// folder and some of its own already in the store: a sort built from them puts every row
    /// in place, while the store itself stays within its capacity.
    @Test func aLoadGivesBackEveryRowPastTheCapacity() async throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // f<i> was last opened at base + i seconds: sorted oldest first, the rows come in name order.
        let spy = SpyAttributeReader { path in
            let name = (path as NSString).lastPathComponent
            return LateValues(lastOpened: Int(name.dropFirst()).map { base.addingTimeInterval(Double($0)) })
        }
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: root + "/home"))
        let other = (0..<5_000).map { FileEntry(url: URL(fileURLWithPath: "/elsewhere/g\($0)"), values: nil) }
        await store.load(other, wanted: [.lastOpened], context: "/elsewhere", qos: .userInitiated)
        let count = ItemAttributeStore.capacity + 1_000
        let entries = (0..<count).map { FileEntry(url: URL(fileURLWithPath: "/nowhere/f\($0)"), values: nil) }
        // The rows on screen, read before the sort: they come back from the store.
        await store.load(Array(entries.prefix(50)), wanted: [.lastOpened], context: "/nowhere", qos: .userInitiated)
        let readBefore = spy.paths.count

        let loaded = await store.load(entries, wanted: [.lastOpened], context: "/nowhere", qos: .userInitiated)
        #expect(spy.paths.count - readBefore == count - 50)
        #expect(loaded.count == count)
        #expect(store.count <= ItemAttributeStore.capacity)
        #expect(entries.contains { store.cached($0, .lastOpened) == nil })  // the store dropped some already
        let values = SortValues(loaded, sortingBy: .lastOpened)
        #expect(values.lastOpened.count == count)
        let sorted = FileSorter.sorted(Array(entries.reversed()), by: .dateLastOpened, ascending: true, values: values)
        #expect(sorted.map(\.name) == entries.map(\.name))
    }

    @Test func pendingLoadsArePerArea() async throws {
        for (folder, files) in [("X", 30), ("Y", 30)] {
            try FileManager.default.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
            for index in 0..<files {
                FileManager.default.createFile(atPath: root + "/\(folder)/f\(index).txt", contents: nil)
            }
        }
        // Both areas share one store (as every window shares `.shared`), and its reads are held.
        let spy = SpyAttributeReader(held: true)
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: root + "/home"))
        let lazy = AreaInWindow(store: store)
        let plain = AreaInWindow(store: store)
        defer {
            spy.release()
            lazy.close()
            plain.close()
        }
        var withLastOpened = FolderViewOverrides()
        withLastOpened.setColumn(.dateLastOpened, visible: true)
        lazy.area.show(folder: try scratch.identity("X"), settings: FolderViewSettings(withLastOpened), selecting: [])
        plain.area.show(folder: try scratch.identity("Y"), settings: .defaults, selecting: [])

        let deadline = Date().addingTimeInterval(10)
        while lazy.area.pendingAttributeLoads == 0 || plain.area.isLoading, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(150))
        // The first area waits for its read; the other one, showing no lazy column, is idle.
        #expect(lazy.area.pendingAttributeLoads == 1)
        #expect(lazy.area.isBusy)
        #expect(plain.area.displayedNodes.count == 30)
        #expect(plain.area.pendingAttributeLoads == 0)
        #expect(!plain.area.isBusy)

        // The other area shows the column now: its own read, held too, makes it busy, and the
        // first area's count is unchanged.
        plain.area.apply(settings: FolderViewSettings(withLastOpened))
        #expect(plain.area.pendingAttributeLoads == 1)
        #expect(lazy.area.pendingAttributeLoads == 1)

        spy.release()
        try await waitUntilIdle(lazy.area)
        try await waitUntilIdle(plain.area)
        #expect(lazy.area.pendingAttributeLoads == 0)
        #expect(plain.area.pendingAttributeLoads == 0)
    }
}

// MARK: - Lists

/// A file area in an offscreen window (never ordered in), so its list has visible rows.
@MainActor
private final class AreaInWindow {
    let window: NSWindow
    let area = FileAreaViewController()

    init(store: ItemAttributeStore, size: NSSize = NSSize(width: 1100, height: 400)) {
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        area.attributes = store
        let view = area.view
        view.frame = window.contentView?.bounds ?? .zero
        view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(view)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func close() { window.close() }
}

@MainActor
private func waitUntilIdle(_ area: FileAreaViewController, seconds: Double = 20) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    try await Task.sleep(for: .milliseconds(30))
    while area.isBusy || area.list.hasPendingVisibleRowsReport, Date() < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!area.isBusy)
}

/// What a list shows and sorts once the values arrive.
@Suite("Lazy columns: lists", .serialized)
struct LazyColumnListTests {
    let scratch: Scratch

    init() throws {
        scratch = try Scratch()
    }

    private func makeFolder(_ name: String, files: Int) throws -> FolderIdentity {
        let folder = try scratch.makeFolder(name)
        for index in 0..<files {
            FileManager.default.createFile(atPath: folder.path + "/f\(index).txt", contents: nil)
        }
        return try #require(FolderIdentity.resolve(folder))
    }

    /// A last-opened date for most files, in an order unrelated to their names; every tenth
    /// file has none.
    private nonisolated static func lastOpened(_ path: String) -> Date? {
        let name = (path as NSString).lastPathComponent
        guard let index = Int(name.dropFirst().dropLast(4)), index % 10 != 0 else { return nil }
        return Date(timeIntervalSince1970: 1_700_000_000 + Double((index * 7919) % 2000) * 60)
    }

    /// The item-count part of a status text ("50 items" in "50 items, 176.81 GB available").
    /// Tests never compare the rest: the volume's free space changes between two reads
    /// whenever any process writes to the disk, so whole texts differ now and then.
    private static func itemCountPart(of status: String) -> Substring {
        guard let separator = status.range(of: ", ") else { return status[...] }
        return status[..<separator.lowerBound]
    }

    @Test func sortByLastOpenedSortsOnceAfterAllValues() async throws {
        let folder = try makeFolder("A", files: 2000)
        let spy = SpyAttributeReader { LateValues(lastOpened: Self.lastOpened($0)) }
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: scratch.root.path + "/home"))
        let area = FileAreaViewController()
        area.attributes = store
        area.show(folder: folder, settings: .defaults, selecting: [])
        try await waitUntilIdle(area)
        #expect(area.displayedNodes.count == 2000)
        #expect(spy.callCount == 0)  // no lazy column shown, not sorted by one: nothing read

        // Every row's value is in when the rows are displayed, and they are displayed once.
        var valuesInAtDisplay: [Bool] = []
        area.onDisplayChange = { [unowned area] in
            valuesInAtDisplay.append(area.displayedNodes.allSatisfy { store.cached($0.entry, .lastOpened) != nil })
        }
        let displaysBefore = area.displayCount
        var byLastOpened = FolderViewSettings.defaults
        byLastOpened.sortKey = .dateLastOpened
        byLastOpened.sortAscending = false
        area.apply(settings: byLastOpened)
        try await waitUntilIdle(area)
        #expect(area.displayCount == displaysBefore + 1)
        #expect(valuesInAtDisplay == [true])
        #expect(Set(spy.paths).count == 2000)

        // Newest first; files without a date last, by name.
        let expected = area.displayedNodes.map(\.entry).sorted { a, b in
            switch (Self.lastOpened(a.path), Self.lastOpened(b.path)) {
            case let (x?, y?) where x != y: return x > y
            case (nil, _?): return false
            case (_?, nil): return true
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        #expect(area.displayedNodes.map(\.name) == expected.map(\.name))
        #expect(area.displayedNodes.last.map { Self.lastOpened($0.entry.path) } == .some(nil))
    }

    /// A sort by a lazy column puts every row in place in a folder of more rows than the store
    /// keeps, with another folder's rows already in it: the sort uses what its load gave back,
    /// not what the store still holds once it has dropped rows to stay within its capacity
    /// (those would sort as having no value).
    @Test func sortingMoreRowsThanTheStoreKeepsSortsEveryRow() async throws {
        let other = try makeFolder("B", files: 200)
        let folder = try makeFolder("A", files: 1000)
        let spy = SpyAttributeReader { LateValues(lastOpened: Self.lastOpened($0)) }
        let store = ItemAttributeStore(
            reader: spy, locations: ProtectedLocations(home: scratch.root.path + "/home"), capacity: 300)
        let area = FileAreaViewController()
        area.attributes = store
        var byLastOpened = FolderViewSettings.defaults
        byLastOpened.sortKey = .dateLastOpened
        byLastOpened.sortAscending = false
        area.show(folder: other, settings: byLastOpened, selecting: [])
        try await waitUntilIdle(area)
        #expect(store.count == 200)

        area.show(folder: folder, settings: byLastOpened, selecting: [])
        try await waitUntilIdle(area)
        #expect(area.displayedNodes.count == 1000)
        #expect(store.count <= 300)
        #expect(area.displayedNodes.contains { store.cached($0.entry, .lastOpened) == nil })
        // Newest first; files without a date last, by name.
        let expected = area.displayedNodes.map(\.entry).sorted { a, b in
            switch (Self.lastOpened(a.path), Self.lastOpened(b.path)) {
            case let (x?, y?) where x != y: return x > y
            case (nil, _?): return false
            case (_?, nil): return true
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
        #expect(area.displayedNodes.map(\.name) == expected.map(\.name))
        #expect(area.displayedNodes.suffix(100).allSatisfy { Self.lastOpened($0.entry.path) == nil })
    }

    @Test func sortingNoticeShowsOnlyAfterADelay() async throws {
        let folder = try makeFolder("A", files: 50)
        let spy = SpyAttributeReader(held: true) { LateValues(lastOpened: Self.lastOpened($0)) }
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: scratch.root.path + "/home"))
        let area = FileAreaViewController()
        area.attributes = store
        defer { spy.release() }
        area.show(folder: folder, settings: .defaults, selecting: [])
        try await waitUntilIdle(area)
        // Only the item count is compared: the free space that follows it may have moved.
        let items = String(localized: "\(50) items")
        #expect(Self.itemCountPart(of: area.statusText) == items)
        let sorting = String(localized: "Sorting…")

        var byLastOpened = FolderViewSettings.defaults
        byLastOpened.sortKey = .dateLastOpened
        byLastOpened.sortAscending = false
        area.apply(settings: byLastOpened)
        try await Task.sleep(for: .milliseconds(40))
        #expect(Self.itemCountPart(of: area.statusText) == items)
        #expect(area.isBusy)
        try await Task.sleep(for: .milliseconds(300))
        #expect(area.statusText == sorting)
        // The previous display stays meanwhile.
        #expect(area.displayedNodes.first?.name == "f0.txt")

        spy.release()
        try await waitUntilIdle(area)
        #expect(Self.itemCountPart(of: area.statusText) == items)
        #expect(area.displayedNodes.first?.name != "f0.txt")
    }

    @Test func aFolderChangeDropsALateSort() async throws {
        let first = try makeFolder("A", files: 40)
        let second = try makeFolder("B", files: 5)
        let spy = SpyAttributeReader(held: true) { LateValues(lastOpened: Self.lastOpened($0)) }
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: scratch.root.path + "/home"))
        let area = FileAreaViewController()
        area.attributes = store
        defer { spy.release() }
        var byLastOpened = FolderViewSettings.defaults
        byLastOpened.sortKey = .dateLastOpened
        area.show(folder: first, settings: byLastOpened, selecting: [])
        let deadline = Date().addingTimeInterval(10)
        while spy.callCount == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        // The read for A is held; B is shown by name meanwhile, and A's sort never displays here.
        area.show(folder: second, settings: .defaults, selecting: [])
        spy.release()
        try await waitUntilIdle(area)
        #expect(area.displayedNodes.map(\.name) == ["f0.txt", "f1.txt", "f2.txt", "f3.txt", "f4.txt"])
        #expect(area.statusText != String(localized: "Sorting…"))
    }

    @Test func visibleRowsAreReadAndTheirCellsShowTheValues() async throws {
        let folder = try makeFolder("A", files: 200)
        let path = folder.path
        let spy = SpyAttributeReader { file in
            let name = (file as NSString).lastPathComponent
            return LateValues(
                lastOpened: name == "f1.txt" ? november14 : nil, version: nil,
                comment: name == "f2.txt" ? "Une remarque" : nil)
        }
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: scratch.root.path + "/home"))
        let shown = AreaInWindow(store: store)
        defer { shown.close() }
        let area = shown.area
        area.show(folder: folder, settings: .defaults, selecting: [])
        try await waitUntilIdle(area)
        #expect(spy.callCount == 0)  // no lazy column shown

        // Showing the columns (a user's choice coming back as settings) reads the rows on screen.
        var overrides = FolderViewOverrides()
        for column in [ListColumn.dateLastOpened, .version, .comments] { overrides.setColumn(column, visible: true) }
        area.apply(settings: FolderViewSettings(overrides))
        #expect(area.pendingAttributeLoads == 1)
        try await waitUntilIdle(area)
        let visible = area.list.visibleRowRange
        #expect(!visible.isEmpty && visible.count < 200)
        let read = Set(spy.paths)
        #expect(read.isSuperset(of: area.displayedNodes[visible].map(\.entry.path)))
        #expect(read.count < 50)

        // name | date modified | size | kind | version | comments | date last opened
        let rows = area.list.describeRows(3).map { $0.components(separatedBy: " | ") }
        let lastOpenedText = area.list.dateText(november14, column: .dateLastOpened)
        #expect(rows[0].first == "f0.txt" && rows[0].suffix(3) == ["", "", "--"])
        #expect(rows[1].first == "f1.txt" && rows[1].suffix(3) == ["", "", lastOpenedText])
        #expect(rows[2].first == "f2.txt" && rows[2].suffix(3) == ["", "Une remarque", "--"])

        // Scrolling to the end reads the rows that come into view, once it settles.
        area.list.outlineView.scrollRowToVisible(199)
        try await waitUntilIdle(area)
        #expect(Set(spy.paths).contains(path + "/f199.txt"))
        #expect(!read.contains(path + "/f199.txt"))
        let end = area.list.visibleRowRange
        #expect(end.contains(199))
        #expect(area.displayedNodes[end].allSatisfy { store.cached($0.entry, .lastOpened) != nil })
        // Rows never on screen are not read.
        #expect(Set(spy.paths).count < 200)
    }

    @Test func thumbnailsReadNoLateValues() async throws {
        let folder = try makeFolder("A", files: 20)
        let spy = SpyAttributeReader()
        let store = ItemAttributeStore(reader: spy, locations: ProtectedLocations(home: scratch.root.path + "/home"))
        let shown = AreaInWindow(store: store)
        defer { shown.close() }
        var overrides = FolderViewOverrides()
        overrides.layout = .thumbnails
        overrides.setColumn(.comments, visible: true)
        shown.area.show(folder: folder, settings: FolderViewSettings(overrides), selecting: [])
        try await waitUntilIdle(shown.area)
        #expect(spy.callCount == 0)
    }
}
