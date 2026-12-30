import EngineProtocol
import Foundation
import UniformTypeIdentifiers
import VFS

/// What the conflict sheet and the resume sheet say and offer (design-spec.md sections 12.3 and 12.4, transfers.md
/// section 9). Made from the question alone; nothing is read from disk.
struct ConflictSheetContent: Equatable {
    struct Choice: Equatable, Identifiable {
        let decision: ConflictDecision
        let title: String
        let isEnabled: Bool
        /// Asks once more inside the sheet before it answers.
        let needsConfirmation: Bool
        var id: ConflictDecision { decision }
    }

    /// One of the two sides.
    struct Card: Equatable {
        let heading: String
        /// In full; the view cuts it in the middle.
        let name: String
        let size: String?
        let date: String?
        /// "newer" and "larger".
        let labels: [String]
        /// Why there are no size and date.
        let missing: String?
        /// The file on this Mac, for its own icon.
        let file: URL?
        /// For the icon that is shown until then, and for files that are elsewhere.
        let type: UTType
    }

    /// The step before a choice that removes something.
    struct Confirmation: Equatable {
        let decision: ConflictDecision
        let title: String
        let text: String
        /// Shown as well if the answer is for all conflicts of the kind.
        let applyToAllText: String
        let confirmTitle: String
        let backTitle: String
    }

    let title: String
    let subtitle: String?
    let sourceCard: Card
    let destinationCard: Card
    let notes: [String]
    /// Nil without a checkbox.
    let applyToAllTitle: String?
    let choices: [Choice]
    let defaultDecision: ConflictDecision?
    let confirmation: Confirmation?

