import Foundation

/// Lazily reads Date Last Opened, Version, and Finder Comments on a background GCD queue.
///
/// Improvements over the original implementation:
/// - Keyed by exact UTF-8 bytes so NFC/NFD filenames never collide.
/// - Properly cancels in-flight reads when a sort or navigation task is cancelled.
/// - Groups candidates by their exact missing attribute set instead of over-fetching unioned sets.
/// - Linear O(N) eviction instead of O(N log N) main-thread sorting.
@MainActor final class ItemAttributeStore {
    static let shared = ItemAttributeStore()

    enum Cell: Equatable {
        case loading
        case missing
        case value(String)
    }

    static let maximumAge: TimeInterval = 600
    static let capacity = 20_000

    private struct Stamp: Equatable {
        let modified: Date?
        let attributeModified: Date?
        let fileID: UInt64?

        init(_ entry: FileEntry) {
            modified = entry.modified
            attributeModified = entry.attributeModified
            fileID = entry.fileID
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
    let capacity: Int
    private let now: () -> Date
    private let queue = DispatchQueue(label: "com.sebastienguillon.MacExplorer.attributes", attributes: .concurrent)
    private var records: [[UInt8]: Record] = [:]
    private var useCounter = 0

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

    private nonisolated static func key(_ path: String) -> [UInt8] { Array(path.utf8) }

    func cached(_ entry: FileEntry, _ attribute: LateAttribute) -> LateValues? {
        let k = Self.key(entry.path)
        guard let record = currentRecord(entry, key: k, at: now()), record.fetched.contains(attribute) else { return nil }
        touch(k)
        return record.values
    }

    private func currentRecord(_ entry: FileEntry, key: [UInt8], at time: Date) -> Record? {
        guard let record = records[key], record.stamp == Stamp(entry),
            time.timeIntervalSince(record.readAt) < Self.maximumAge
        else { return nil }
        return record
    }

    func cell(_ entry: FileEntry, _ attribute: LateAttribute, formatDate: (Date) -> String) -> Cell {
        guard let record = records[Self.key(entry.path)], record.fetched.contains(attribute) else { return .loading }
        switch attribute {
        case .lastOpened: return record.values.lastOpened.map { .value(formatDate($0)) } ?? .missing
        case .version: return record.values.version.map(Cell.value) ?? .missing
        case .comments: return record.values.comment.map(Cell.value) ?? .missing
        }
    }

    @discardableResult
    func load(
        _ entries: [FileEntry], wanted: Set<LateAttribute>, context: String, qos: DispatchQoS
    ) async -> [[UInt8]: LateValues] {
        guard !wanted.isEmpty else { return [:] }
        let time = now()
        var loaded: [[UInt8]: LateValues] = [:]
        loaded.reserveCapacity(entries.count)
        var stamps: [[UInt8]: Stamp] = [:]
        var groups: [Set<LateAttribute>: [ItemRef]] = [:]

        for entry in entries {
            let k = Self.key(entry.path)
            guard stamps[k] == nil, loaded[k] == nil else { continue }
            let record = currentRecord(entry, key: k, at: time)
            if let record, record.fetched.isSuperset(of: wanted) {
                touch(k)
                loaded[k] = record.values
                continue
            }
            let missing = wanted.subtracting(record?.fetched ?? [])
            stamps[k] = Stamp(entry)
            groups[missing, default: []].append(ItemRef(entry))
        }
        guard !groups.isEmpty else { return loaded }

        let reader = self.reader
        let locations = self.locations
        let normalisedContext = FolderPath.normalised(context)
        let workGroups = groups
        let cancel = CancelFlag()

        let batchResults: [(Set<LateAttribute>, [ItemRef], [String: LateValues], Set<[UInt8]>)] =
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    queue.async(qos: qos) {
                        var output: [(Set<LateAttribute>, [ItemRef], [String: LateValues], Set<[UInt8]>)] = []
                        for (missingSet, items) in workGroups {
                            if cancel.isSet { break }
                            var readable: [ItemRef] = []
                            var skipped: Set<[UInt8]> = []
                            for item in items {
                                if Self.isProtectedRow(item.path, normalisedContext: normalisedContext, locations: locations) {
                                    skipped.insert(Self.key(item.path))
                                } else {
                                    readable.append(item)
                                }
                            }
                            if cancel.isSet { break }
                            let results = readable.isEmpty ? [:] : reader.read(readable, wanted: missingSet)
                            output.append((missingSet, items, results, skipped))
                        }
                        continuation.resume(returning: output)
                    }
                }
            } onCancel: {
                cancel.set()
            }

        guard !Task.isCancelled else { return loaded }

        for (missingSet, items, results, skipped) in batchResults {
            itemsRead += items.count - skipped.count
            for item in items {
                let k = Self.key(item.path)
                guard let stamp = stamps[k] else { continue }
                let values = skipped.contains(k) ? LateValues() : results[item.path] ?? LateValues()
                store(values, for: k, stamp: stamp, attributes: missingSet)
                loaded[k] = records[k]?.values ?? values
            }
        }
        evictIfNeeded()
        return loaded
    }

    nonisolated static func isProtectedRow(_ path: String, context: String, locations: ProtectedLocations) -> Bool {
        isProtectedRow(path, normalisedContext: FolderPath.normalised(context), locations: locations)
    }

    nonisolated private static func isProtectedRow(
        _ path: String, normalisedContext: String, locations: ProtectedLocations
    ) -> Bool {
        guard let root = locations.root(containing: path),
            root.matchKey == FolderPath.normalised(path).lowercased()
        else { return false }
        return !FolderPath.isAtOrInsideCaseInsensitive(normalisedContext, root.path)
    }

    func removeAll() {
        records.removeAll()
    }

    var count: Int { records.count }

    // MARK: Private

    private func store(_ values: LateValues, for key: [UInt8], stamp: Stamp, attributes: Set<LateAttribute>) {
        useCounter += 1
        if var record = records[key], record.stamp == stamp,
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
            records[key] = record
        } else {
            records[key] = Record(stamp: stamp, fetched: attributes, values: values, readAt: now(), lastUse: useCounter)
        }
    }

    private func touch(_ key: [UInt8]) {
        useCounter += 1
        records[key]?.lastUse = useCounter
    }

    /// Linear-time O(N) eviction using monotonic `useCounter` threshold (no main-thread sort).
    private func evictIfNeeded() {
        guard records.count > capacity else { return }
        let target = max(1, capacity - capacity / 10)
        let cutoff = useCounter - target
        records = records.filter { $0.value.lastUse >= cutoff }
        if records.count > capacity {
            let excess = records.count - target
            for key in records.keys.prefix(excess) {
                records.removeValue(forKey: key)
            }
        }
    }
}

nonisolated extension SortValues {
    init(_ loaded: [[UInt8]: LateValues], sortingBy attribute: LateAttribute) {
        self.init()
        for (key, value) in loaded {
            switch attribute {
            case .lastOpened: lastOpened[key] = value.lastOpened
            case .version: versions[key] = value.version
            case .comments: comments[key] = value.comment
            }
        }
    }
}
