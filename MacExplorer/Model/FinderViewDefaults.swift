import Foundation

/// Finder's own default view options (`StandardViewSettings`, what Finder's "Use as Defaults"
/// records) as the lowest defaults layer, under the app's own defaults.
///
/// Read at every launch and never copied: copying them once would write settings without a
/// user action, and reading them keeps the app in step with Finder until the user picks the
/// app's own defaults. Nothing is ever written to Finder's preferences.
nonisolated enum FinderViewDefaults {
    /// Whether Finder's default sort is imported (Q1, D20). Off permanently: the developer chose
    /// Name A→Z as the default sort (Q1, answered 2026-12-05), so Finder's sort is the one list
    /// default not imported. The switch and its test are kept only so it can be flipped
    /// deliberately later.
    static let importsSort = false

    static func read() -> ViewDefaults {
        let value = CFPreferencesCopyAppValue("StandardViewSettings" as CFString, "com.apple.finder" as CFString)
        guard let standard = value as? [String: Any] else { return ViewDefaults() }
        return parse(standard)
    }

    /// `standard` is Finder's `StandardViewSettings` dictionary.
    static func parse(_ standard: [String: Any], importsSort: Bool = importsSort) -> ViewDefaults {
        var defaults = ViewDefaults()
        let list =
            standard["ExtendedListViewSettingsV2"] as? [String: Any]
            ?? standard["ExtendedListViewSettings"] as? [String: Any]
            ?? standard["ListViewSettings"] as? [String: Any]
        if let list { defaults.list = parseList(list, importsSort: importsSort) }

        // Only the icon view's arrangement, as the thumbnails' default sort. Its icon size is
        // not a thumbnail size, and "none" or "grid" are not sorts.
        if importsSort, let icons = standard["IconViewSettings"] as? [String: Any],
            let arrangement = icons["arrangeBy"] as? String, let key = SortKey(rawValue: arrangement)
        {
            defaults.thumbnails.sortKey = key
        }
        return defaults
    }

    private static func parseList(_ list: [String: Any], importsSort: Bool) -> FolderViewOverrides {
        var overrides = FolderViewOverrides()
        // Newer records list the columns in order; the older one keys them by id with an index.
        var records: [(id: String, info: [String: Any])] = []
        if let array = list["columns"] as? [[String: Any]] {
            records = array.compactMap { info in (info["identifier"] as? String).map { ($0, info) } }
        } else if let dictionary = list["columns"] as? [String: [String: Any]] {
            records = dictionary.map { ($0.key, $0.value) }
                .sorted { (number($0.info["index"]) ?? 0, $0.id) < (number($1.info["index"]) ?? 0, $1.id) }
        }
        // Tags, iCloud and sharing columns are not in this app.
        records = records.filter { ListColumn(rawValue: $0.id) != nil }
        for record in records where record.id != ListColumn.name.rawValue {
            // Never Name's width: it fills the window, whose width differs (D9).
            overrides.columns[record.id] = ColumnOverride(
                visible: bool(record.info["visible"]), width: number(record.info["width"]))
        }
        if !records.isEmpty { overrides.columnOrder = records.map(\.id) }

        if importsSort, let column = list["sortColumn"] as? String, let key = SortKey(rawValue: column) {
            overrides.sortKey = key
            overrides.sortAscending = records.first { $0.id == column }.flatMap { bool($0.info["ascending"]) }
        }
        overrides.textSize = number(list["textSize"]).map { Int($0.rounded()) }
        overrides.iconSize = number(list["iconSize"]).map { Int($0.rounded()) }
        overrides.useRelativeDates = bool(list["useRelativeDates"])
        overrides.showIconPreview = bool(list["showIconPreview"])
        overrides.calculateAllSizes = bool(list["calculateAllSizes"])
        return overrides
    }

    /// Booleans as numbers or as the strings "1", "yes" and "true", as Finder's preferences
    /// may hold either.
    private static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let number as NSNumber: number.boolValue
        case let string as String: ["1", "yes", "true"].contains(string.lowercased())
        default: nil
        }
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue.isFinite ? number.doubleValue : nil
        case let string as String: Double(string)
        default: nil
        }
    }
}
