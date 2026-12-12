import Foundation

nonisolated enum FolderLayout: String, Codable, Sendable, CaseIterable {
    case list
    case thumbnails
}

/// Finder's list column identifiers. Every column is sortable, so one enum names both the sort
/// keys and the columns (`ListColumn` is this type; its metadata is in `ListColumn.swift`).
nonisolated enum SortKey: String, Codable, Sendable, CaseIterable {
    case name
    case dateModified
    case dateCreated
    case dateLastOpened
    case dateAdded
    case size
    case kind
    case version
    case comments

    /// The direction a column starts in when first clicked, as in Finder: names, kinds,
    /// versions and comments A to Z, dates newest first, sizes largest first.
    var initialAscending: Bool {
        switch self {
        case .name, .kind, .version, .comments: true
        case .dateModified, .dateCreated, .dateLastOpened, .dateAdded, .size: false
        }
    }
}

/// One column's own choices in one folder. Each field is a separate choice: hiding Kind says
/// nothing about its width, so a later change of defaults still reaches the width.
nonisolated struct ColumnOverride: Codable, Equatable, Sendable {
    var visible: Bool?
    /// Points, rounded to whole points when recorded. Set only when the user drags (or
    /// double-clicks) this column's divider, never by a window resize.
    var width: Double?

    var isEmpty: Bool { visible == nil && width == nil }

    init(visible: Bool? = nil, width: Double? = nil) {
        self.visible = visible
        self.width = width
    }

    /// Lenient: an unreadable field drops only itself.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        visible = try? container.decodeIfPresent(Bool.self, forKey: .visible)
        width = try? container.decodeIfPresent(Double.self, forKey: .width)
    }
}

