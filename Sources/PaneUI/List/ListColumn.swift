import AppCore
import AppKit
import VFS

extension ColumnSpec.Field {
    /// Stable, so that the table can tell its columns and their reused cells apart.
    package var identifier: NSUserInterfaceItemIdentifier {
        let name =
            switch self {
            case .name: "name"
            case .modified: "modified"
            case .size: "size"
            case .kind: "kind"
            case .created: "created"
            case .permissions: "permissions"
            case .owner: "owner"
            case .tags: "tags"
            case .path: "path"
            case .backendSpecific(let key): "backend." + key
            }
        return NSUserInterfaceItemIdentifier(name)
    }

    package var title: String {
        switch self {
        case .name: String(localized: "pane.column.name", bundle: .module)
        case .modified: String(localized: "pane.column.modified", bundle: .module)
        case .size: String(localized: "pane.column.size", bundle: .module)
        case .kind: String(localized: "pane.column.kind", bundle: .module)
        case .created: String(localized: "pane.column.created", bundle: .module)
        case .permissions: String(localized: "pane.column.permissions", bundle: .module)
        case .owner: String(localized: "pane.column.owner", bundle: .module)
        case .tags: String(localized: "pane.column.tags", bundle: .module)
        case .path: String(localized: "pane.column.path", bundle: .module)
        case .backendSpecific(let key): key
        }
    }

    package var defaultWidth: CGFloat {
        switch self {
        case .name, .path: 260
        case .modified, .created: 150
        case .size: 80
        case .kind, .backendSpecific: 110
        case .permissions, .owner, .tags: 90
        }
    }

    /// `nil` for a column that the listing cannot be sorted by.
    package var sortKey: SortKey? {
        switch self {
        case .name: .name
        case .modified: .modified
        case .size: .size
        case .kind: .kind
        case .created: .created
        case .permissions, .owner, .tags, .path, .backendSpecific: nil
        }
    }

    package var alignment: NSTextAlignment {
        self == .size ? .right : .natural
    }
}

/// The text of every column but Kind, from the Entry alone.
@MainActor
package final class ListText {
    private let now: () -> Date
    private let calendar: Calendar
    private let timeZone: TimeZone
    private let dateAndTime: Date.FormatStyle
    private let dateOnly: Date.FormatStyle
    private let timeOnly: Date.FormatStyle
    private let size: ByteCountFormatStyle
    private let missing = String(localized: "pane.value.missing", bundle: .module)

    package init(locale: Locale = .current, timeZone: TimeZone = .current, now: @escaping () -> Date = Date.init) {
        self.now = now
        self.timeZone = timeZone
        var calendar = locale.calendar
        calendar.timeZone = timeZone
        self.calendar = calendar
        func style(_ date: Date.FormatStyle.DateStyle, _ time: Date.FormatStyle.TimeStyle) -> Date.FormatStyle {
            Date.FormatStyle(date: date, time: time, locale: locale, calendar: calendar, timeZone: timeZone)
        }
        dateAndTime = style(.abbreviated, .shortened)
        dateOnly = style(.abbreviated, .omitted)
        timeOnly = style(.omitted, .shortened)
        size = ByteCountFormatStyle(style: .file, locale: locale)
    }

    /// "" for `.kind` and `.tags`, which are not made from the Entry alone.
    package func text(for field: ColumnSpec.Field, of entry: Entry) -> String {
        switch field {
        case .name: entry.name.display
        case .modified: text(for: entry.modified)
        case .created: text(for: entry.created)
        case .size:
            // A directory has no size of its own to show, a package neither: sorting treats them so.
            entry.kind == .directory ? missing : entry.size.map { Int64(clamping: $0).formatted(size) } ?? missing
        case .permissions: entry.permissions.map { Self.text(forMode: $0.mode) } ?? missing
        case .owner: entry.permissions?.owner ?? missing
        case .backendSpecific(let key): entry.backendSpecific[key] ?? missing
        case .path: entry.name.resultPath?.parent?.typed ?? missing
        case .kind, .tags: ""
        }
    }

    /// Relative words are not left to Foundation, whose formatters read the current date themselves.
    private func text(for timestamp: Timestamp?) -> String {
        guard let timestamp else { return missing }
        let hasTime = timestamp.precision != .day
        let date = timestamp.shownDate(in: timeZone)
        let today = now()
        if calendar.isDate(date, inSameDayAs: today) {
            return hasTime
                ? String(
                    localized: "pane.date.todayAt", defaultValue: "Today at \(date.formatted(timeOnly))",
                    bundle: .module)
                : String(localized: "pane.date.today", bundle: .module)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return hasTime
                ? String(
                    localized: "pane.date.yesterdayAt", defaultValue: "Yesterday at \(date.formatted(timeOnly))",
                    bundle: .module)
                : String(localized: "pane.date.yesterday", bundle: .module)
        }
        return date.formatted(hasTime ? dateAndTime : dateOnly)
    }

    private static func text(forMode mode: UInt16) -> String {
        String("rwxrwxrwx".enumerated().map { index, letter in mode & (0o400 >> index) == 0 ? "-" : letter })
    }
}

extension Timestamp {
    /// The date to format in `timeZone`. For a timestamp that is known only to the day it is noon of that day there: such
    /// a one is midnight in the zone of the server, which it does not name, and the user's zone must not make it another
    /// day. Right for servers from UTC-10 to UTC+13; the few zones outside have the same midnights as a zone inside, a day
    /// apart.
    package func shownDate(in timeZone: TimeZone) -> Date {
        guard precision == .day else { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
        let days = (Double(seconds + 13 * 3_600) / 86_400).rounded(.down)
        let noon = Date(timeIntervalSince1970: days * 86_400 + 43_200)
        return noon - TimeInterval(timeZone.secondsFromGMT(for: noon))
    }
}