    init(_ conflict: Conflict, job: Job?, remaining: Int, locale: Locale = .current) {
        let text = Texts(locale: locale)
        let kind = conflict.kind
        let isPartial = kind == .partialExists && !conflict.isAboutOldFile
        let isOldFile = kind == .partialExists && conflict.isAboutOldFile
        let source = conflict.source
        let destination = conflict.destination

        // The destination of the question has the final name, never the temporary one.
        let name =
            conflict.destinationLocation?.path.components.last?.display ?? source?.name.display
            ?? destination?.name.display ?? ""
        let folder = conflict.destinationLocation?.path.parent ?? job?.destinationDirectory?.path
        let shown = VisibleName.isolated(name)
        let folderName = folder.map { VisibleName.isolated($0.components.last?.display ?? "/") }

        let identical =
            kind == .fileExists && source?.kind == .file && destination?.kind == .file && source?.size != nil
            && source?.size == destination?.size
            && TimeOrder(of: source?.modified, comparedTo: destination?.modified) == .equal

        title =
            switch kind {
            case .fileExists, .directoryExists, .typeMismatch:
                if let folderName {
                    text("conflict.title.exists \(shown) \(folderName)")
                } else {
                    text("conflict.title.existsSomewhere \(shown)")
                }
            case .caseCollision: text("conflict.title.case \(shown)")
            case .partialExists:
                isOldFile ? text("conflict.title.oldFile \(shown)") : text("conflict.title.resume \(shown)")
            case .remoteChanged: text("conflict.title.remoteChanged \(shown)")
            }

        subtitle = folder.map { folder in
            let path = VisibleName.isolated("/" + folder.components.map(\.display).joined(separator: "/"))
            return switch job?.spec.operation {
            case .copy: text("conflict.subtitle.copy \(path)")
            case .move: text("conflict.subtitle.move \(path)")
            default: text("conflict.subtitle.other \(path)")
            }
        }

        var notes: [String] = []
        if identical { notes.append(text("conflict.note.identical")) }
        if kind == .caseCollision { notes.append(text("conflict.note.case")) }
        if isPartial {
            let folderName = folderName ?? VisibleName.isolated("/")
            if let part = destination?.size, let whole = source?.size {
                notes.append(
                    text("conflict.note.partialSizes \(text.bytes(part)) \(text.bytes(whole)) \(folderName)"))
            } else {
                notes.append(text("conflict.note.partial \(folderName)"))
            }
            if !conflict.canResume { notes.append(text("conflict.note.cannotResume")) }
        }
        if isOldFile {
            let oldName = VisibleName.isolated(destination?.name.display ?? name)
            notes.append(text("conflict.note.oldFile \(oldName) \(shown)"))
        }
        self.notes = notes

        let headings: (String, String) =
            if isPartial {
                (text("conflict.card.original"), text("conflict.card.partial"))
            } else if isOldFile {
                (text("conflict.card.source"), text("conflict.card.inTheWay"))
            } else if kind == .remoteChanged {
                (text("conflict.card.yours"), text("conflict.card.server"))
            } else {
                (text("conflict.card.source"), text("conflict.card.destination"))
            }
        // The size and date of partial data say nothing about which version is the newer or the larger one.
        let order = isPartial ? .undetermined : TimeOrder(of: source?.modified, comparedTo: destination?.modified)
        func labels(_ entry: Entry?, _ other: Entry?, isNewer: Bool) -> [String] {
            var labels: [String] = []
            if isNewer { labels.append(text("conflict.label.newer")) }
            if !isPartial, entry?.kind == .file, other?.kind == .file, let size = entry?.size,
                let otherSize = other?.size, size > otherSize
            {
                labels.append(text("conflict.label.larger"))
            }
            return labels
        }
        func card(_ heading: String, _ name: String, _ entry: Entry?, _ labels: [String], at location: Location?)
            -> Card
        {
            let gone = kind == .remoteChanged && entry == nil && heading == headings.1
            return Card(
                heading: heading, name: VisibleName.escaped(name),
                size: entry.flatMap { entry in
                    entry.kind == .directory ? text("conflict.size.folder") : entry.size.map(text.bytes)
                },
                date: entry?.modified.map(text.date), labels: labels,
                missing: gone
                    ? text("conflict.card.gone") : entry == nil ? text("conflict.card.unknown") : nil,
                file: location.flatMap { Self.fileURL($0, isDirectory: entry?.kind == .directory) },
                type: Self.type(of: name, entry))
        }
        sourceCard = card(
            headings.0, source?.name.display ?? name, source, labels(source, destination, isNewer: order == .newer),
            at: source == nil ? nil : conflict.sourceLocation)
        // The entry can have another name than the item: the temporary one, or an old file's.
        let existing = destination.flatMap { entry in
            conflict.destinationLocation.flatMap { location in
                (try? location.path.parent?.appending(entry.name)).map {
                    Location(fileSystem: location.fileSystem, path: $0)
                }
            }
        }
        destinationCard = card(
            headings.1, isPartial ? name : destination?.name.display ?? name, destination,
            labels(destination, source, isNewer: order == .older), at: existing)

        func choice(
            _ decision: ConflictDecision, _ title: String, enabled: Bool = true, confirm: Bool = false
        ) -> Choice {
            Choice(decision: decision, title: title, isEnabled: enabled, needsConfirmation: confirm)
        }
        let stop = choice(.stop, text("conflict.choice.stop"))
        let skip = choice(.skip, text("conflict.choice.skip"))
        let keepBoth = choice(.keepBoth, text("conflict.choice.keepBoth"))
        // Onto a folder it removes all that is in it.
        let replacesFolder = destination?.kind == .directory || destination == nil && source?.kind != .directory
        switch kind {
        case .fileExists:
            choices = [stop, skip, keepBoth, choice(.replace, text("conflict.choice.replace"))]
            defaultDecision = identical ? .skip : .keepBoth
        case .directoryExists:
            choices = [
                stop, skip, keepBoth, choice(.merge, text("conflict.choice.merge")),
                choice(.replaceFolder, text("conflict.choice.replaceFolder"), confirm: true),
            ]
            defaultDecision = .merge
        case .typeMismatch:
            choices = [
                stop, skip, keepBoth, choice(.replace, text("conflict.choice.replace"), confirm: replacesFolder),
            ]
            defaultDecision = .keepBoth
        case .caseCollision:
            choices = [stop, skip, keepBoth]
            defaultDecision = .keepBoth
        case .partialExists where conflict.isAboutOldFile:
            choices = [skip, choice(.startOver, text("conflict.choice.deleteOld"), confirm: true)]
            defaultDecision = .skip
        case .partialExists:
            choices = [
                skip, choice(.startOver, text("conflict.choice.startOver")),
                choice(.resume, text("conflict.choice.resume"), enabled: conflict.canResume),
            ]
            defaultDecision = conflict.canResume ? .resume : .skip
        case .remoteChanged:
            choices = [
                choice(.replace, text("conflict.choice.overwrite")),
                choice(.skip, text("conflict.choice.discardMine")),
            ]
            defaultDecision = nil
        }

        confirmation = choices.first(where: \.needsConfirmation).map { choice in
            if isOldFile {
                let oldName = VisibleName.isolated(destination?.name.display ?? name)
                return Confirmation(
                    decision: choice.decision, title: text("conflict.confirm.oldFile.title \(oldName)"),
                    text: text("conflict.confirm.oldFile.text"), applyToAllText: "",
                    confirmTitle: text("conflict.confirm.oldFile.button"), backTitle: text("conflict.confirm.back"))
            }
            return Confirmation(
                decision: choice.decision, title: text("conflict.confirm.folder.title \(shown)"),
                text: text("conflict.confirm.folder.text"),
                applyToAllText: text("conflict.confirm.folder.applyToAll"),
                confirmTitle: choice.decision == .replaceFolder
                    ? text("conflict.confirm.folder.button") : text("conflict.choice.replace"),
                backTitle: text("conflict.confirm.back"))
        }

        let hasMore =
            job.map { !$0.counters.expansionComplete || $0.counters.itemsTotal > 1 } ?? true
        applyToAllTitle =
            isOldFile || kind == .remoteChanged || !(hasMore || remaining > 0)
            ? nil
            : remaining > 0
                ? text("conflict.applyToAll.remaining \(remaining)") : text("conflict.applyToAll.further")
    }