/// What the user chose in one folder. Only the options they actually changed are set;
/// everything else stays nil and falls back to the defaults. There is no inheritance:
/// a folder's settings never come from its parent or from the window.
nonisolated struct FolderViewOverrides: Codable, Equatable, Sendable {
    var layout: FolderLayout?
    var sortKey: SortKey?
    /// Read only together with `sortKey`: a direction belongs to its column.
    var sortAscending: Bool?
    var thumbnailSize: Double?
    /// Size of a new window opened on this folder (Finder keeps this per folder too).
    var windowWidth: Double?
    var windowHeight: Double?

    /// Per column, keyed by column id, so ids a newer version added survive. Entries with no
    /// choice left are dropped, so two records that encode alike also compare equal (a change
    /// that leaves the JSON as it was writes nothing).
    var columns: [String: ColumnOverride] = [:] {
        didSet {
            if columns.values.contains(where: \.isEmpty) { columns = columns.filter { !$0.value.isEmpty } }
        }
    }
    /// The whole order, hidden columns included, as written by a header drag. Kept as stored
    /// (never normalised back), so a newer version's extra columns keep their places.
    var columnOrder: [String]?
    var textSize: Int?
    var iconSize: Int?
    var useRelativeDates: Bool?
    var showIconPreview: Bool?
    var calculateAllSizes: Bool?

    /// Top-level keys a newer version wrote: kept and written back unchanged.
    var unknown: [String: JSONValue] = [:]

    var isEmpty: Bool { self == FolderViewOverrides() }

    init() {}

    enum CodingKeys: String, CodingKey, CaseIterable {
        case layout, sortKey, sortAscending, thumbnailSize, windowWidth, windowHeight
        case columns, columnOrder, textSize, iconSize, useRelativeDates, showIconPreview, calculateAllSizes
    }

    /// Lenient: an option this version cannot read (say, a layout added later) is skipped
    /// instead of losing the folder's other choices. Every field needs its own line here: a
    /// field missing from this list would be written but never read back, and the next change
    /// in the folder would erase it.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        layout = try? container.decodeIfPresent(FolderLayout.self, forKey: .layout)
        sortKey = try? container.decodeIfPresent(SortKey.self, forKey: .sortKey)
        // Without a readable column, a direction means nothing.
        sortAscending = sortKey == nil ? nil : try? container.decodeIfPresent(Bool.self, forKey: .sortAscending)
        thumbnailSize = try? container.decodeIfPresent(Double.self, forKey: .thumbnailSize)
        windowWidth = try? container.decodeIfPresent(Double.self, forKey: .windowWidth)
        windowHeight = try? container.decodeIfPresent(Double.self, forKey: .windowHeight)
        // One column at a time, so a bad entry loses only itself.
        if let entries = try? container.nestedContainer(keyedBy: AnyKey.self, forKey: .columns) {
            var columns: [String: ColumnOverride] = [:]
            for key in entries.allKeys {
                if let value = try? entries.decode(ColumnOverride.self, forKey: key), !value.isEmpty {
                    columns[key.stringValue] = value
                }
            }
            self.columns = columns
        }
        columnOrder = try? container.decodeIfPresent([String].self, forKey: .columnOrder)
        textSize = try? container.decodeIfPresent(Int.self, forKey: .textSize)
        iconSize = try? container.decodeIfPresent(Int.self, forKey: .iconSize)
        useRelativeDates = try? container.decodeIfPresent(Bool.self, forKey: .useRelativeDates)
        showIconPreview = try? container.decodeIfPresent(Bool.self, forKey: .showIconPreview)
        calculateAllSizes = try? container.decodeIfPresent(Bool.self, forKey: .calculateAllSizes)

        let all = try decoder.container(keyedBy: AnyKey.self)
        let known = Set(CodingKeys.allCases.map(\.rawValue))
        for key in all.allKeys where !known.contains(key.stringValue) {
            if let value = try? all.decode(JSONValue.self, forKey: key) { unknown[key.stringValue] = value }
        }
    }

    /// Nil options and an empty `columns` are left out, so a step-1 record encodes byte for
    /// byte as before (with `.sortedKeys`, as the store writes).
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(layout, forKey: .layout)
        try container.encodeIfPresent(sortKey, forKey: .sortKey)
        try container.encodeIfPresent(sortAscending, forKey: .sortAscending)
        try container.encodeIfPresent(thumbnailSize, forKey: .thumbnailSize)
        try container.encodeIfPresent(windowWidth, forKey: .windowWidth)
        try container.encodeIfPresent(windowHeight, forKey: .windowHeight)
        if !columns.isEmpty { try container.encode(columns, forKey: .columns) }
        try container.encodeIfPresent(columnOrder, forKey: .columnOrder)
        try container.encodeIfPresent(textSize, forKey: .textSize)
        try container.encodeIfPresent(iconSize, forKey: .iconSize)
        try container.encodeIfPresent(useRelativeDates, forKey: .useRelativeDates)
        try container.encodeIfPresent(showIconPreview, forKey: .showIconPreview)
        try container.encodeIfPresent(calculateAllSizes, forKey: .calculateAllSizes)
        var others = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in unknown { try others.encode(value, forKey: AnyKey(key)) }
    }
}

/// The options one View Options panel shows, and that Use as Defaults and Restore to Defaults
/// act on: the list layout's, or the thumbnails layout's. One set per layout, as Finder keeps
/// one per view, so a scope is its layout (the raw values are the `view_defaults.scope` column's).
typealias ViewOptionsScope = FolderLayout

/// One layer of defaults: the app's "Use as Defaults" records, or Finder's. Each layout's
/// options are kept apart, as Finder keeps `ListViewSettings` and `IconViewSettings`; in
/// particular each layout has its own default sort. Defaults never hold a layout or a window
/// size, and never a Name width.
nonisolated struct ViewDefaults: Equatable, Sendable {
    /// List-scope keys only (`keeping(.list)`).
    var list = FolderViewOverrides()
    /// `sortKey`, `sortAscending` and `thumbnailSize` only.
    var thumbnails = FolderViewOverrides()

    init(list: FolderViewOverrides = FolderViewOverrides(), thumbnails: FolderViewOverrides = FolderViewOverrides()) {
        self.list = list
        self.thumbnails = thumbnails
    }

    subscript(scope: ViewOptionsScope) -> FolderViewOverrides {
        get {
            switch scope {
            case .list: list
            case .thumbnails: thumbnails
            }
        }
        set {
            switch scope {
            case .list: list = newValue
            case .thumbnails: thumbnails = newValue
            }
        }
    }
}

