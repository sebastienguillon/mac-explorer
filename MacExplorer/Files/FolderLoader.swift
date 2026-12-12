import Foundation

/// Reads folder contents off both the main thread and Swift's cooperative pool (so slow or
/// unreachable network volumes never starve Swift concurrency).
nonisolated enum FolderLoader {
    private static let queue = DispatchQueue(
        label: "com.sebastienguillon.MacExplorer.loader", qos: .userInitiated, attributes: .concurrent)

    /// Lists all items of `folder`, including hidden files (the UI filters them).
    static func load(_ folder: URL) async throws -> [FileEntry] {
        let cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        if cancel.isSet { throw CancellationError() }
                        let urls = try FileManager.default.contentsOfDirectory(
                            at: folder, includingPropertiesForKeys: FileEntry.resourceKeys, options: [])
                        let keys = Set(FileEntry.resourceKeys)
                        var entries: [FileEntry] = []
                        entries.reserveCapacity(urls.count)
                        var kinds: [String: String] = [:]
                        for (index, url) in urls.enumerated() {
                            if index & 255 == 0, cancel.isSet { throw CancellationError() }
                            entries.append(FileEntry(url: url, values: try? url.resourceValues(forKeys: keys), kinds: &kinds))
                        }
                        if cancel.isSet { throw CancellationError() }
                        continuation.resume(returning: entries)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancel.set()
        }
    }
}

/// Values a sort may need that a listing does not carry (Date Last Opened, Version, Comments,
/// or computed folder sizes), keyed by exact path UTF-8 bytes so NFC/NFD names never collide.
nonisolated struct SortValues: Sendable {
    var lastOpened: [[UInt8]: Date] = [:]
    var versions: [[UInt8]: String] = [:]
    var comments: [[UInt8]: String] = [:]
    var folderSizes: [[UInt8]: Int64] = [:]

    static func key(_ path: String) -> [UInt8] { Array(path.utf8) }
}

/// Finder-style orderings with a strict total tie-breaker by raw UTF-8 disk-name bytes so
/// canonically equivalent NFC/NFD names still have a reload-stable order.
nonisolated enum FileSorter {
    static func sorted(
        _ entries: [FileEntry], by key: SortKey, ascending: Bool, values: SortValues = SortValues()
    ) -> [FileEntry] {
        entries.sorted { a, b in
            let primary = compare(a, b, by: key, values: values)
            if primary != .orderedSame {
                return ascending ? primary == .orderedAscending : primary == .orderedDescending
            }
            let byName = a.displayName.localizedStandardCompare(b.displayName)
            if byName != .orderedSame { return byName == .orderedAscending }
            return a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
        }
    }

    @concurrent
    static func sortedInBackground(
        _ entries: [FileEntry], by key: SortKey, ascending: Bool, values: SortValues = SortValues()
    ) async -> [FileEntry] {
        sorted(entries, by: key, ascending: ascending, values: values)
    }

    private static func compare(_ a: FileEntry, _ b: FileEntry, by key: SortKey, values: SortValues) -> ComparisonResult {
        switch key {
        case .name: a.displayName.localizedStandardCompare(b.displayName)
        case .dateModified: compareOptional(a.modified, b.modified)
        case .dateCreated: compareOptional(a.created, b.created)
        case .dateAdded: compareOptional(a.added, b.added)
        case .dateLastOpened: compareOptional(values.lastOpened[SortValues.key(a.path)], values.lastOpened[SortValues.key(b.path)])
        case .size: compareOptional(a.size ?? values.folderSizes[SortValues.key(a.path)], b.size ?? values.folderSizes[SortValues.key(b.path)])
        case .kind: a.kind.localizedStandardCompare(b.kind)
        case .version: compareOptionalText(values.versions[SortValues.key(a.path)], values.versions[SortValues.key(b.path)])
        case .comments: compareOptionalText(values.comments[SortValues.key(a.path)], values.comments[SortValues.key(b.path)])
        }
    }

    private static func compareOptional<T: Comparable>(_ a: T?, _ b: T?) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedAscending
        case (_, nil): .orderedDescending
        case let (x?, y?): x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
        }
    }

    private static func compareOptionalText(_ a: String?, _ b: String?) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedAscending
        case (_, nil): .orderedDescending
        case let (x?, y?): x.localizedStandardCompare(y)
        }
    }
}
