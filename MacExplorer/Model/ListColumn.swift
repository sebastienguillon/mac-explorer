import Foundation

/// The list's columns. Every column is sortable, so `SortKey` names both; the raw values are
/// Finder's column identifiers (its `StandardViewSettings` and `.DS_Store` records), so
/// Finder's defaults map onto them one to one.
typealias ListColumn = SortKey

/// Values read after the listing, for the columns that need them (Date Last Opened, Version,
/// Comments). Declared with the model so the columns can name them before the reader exists.
nonisolated enum LateAttribute: Sendable, Hashable {
    case lastOpened
    case version
    case comments
}

/// Column metadata: pure data, no AppKit. Off the main actor (`nonisolated extension`) because
/// the background sorter and the effective-settings resolver read it.
nonisolated extension ListColumn {
    /// The order a folder without its own shows its columns in: Finder's, minus Tags and the
    /// iCloud and sharing columns.
    static let builtInOrder: [ListColumn] = [
        .name, .dateModified, .dateCreated, .size, .kind, .version, .comments, .dateLastOpened, .dateAdded,
    ]

    /// Finder's View Options and header-menu order (Name is always shown, so it is not listed).
    static let optionsOrder: [ListColumn] = [
        .dateModified, .dateCreated, .dateLastOpened, .dateAdded, .size, .kind, .version, .comments,
    ]

    /// The Sort By popup, in Finder's order (its ArrangeByMenu). Version and Comments appear
    /// only while they are the folder's sort.
    static let sortByOrder: [ListColumn] = [.name, .kind, .dateLastOpened, .dateAdded, .dateModified, .dateCreated, .size]

    var isVisibleByDefault: Bool { [.name, .dateModified, .size, .kind].contains(self) }

    /// Finder's default widths. nil for Name: it fills the window unless the folder dragged it.
    var defaultWidth: Double? {
        switch self {
        case .name: nil
        case .dateModified, .dateCreated, .dateAdded: 181
        case .dateLastOpened: 187
        case .size: 97
        case .kind: 115
        case .version: 75
        case .comments: 300
        }
    }

    /// Finder's limits for each column's width.
    var widthRange: ClosedRange<Double> {
        switch self {
        case .name: 80...5000
        case .dateCreated: 75...512
        case .dateModified, .dateLastOpened, .dateAdded, .kind: 80...512
        case .size: 40...192
        case .version: 50...512
        case .comments: 60...7680
        }
    }

    var isDate: Bool { [.dateModified, .dateCreated, .dateLastOpened, .dateAdded].contains(self) }

    /// A stored order made usable: ids this version does not know and repeated ids are
    /// dropped, Name goes first, and a column the stored order lacks (one added by a later
    /// version of the app) is placed after the column it follows in `builtInOrder`.
    static func normalisedOrder(_ stored: [String]) -> [ListColumn] {
        var result: [ListColumn] = [.name]
        for id in stored {
            if let column = ListColumn(rawValue: id), !result.contains(column) { result.append(column) }
        }
        for (index, column) in builtInOrder.enumerated() where !result.contains(column) {
            let predecessor = builtInOrder[..<index].last { result.contains($0) } ?? .name
            let position = (result.firstIndex(of: predecessor) ?? 0) + 1
            result.insert(column, at: position)
        }
        return result
    }

    /// The value this column waits for after the listing, if any.
    var lateAttribute: LateAttribute? {
        switch self {
        case .dateLastOpened: .lastOpened
        case .version: .version
        case .comments: .comments
        default: nil
        }
    }
}