/// One column as a folder shows it.
nonisolated struct ListColumnSettings: Equatable, Sendable {
    var column: ListColumn
    var isVisible: Bool
    /// Points, clamped to `column.widthRange`. nil only for Name without a dragged width: it
    /// then fills the window.
    var width: Double?
}

/// The settings a folder is shown with: for each option, the folder's own choice, else the
/// app's "Use as Defaults" record for the folder's layout, else Finder's defaults for that
/// layout (read-only), else the built-in value. Resolved in memory, never written anywhere.
nonisolated struct FolderViewSettings: Equatable, Sendable {
    var layout: FolderLayout
    var sortKey: SortKey
    var sortAscending: Bool
    var thumbnailSize: Double
    /// Every known column, in display order, Name first.
    var columns: [ListColumnSettings]
    /// Points, 10...16.
    var textSize: Int
    /// 16 or 32.
    var iconSize: Int
    var useRelativeDates: Bool
    var showIconPreview: Bool
    var calculateAllSizes: Bool

    /// The built-in values (no defaults layer). It is never copied into folders, so it applies
    /// to all of them until they get their own choice.
    static let defaults = FolderViewSettings(own: FolderViewOverrides(), defaults: [])

    static let thumbnailSizeRange: ClosedRange<Double> = 32...512
    static let textSizeRange = 10...16

    /// A folder's own choices over the built-in values, without any defaults layer.
    init(_ overrides: FolderViewOverrides) {
        self.init(own: overrides, defaults: [])
    }

    /// `defaults`: most specific first, `[app, Finder]`.
    init(own: FolderViewOverrides, defaults: [ViewDefaults]) {
        // Only the folder's own record holds a layout: the default layout is always list.
        layout = own.layout ?? .list
        let scope = layout

        // The key and its direction come from one record: a direction never meets another
        // record's key. A folder without its own sort uses its layout's default sort.
        let sortRecords = [own] + defaults.map { $0[scope] }
        if let record = sortRecords.first(where: { $0.sortKey != nil }), let key = record.sortKey {
            sortKey = key
            sortAscending = record.sortAscending ?? key.initialAscending
        } else {
            sortKey = .name
            sortAscending = true
        }

        let thumbnailRecords = [own] + defaults.map(\.thumbnails)
        thumbnailSize = (thumbnailRecords.lazy.compactMap(\.thumbnailSize).first ?? 128)
            .clamped(to: Self.thumbnailSizeRange)

        let list = [own] + defaults.map(\.list)
        let order = list.lazy.compactMap(\.columnOrder).first.map(ListColumn.normalisedOrder) ?? ListColumn.builtInOrder
        columns = order.map { column in
            let id = column.rawValue
            // Name is always shown.
            let isVisible =
                column == .name || (list.lazy.compactMap { $0.columns[id]?.visible }.first ?? column.isVisibleByDefault)
            let width: Double? =
                if column == .name {
                    // Name absorbs the window's width, so only the folder's own drag fixes it (D9).
                    own.columns[id]?.width
                } else {
                    list.lazy.compactMap { $0.columns[id]?.width }.first ?? column.defaultWidth
                }
            return ListColumnSettings(column: column, isVisible: isVisible, width: width?.clamped(to: column.widthRange))
        }
        textSize = (list.lazy.compactMap(\.textSize).first ?? 13).clamped(to: Self.textSizeRange)
        iconSize = (list.lazy.compactMap(\.iconSize).first ?? 16) < 24 ? 16 : 32
        useRelativeDates = list.lazy.compactMap(\.useRelativeDates).first ?? true
        showIconPreview = list.lazy.compactMap(\.showIconPreview).first ?? true
        // Finder's factory value.
        calculateAllSizes = list.lazy.compactMap(\.calculateAllSizes).first ?? false
    }

    /// The settings of one column.
    func column(_ column: ListColumn) -> ListColumnSettings? {
        columns.first { $0.column == column }
    }
}

