import Foundation

/// Date Last Opened, Version and Comments of the rows lists show, read after the listing and
/// kept for a while.
///
/// Lists ask for the rows they show (and a sort by one of these columns for every row); the
/// reads run on a background queue, never on the main actor or the cooperative pool. Values
/// are kept here by absolute path, never in `FileEntry`, which every reload replaces.
///
/// Privacy: a row that is itself a protected place (Documents shown in the home folder,
/// Library, an app's container) is never read, unless the folder shown is inside it. Asking
/// Spotlight or reading an attribute there could make macOS ask the user for access they did
/// not ask for. Such rows show no value.
@MainActor final class ItemAttributeStore {
    static let shared = ItemAttributeStore()

    /// What a lazy cell shows.
    enum Cell: Equatable {
        /// Not read yet: an empty cell, so it never flashes "--" before a date.
        case loading
        /// Read, and the item has none: "--" for Date Last Opened, blank for the others.
        case missing
        case value(String)
    }

    /// A value is trusted for this long even when its item looks unchanged: apps and folders get
    /// Spotlight-only updates (a new last-opened date) without any change to their dates.
    static let maximumAge: TimeInterval = 600
    /// Rows kept by default, the least recently used dropped first.
    static let capacity = 20_000

    private struct Stamp: Equatable {
        let modified: Date?
        let attributeModified: Date?

        init(_ entry: FileEntry) {
            modified = entry.modified
            // Extended attributes (comments, last-opened dates) change this, not the modification date.
            attributeModified = entry.attributeModified
        }
    }

    private struct Record {
        var stamp: Stamp
        var fetched: Set<LateAttribute>
        var values: LateValues
        var readAt: Date
        var lastUse: Int
    }

    private let reader: any ItemAttributeReading
    let locations: ProtectedLocations
    /// Rows this store keeps (tests pass a small number to sort more rows than it keeps).
    let capacity: Int
    private let now: () -> Date
    private let queue = DispatchQueue(label: "com.sebastienguillon.MacExplorer.attributes", attributes: .concurrent)
    private var records: [String: Record] = [:]
    private var useCounter = 0

    /// Items given to the reader so far (tests).
    private(set) var itemsRead = 0

    init(
        reader: any ItemAttributeReading = ItemAttributeReader(), locations: ProtectedLocations = .current,
        capacity: Int = ItemAttributeStore.capacity, now: @escaping () -> Date = Date.init
    ) {
        self.reader = reader
        self.locations = locations
        self.capacity = capacity
        self.now = now
    }

    /// The values read for `entry` if `attribute` is among them and they are still current
    /// (same dates, younger than `maximumAge`). nil: not read, or stale.
    func cached(_ entry: FileEntry, _ attribute: LateAttribute) -> LateValues? {
        guard let record = currentRecord(entry, at: now()), record.fetched.contains(attribute) else { return nil }
        touch(entry.path)
        return record.values
    }

    /// The record of `entry` if it is still current at `time`.
    private func currentRecord(_ entry: FileEntry, at time: Date) -> Record? {
        guard let record = records[entry.path], record.stamp == Stamp(entry),
            time.timeIntervalSince(record.readAt) < Self.maximumAge
        else { return nil }
        return record
    }

    /// What `entry`'s cell for `attribute` shows. A value that went stale is still shown until
    /// it is read again (the visible rows are, whenever the list shows or scrolls), so a cell
    /// formatted again for another reason (midnight, a new text size) never goes blank.
    func cell(_ entry: FileEntry, _ attribute: LateAttribute, formatDate: (Date) -> String) -> Cell {
        guard let record = records[entry.path], record.fetched.contains(attribute) else { return .loading }
        switch attribute {
        case .lastOpened: return record.values.lastOpened.map { .value(formatDate($0)) } ?? .missing
        case .version: return record.values.version.map(Cell.value) ?? .missing
        case .comments: return record.values.comment.map(Cell.value) ?? .missing
        }
    }

