import Foundation

/// What a folder's or package's Size cell shows (§4.8): the logical total, or "--", with a
/// tooltip saying what the total leaves out, or why there is none.
///
/// A stale total (being computed again, or waiting for the changes made since it was last
/// watched) shows as it is, unmarked: Finder keeps the previous value too. A partial total is
/// unmarked as well; only its tooltip says what is not included.
enum SizeCellContent {
    static func content(
        for state: SizeState, locations: ProtectedLocations, locale: Locale = .autoupdatingCurrent
    ) -> CellContent {
        switch state {
        case .unknown, .computing:
            return .dash
        case .ready(let size, _):
            return CellContent(
                FileSizeText.string(size.logical), toolTip: leftOut(size.exclusions, locations: locations, locale: locale))
        case .unavailable(let reason):
            return CellContent(CellContent.dash.text, toolTip: toolTip(reason, locale: locale))
        }
    }

    /// Why there is no total.
    static func toolTip(_ reason: SizeUnavailable, locale: Locale = .autoupdatingCurrent) -> String {
        switch reason {
        case .notGranted(let root) where root.kind == .guarded:
            // `~/Library`, `/private/var/folders`: not protected by macOS themselves.
            localized("Open this folder to include its size.", locale: locale)
        case .notGranted(let root) where root.kind == .prompting:
            localized("macOS protects this folder. Open it to include its size.", locale: locale)
        case .notGranted, .protectedData:
            localized("macOS protects other apps’ data.", locale: locale)
        case .unreadable:
            localized("You don’t have permission to read this folder.", locale: locale)
        case .tooLarge:
            localized("Too large to calculate on a network volume.", locale: locale)
        }
    }

    /// One line per kind of thing a total leaves out, or nil when it leaves out nothing:
    /// - the protected and guarded places the user has not opened in this session (they are
    ///   counted once opened), then those macOS never lets the app read, each by its display
    ///   name from the table (never read from the disk), joined as the locale joins a list;
    /// - folders that could not be read;
    /// - cloud placeholders, never downloaded to be counted.
    ///
    /// Entries the kernel could not describe (`entryErrors`) have no line of their own: the
    /// design gives them none, and they are rare (a listing cut short, the depth cap).
    static func leftOut(_ exclusions: Exclusions, locations: ProtectedLocations, locale: Locale = .autoupdatingCurrent)
        -> String?
    {
        guard !exclusions.isEmpty else { return nil }
        var untilOpened: [String] = []
        var protected: [String] = []
        for path in exclusions.skippedRoots {
            let root = locations.root(containing: path)
            let name = root?.displayName ?? (path as NSString).lastPathComponent
            switch root?.kind {
            case .appData?, .silent?: protected.append(name)
            case .prompting?, .guarded?, nil: untilOpened.append(name)
            }
        }
        var lines: [String] = []
        if !untilOpened.isEmpty {
            let names = list(untilOpened, locale: locale)
            lines.append(localized("Not included until you open them: \(names)", locale: locale))
        }
        if !protected.isEmpty {
            let names = list(protected, locale: locale)
            lines.append(localized("Not included because macOS protects them: \(names)", locale: locale))
        }
        if exclusions.unreadableFolders > 0 {
            lines.append(localized("\(exclusions.unreadableFolders) folders couldn’t be read.", locale: locale))
        }
        if exclusions.placeholderFolders > 0 {
            lines.append(
                localized("\(exclusions.placeholderFolders) folders that aren’t downloaded aren’t included.", locale: locale))
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// "Library, Desktop and Documents" / "Bibliothèque, Bureau et Documents".
    private static func list(_ names: [String], locale: Locale) -> String {
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    /// A string of the catalog in `locale`'s language (tests check the French wording).
    private static func localized(_ resource: LocalizedStringResource, locale: Locale) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }
}