// MARK: Helpers for the defaults actions and Apply to Subfolders (pure)

nonisolated extension FolderViewOverrides {
    /// Every view option, without the window size and without keys a newer version wrote:
    /// what Apply to Subfolders copies.
    var viewOptions: FolderViewOverrides {
        var copy = self
        copy.windowWidth = nil
        copy.windowHeight = nil
        copy.unknown = [:]
        return copy
    }

    /// Only the keys of `scope`: list → the sort and every list option; thumbnails → the sort
    /// and the thumbnail size. Never the layout or the window size.
    func keeping(_ scope: ViewOptionsScope) -> FolderViewOverrides {
        FolderViewOverrides().replacingScope(scope, from: self)
    }

    /// Restore to Defaults: this folder's own choices among `scope`'s options are removed; its
    /// layout, window size and the other scope's options stay.
    func restoring(_ scope: ViewOptionsScope) -> FolderViewOverrides {
        replacingScope(scope, from: FolderViewOverrides())
    }

    /// Whether the folder has a choice of its own among `scope`'s options.
    func hasChoices(in scope: ViewOptionsScope) -> Bool {
        restoring(scope) != self
    }

    /// `scope`'s options taken from `other`, everything else kept (the undo of Restore, which
    /// leaves choices made since outside the scope alone).
    func replacingScope(_ scope: ViewOptionsScope, from other: FolderViewOverrides) -> FolderViewOverrides {
        var result = self
        result.sortKey = other.sortKey
        result.sortAscending = other.sortAscending
        switch scope {
        case .list:
            result.columns = other.columns
            result.columnOrder = other.columnOrder
            result.textSize = other.textSize
            result.iconSize = other.iconSize
            result.useRelativeDates = other.useRelativeDates
            result.showIconPreview = other.showIconPreview
            result.calculateAllSizes = other.calculateAllSizes
        case .thumbnails:
            result.thumbnailSize = other.thumbnailSize
        }
        return result
    }

    /// Apply to Subfolders: a subfolder takes exactly the source's own view options, and keeps
    /// its own window size and anything a newer version stored in it.
    func takingViewOptions(of source: FolderViewOverrides) -> FolderViewOverrides {
        var result = source.viewOptions
        result.windowWidth = windowWidth
        result.windowHeight = windowHeight
        result.unknown = unknown
        return result
    }

    /// A pick that changes nothing saves nothing: `self` is `old` after a user's pick. Every
    /// option whose shown value (resolved over `defaults`) the pick leaves as it was goes back
    /// to what `old` held, owned or not. So re-picking the value shown neither pins it (when it
    /// came from the defaults) nor removes it (when the folder owned it), and only the options
    /// that really changed are written. The window size and unknown keys are not view options
    /// and are left as `self` has them.
    func keepingOnlyRealChanges(from old: FolderViewOverrides, defaults: [ViewDefaults]) -> FolderViewOverrides {
        let before = FolderViewSettings(own: old, defaults: defaults)
        let after = FolderViewSettings(own: self, defaults: defaults)
        var result = self
        if after.layout == before.layout { result.layout = old.layout }
        // A key and its direction are one choice.
        if after.sortKey == before.sortKey, after.sortAscending == before.sortAscending {
            result.sortKey = old.sortKey
            result.sortAscending = old.sortAscending
        }
        if after.thumbnailSize == before.thumbnailSize { result.thumbnailSize = old.thumbnailSize }
        if after.textSize == before.textSize { result.textSize = old.textSize }
        if after.iconSize == before.iconSize { result.iconSize = old.iconSize }
        if after.useRelativeDates == before.useRelativeDates { result.useRelativeDates = old.useRelativeDates }
        if after.showIconPreview == before.showIconPreview { result.showIconPreview = old.showIconPreview }
        if after.calculateAllSizes == before.calculateAllSizes { result.calculateAllSizes = old.calculateAllSizes }
        for column in ListColumn.allCases {
            let id = column.rawValue
            var entry = result.columns[id] ?? ColumnOverride()
            if after.column(column)?.isVisible == before.column(column)?.isVisible { entry.visible = old.columns[id]?.visible }
            if after.column(column)?.width == before.column(column)?.width { entry.width = old.columns[id]?.width }
            result.columns[id] = entry
        }
        if after.columns.map(\.column) == before.columns.map(\.column) { result.columnOrder = old.columnOrder }
        return result
    }

    mutating func setColumn(_ column: ListColumn, visible: Bool) {
        columns[column.rawValue, default: ColumnOverride()].visible = visible
    }

    /// Rounded to whole points, as Finder records them.
    mutating func setColumn(_ column: ListColumn, width: Double) {
        columns[column.rawValue, default: ColumnOverride()].width = width.rounded()
    }
}

