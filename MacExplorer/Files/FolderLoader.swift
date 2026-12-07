import Foundation

/// Reads folder contents off the main thread.
nonisolated enum FolderLoader {
    /// All items of `folder`, hidden ones included (the views filter them).
    @concurrent
    static func load(_ folder: URL) async throws -> [FileEntry] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: FileEntry.resourceKeys, options: [])
        let keys = Set(FileEntry.resourceKeys)
        var entries: [FileEntry] = []
        entries.reserveCapacity(urls.count)
        var kinds: [String: String] = [:]
        for (index, url) in urls.enumerated() {
            if index % 512 == 0 { try Task.checkCancellation() }
            entries.append(FileEntry(url: url, values: try? url.resourceValues(forKeys: keys), kinds: &kinds))
        }
        return entries
    }
}

/// Values a sort may need that a listing does not carry, keyed by `FileEntry.path`: they
/// arrive later (Date Last Opened, Version, Comments) or are computed (folder sizes).
nonisolated struct SortValues: Sendable {
    var lastOpened: [String: Date] = [:]
    var versions: [String: String] = [:]
    var comments: [String: String] = [:]
    /// Only the rows that are sized; the others sort as unknown, like their "--" cells.
    var folderSizes: [String: Int64] = [:]
}

/// Finder's orderings. Ties are broken by name, then by the name on disk, so the order is
/// total and stable across reloads.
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
            return a.name < b.name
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
        case .dateLastOpened: compareOptional(values.lastOpened[a.path], values.lastOpened[b.path])
        case .size: compareOptional(a.size ?? values.folderSizes[a.path], b.size ?? values.folderSizes[b.path])
        case .kind: a.kind.localizedStandardCompare(b.kind)
        case .version: compareOptionalText(values.versions[a.path], values.versions[b.path])
        case .comments: compareOptionalText(values.comments[a.path], values.comments[b.path])
        }
    }

    /// Missing values (a folder's size) sort below every real value.
    private static func compareOptional<T: Comparable>(_ a: T?, _ b: T?) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedAscending
        case (_, nil): .orderedDescending
        case let (x?, y?): x < y ? .orderedAscending : (x > y ? .orderedDescending : .orderedSame)
        }
    }

    /// Text as Finder compares it ("1.10" after "1.9"); missing text below every value.
    private static func compareOptionalText(_ a: String?, _ b: String?) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedAscending
        case (_, nil): .orderedDescending
        case let (x?, y?): x.localizedStandardCompare(y)
        }
    }
}