    /// Esc.
    static func laterTitle(_ locale: Locale = .current) -> String {
        Texts(locale: locale)("conflict.later")
    }

    static func optionsTitle(_ locale: Locale = .current) -> String {
        Texts(locale: locale)("conflict.options")
    }

    /// Made from the bytes, because a name need not be valid UTF-8. Nil for what is not on this Mac.
    private static func fileURL(_ location: Location, isDirectory: Bool) -> URL? {
        guard location.fileSystem == .local else { return nil }
        var path = Data()
        for component in location.path.components {
            path.append(UInt8(ascii: "/"))
            path.append(component.raw)
        }
        return path.withUnsafeBytes { bytes in
            CFURLCreateFromFileSystemRepresentation(
                nil, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, isDirectory) as URL?
        }
    }

    private static func type(of name: String, _ entry: Entry?) -> UTType {
        let isDirectory = entry?.kind == .directory
        if isDirectory, entry?.isPackage != true { return .folder }
        let pathExtension = (name as NSString).pathExtension
        return UTType(filenameExtension: pathExtension, conformingTo: isDirectory ? .directory : .data) ?? .data
    }
}

/// The strings of the module's catalogue in one locale.
private struct Texts {
    let locale: Locale

    func callAsFunction(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: .module, locale: locale)
    }

    /// The exact size.
    func bytes(_ count: UInt64) -> String {
        self("conflict.size.bytes \(Int64(clamping: count))")
    }

    /// No more precise than the timestamp.
    func date(_ time: Timestamp) -> String {
        let shown: Date.FormatStyle.TimeStyle =
            switch time.precision {
            case .day: .omitted
            case .minute: .shortened
            case .second, .nanosecond: .standard
            }
        return Date(timeIntervalSince1970: TimeInterval(time.seconds))
            .formatted(Date.FormatStyle(date: .abbreviated, time: shown, locale: locale))
    }
}

extension Job {
    /// Where a copy or a move goes.
    fileprivate var destinationDirectory: Location? {
        switch spec.operation {
        case .copy(_, let destination), .move(_, let destination): destination
        default: nil
        }
    }
}