nonisolated extension FolderViewSettings {
    /// Use as Defaults: `current` (the app's record for `scope`) with every option of `scope`
    /// set to this folder's effective value. Never the layout or a window size, never Name's
    /// width (D9); column ids this version does not know keep their entries and places.
    func asDefaults(_ scope: ViewOptionsScope, over current: FolderViewOverrides) -> FolderViewOverrides {
        var record = current.keeping(scope)
        record.sortKey = sortKey
        record.sortAscending = sortAscending
        switch scope {
        case .list:
            var entries = record.columns.filter { ListColumn(rawValue: $0.key) == nil }
            for setting in columns where setting.column != .name {
                entries[setting.column.rawValue] = ColumnOverride(visible: setting.isVisible, width: setting.width)
            }
            record.columns = entries
            record.columnOrder = Self.order(columns.map(\.column.rawValue), keepingUnknownIDsOf: current.columnOrder)
            record.textSize = textSize
            record.iconSize = iconSize
            record.useRelativeDates = useRelativeDates
            record.showIconPreview = showIconPreview
            record.calculateAllSizes = calculateAllSizes
        case .thumbnails:
            record.thumbnailSize = thumbnailSize
        }
        return record
    }

    /// Whether `scope`'s options differ (Name's width aside, which defaults never hold): Use as
    /// Defaults is enabled only when it would change what folders without choices show.
    func differs(from other: FolderViewSettings, in scope: ViewOptionsScope) -> Bool {
        if sortKey != other.sortKey || sortAscending != other.sortAscending { return true }
        switch scope {
        case .thumbnails:
            return thumbnailSize != other.thumbnailSize
        case .list:
            func withoutNameWidth(_ columns: [ListColumnSettings]) -> [ListColumnSettings] {
                columns.map { setting in
                    var setting = setting
                    if setting.column == .name { setting.width = nil }
                    return setting
                }
            }
            return withoutNameWidth(columns) != withoutNameWidth(other.columns) || textSize != other.textSize
                || iconSize != other.iconSize || useRelativeDates != other.useRelativeDates
                || showIconPreview != other.showIconPreview || calculateAllSizes != other.calculateAllSizes
        }
    }

    /// `known` with the ids of `previous` this version does not know put back after the id
    /// they followed there.
    private static func order(_ known: [String], keepingUnknownIDsOf previous: [String]?) -> [String] {
        guard let previous else { return known }
        var result = known
        var anchor: String?
        for id in previous {
            if result.contains(id) {
                anchor = id
                continue
            }
            guard ListColumn(rawValue: id) == nil else { continue }
            let index = anchor.flatMap { result.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            result.insert(id, at: index)
            anchor = id
        }
        return result
    }
}

extension Comparable {
    nonisolated func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