    /// Reads what `entries` lack of `wanted` (or what went stale), then returns the values of
    /// every entry passed, keyed by path (a field is nil when the item has none of it).
    ///
    /// A sort builds its `SortValues` from what this returns, never from the store afterwards:
    /// to stay within `capacity` the store may already have dropped some of these rows (a
    /// folder of more rows than it keeps, or one shown after many rows of other folders), and
    /// those would then sort as having no value.
    ///
    /// `context` is the canonical path of the folder shown. Rows that are a protected place the
    /// user is not inside are never passed to the reader; they resolve to "no value".
    @discardableResult
    func load(
        _ entries: [FileEntry], wanted: Set<LateAttribute>, context: String, qos: DispatchQoS
    ) async -> [String: LateValues] {
        guard !wanted.isEmpty else { return [:] }
        // Only what is lacking is gathered here, on the main actor; the privacy check and the
        // reads run on the background queue (a sort can pass every row of a large folder).
        let time = now()
        var loaded: [String: LateValues] = [:]
        loaded.reserveCapacity(entries.count)
        var candidates: [ItemRef] = []
        var stamps: [String: Stamp] = [:]
        var attributes: Set<LateAttribute> = []
        for entry in entries where stamps[entry.path] == nil && loaded[entry.path] == nil {
            let record = currentRecord(entry, at: time)
            if let record, record.fetched.isSuperset(of: wanted) {
                // Already here, and in use again: dropped last.
                touch(entry.path)
                loaded[entry.path] = record.values
                continue
            }
            stamps[entry.path] = Stamp(entry)
            candidates.append(ItemRef(entry))
            attributes.formUnion(wanted.subtracting(record?.fetched ?? []))
        }
        guard !candidates.isEmpty else { return loaded }
        let reader = self.reader
        let locations = self.locations
        let toRead = candidates
        let wantedNow = attributes
        let (results, skipped) = await withCheckedContinuation {
            (continuation: CheckedContinuation<([String: LateValues], Set<String>), Never>) in
            queue.async(qos: qos) {
                var readable: [ItemRef] = []
                var skipped: Set<String> = []
                for item in toRead {
                    if Self.isProtectedRow(item.path, context: context, locations: locations) {
                        skipped.insert(item.path)
                    } else {
                        readable.append(item)
                    }
                }
                let results = readable.isEmpty ? [:] : reader.read(readable, wanted: wantedNow)
                continuation.resume(returning: (results, skipped))
            }
        }
        itemsRead += toRead.count - skipped.count
        for item in toRead {
            guard let stamp = stamps[item.path] else { continue }
            // A protected row resolves to "no value", never read.
            let values = skipped.contains(item.path) ? LateValues() : results[item.path] ?? LateValues()
            store(values, for: item.path, stamp: stamp, attributes: wantedNow)
            // What the row holds now: these values, with any read before for the same version.
            loaded[item.path] = records[item.path]?.values ?? values
        }
        evictIfNeeded()
        return loaded
    }

    /// A row that is itself a protected root (`ProtectedLocations.root(containing:)` gives a root
    /// at the row's own path), with the folder shown outside it. Pure string logic, so the
    /// background queue runs it.
    nonisolated static func isProtectedRow(_ path: String, context: String, locations: ProtectedLocations) -> Bool {
        guard let root = locations.root(containing: path),
            root.path.lowercased() == FolderPath.normalised(path).lowercased()
        else { return false }
        return !FolderPath.isAtOrInside(FolderPath.normalised(context), root.path)
    }

    /// Forgets everything (tests).
    func removeAll() {
        records = [:]
    }

    var count: Int { records.count }

    // MARK: Private

    private func store(_ values: LateValues, for path: String, stamp: Stamp, attributes: Set<LateAttribute>) {
        useCounter += 1
        // Values read for the same version of the item add up; a newer version starts over.
        if var record = records[path], record.stamp == stamp,
            now().timeIntervalSince(record.readAt) < Self.maximumAge
        {
            for attribute in attributes {
                switch attribute {
                case .lastOpened: record.values.lastOpened = values.lastOpened
                case .version: record.values.version = values.version
                case .comments: record.values.comment = values.comment
                }
            }
            record.fetched.formUnion(attributes)
            record.lastUse = useCounter
            records[path] = record
        } else {
            records[path] = Record(stamp: stamp, fetched: attributes, values: values, readAt: now(), lastUse: useCounter)
        }
    }

    private func touch(_ path: String) {
        useCounter += 1
        records[path]?.lastUse = useCounter
    }

    /// Drops the least recently used tenth once the store is over capacity, so a sort of a
    /// huge folder does not pay for one eviction per row.
    private func evictIfNeeded() {
        guard records.count > capacity else { return }
        let target = capacity - capacity / 10
        let oldest = records.sorted { $0.value.lastUse < $1.value.lastUse }.prefix(records.count - target)
        for (path, _) in oldest { records[path] = nil }
    }
}

nonisolated extension SortValues {
    /// The values a sort by `attribute` needs, from what `ItemAttributeStore.load` gave back
    /// (keyed by path, as `FileSorter` expects). Rows without a value are left out and sort as
    /// missing.
    init(_ loaded: [String: LateValues], sortingBy attribute: LateAttribute) {
        self.init()
        for (path, value) in loaded {
            switch attribute {
            case .lastOpened: lastOpened[path] = value.lastOpened
            case .version: versions[path] = value.version
            case .comments: comments[path] = value.comment
            }
        }
    }
}
