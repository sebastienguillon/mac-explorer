import AppKit

/// What the list shows of a folder's settings: its columns and how its rows look. The sort and
/// the layout are applied separately.
nonisolated struct ListAppearance: Equatable, Sendable {
    /// Every column, in display order, Name first.
    var columns: [ListColumnSettings]
    var textSize: Int
    var iconSize: Int
    var useRelativeDates: Bool
    var showIconPreview: Bool

    init(_ settings: FolderViewSettings) {
        columns = settings.columns
        textSize = settings.textSize
        iconSize = settings.iconSize
        useRelativeDates = settings.useRelativeDates
        showIconPreview = settings.showIconPreview
    }

    func column(_ column: ListColumn) -> ListColumnSettings? {
        columns.first { $0.column == column }
    }

    /// Height of a label in the system font at each text size, as AppKit lays it out
    /// (`NSTextField.fittingSize`, measured on macOS 27.2).
    private static let labelHeights: [Int: Int] = [10: 13, 11: 14, 12: 15, 13: 16, 14: 17, 15: 19, 16: 19]

    /// Room for the icon or the text, whichever is taller, plus Finder's padding: 13-pt text
    /// with 16-pt icons gives 22, step 1's height.
    static func rowHeight(textSize: Int, iconSize: Int) -> CGFloat {
        let label = labelHeights[textSize.clamped(to: FolderViewSettings.textSizeRange)] ?? 16
        return CGFloat(max(iconSize, label) + 6)
    }

    var rowHeight: CGFloat { Self.rowHeight(textSize: textSize, iconSize: iconSize) }
}

/// The text of one list cell, with its tooltip.
struct CellContent: Equatable {
    var text: String
    var toolTip: String?

    init(_ text: String, toolTip: String? = nil) {
        self.text = text
        self.toolTip = toolTip
    }

    /// Finder's mark for a value that is missing or not known.
    static let dash = CellContent("--")
    static let empty = CellContent("")
}

extension ListColumn {
    /// The header title, as Finder's list titles it. Also the title of the column's item in
    /// the header menu, which AppKit builds from the columns.
    var title: String { String(localized: titleResource) }

    /// The title in the catalog's source language. Scripts name columns in English.
    var sourceTitle: String { titleResource.key }

    private var titleResource: LocalizedStringResource {
        switch self {
        case .name: "Name"
        case .dateModified: "Date Modified"
        case .dateCreated: "Date Created"
        case .dateLastOpened: "Date Last Opened"
        case .dateAdded: "Date Added"
        case .size: "Size"
        case .kind: "Kind"
        case .version: "Version"
        case .comments: "Comments"
        }
    }

    /// Sizes line up on their units, as in Finder; everything else reads from the leading edge.
    var alignment: NSTextAlignment { self == .size ? .right : .natural }

    var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
}

/// File sizes as Finder writes them: decimal units, and zero spelled out in bytes ("Zéro octet",
/// "Zero bytes"). Allowing every unit (`.useAll`, step 1) gave "Zéro ko".
enum FileSizeText {
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB, .usePB]
        return formatter
    }()

    static func string(_ bytes: Int64) -> String {
        formatter.string(fromByteCount: bytes)
    }
}
