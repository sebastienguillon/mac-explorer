import AppKit

/// Formats the list's date cells as Finder does: each column picks the longest format that
/// fits its width, with relative day names ("aujourd’hui", "Today") while "Use relative dates"
/// is on, and "--" for dates that are missing or meaningless.
///
/// One per list: its columns' widths and the folder's options decide which formatter is used,
/// and the formatters are rebuilt when the user changes the system's locale.
final class DateColumnFormatter {
    /// From the widest to the narrowest. Finder narrows a date column's format in this order.
    enum Tier: Int, CaseIterable {
        case longDateShortTime
        case mediumDateShortTime
        case shortDateShortTime
        case shortDate

        fileprivate var styles: (date: DateFormatter.Style, time: DateFormatter.Style) {
            switch self {
            case .longDateShortTime: (.long, .short)
            case .mediumDateShortTime: (.medium, .short)
            case .shortDateShortTime: (.short, .short)
            case .shortDate: (.short, .none)
            }
        }
    }

    /// Q2: Finder never sets a formatting context, so French relative days are lowercase
    /// ("aujourd’hui à 09:47"). Set to true to capitalise them ("Aujourd’hui à 09:47").
    static let capitalizesRelativeDays = false

    /// What the column needs around its text: the cell's margins and the label's own insets.
    /// A tier fits when its sample plus this is no wider than the column.
    static let horizontalPadding: CGFloat = 6

    /// Any date on or before this (the zero HFS date, 1904-01-01 00:00 UTC) is shown as "--", as
    /// Finder does: it is what an unset date reads as on some volumes.
    private static let zeroHFSDate = Date(timeIntervalSince1970: -2_082_844_800)

    let locale: Locale
    var useRelativeDates: Bool
    private var formatters: [Tier: (absolute: DateFormatter, relative: DateFormatter)] = [:]
    private var timeOnly = DateFormatter()
    private var calendar = Calendar.autoupdatingCurrent
    /// The widest sample of each tier, measured once per font.
    private var sampleWidths: [CGFloat: [Tier: CGFloat]] = [:]

    init(locale: Locale = .autoupdatingCurrent, useRelativeDates: Bool = true) {
        self.locale = locale
        self.useRelativeDates = useRelativeDates
        rebuild()
    }

    /// Formatters keep the patterns of the locale and time zone they were made with: called when
    /// the user changes the system's language, region, or time zone.
    func rebuild() {
        var cal = Calendar.autoupdatingCurrent
        cal.locale = locale
        cal.timeZone = .autoupdatingCurrent
        calendar = cal
        formatters = [:]
        for tier in Tier.allCases {
            formatters[tier] = (make(tier, relative: false), make(tier, relative: true))
        }
        let time = DateFormatter()
        time.locale = locale
        time.timeZone = .autoupdatingCurrent
        time.dateStyle = .none
        time.timeStyle = .short
        timeOnly = time
        sampleWidths = [:]
    }

    private func make(_ tier: Tier, relative: Bool) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateStyle = tier.styles.date
        formatter.timeStyle = tier.styles.time
        formatter.doesRelativeDateFormatting = relative
        if relative && Self.capitalizesRelativeDays { formatter.formattingContext = .beginningOfSentence }
        return formatter
    }

    /// The text of a date cell. "--" for a missing date, `distantPast`/`distantFuture`, and any
    /// date on or before the zero HFS date.
    func string(from date: Date?, tier: Tier) -> String {
        guard let date, Self.isShown(date) else { return "--" }
        guard let pair = formatters[tier] else { return "--" }
        if useRelativeDates {
            // Finder's narrowest format shows only the time for today ("09:47").
            if tier == .shortDate, calendar.isDateInToday(date) { return timeOnly.string(from: date) }
            return pair.relative.string(from: date)
        }
        return pair.absolute.string(from: date)
    }

    static func isShown(_ date: Date) -> Bool {
        date != .distantPast && date != .distantFuture && date > zeroHFSDate
    }

    /// The longest tier whose sample (2026-09-28 23:58, the widest day and time in most
    /// locales) fits `width` in `font`. The narrowest when none does.
    func tier(fitting width: CGFloat, font: NSFont) -> Tier {
        let widths = sampleWidths(for: font)
        return Tier.allCases.first { (widths[$0] ?? .infinity) + Self.horizontalPadding <= width } ?? .shortDate
    }

    private func sampleWidths(for font: NSFont) -> [Tier: CGFloat] {
        if let known = sampleWidths[font.pointSize] { return known }
        let sample =
            calendar.date(from: DateComponents(year: 2026, month: 9, day: 28, hour: 23, minute: 58)) ?? Date()
        var widths: [Tier: CGFloat] = [:]
        for tier in Tier.allCases {
            guard let formatter = formatters[tier]?.absolute else { continue }
            let text = formatter.string(from: sample) as NSString
            widths[tier] = ceil(text.size(withAttributes: [.font: font]).width)
        }
        sampleWidths[font.pointSize] = widths
        return widths
    }
}
