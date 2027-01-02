import AppCore
import EngineProtocol
import Foundation
import VFS

/// What one row of the preview shows. The cells render it and decide nothing.
public struct SyncPreviewRowContent: Equatable, Sendable {
    /// `mixed` is a folder in which the user has turned something off.
    public enum Check: Equatable, Sendable { case on, off, mixed }

    /// The colour of the action (design-spec.md section 4.3).
    public enum Tone: Equatable, Sendable { case copy, update, delete, conflict, same }

    public struct Side: Equatable, Sendable {
        public var symbol: String
        public var name: String
        /// Of a folder that is on one side only, what is in it. Empty when unknown.
        public var size: String
        public var date: String
    }

    public var depth: Int
    public var isExpandable: Bool
    public var isExpanded: Bool
    public var check: Check
    public var canCheck: Bool
    public var left: Side?
    public var right: Side?
    public var actionTitle: String
    public var actionSymbol: String
    public var tone: Tone
    /// What the pop-up offers; empty when there is nothing to choose.
    public var choices: [SyncPlanEntry.Action]
    public var isChanged: Bool
    public var reason: String
    public var accessibilityLabel: String
}

/// Makes the values of the rows of one preview.
@MainActor public final class SyncPreviewRows {
    let preview: SyncPreview
    private let size: ByteCountFormatStyle
    private let date: (Timestamp) -> String
    private let locale: Locale
    /// The folders with something in them that would be done, and those with something that the user has turned off.
    private var folders: (included: Set<[FileName]>, turnedOff: Set<[FileName]>)?

    public init(preview: SyncPreview, locale: Locale = .current, date: @escaping (Timestamp) -> String) {
        self.preview = preview
        self.locale = locale
        self.date = date
        size = ByteCountFormatStyle(style: .file, locale: locale)
    }

    /// An action has changed, so what is in the folders has.
    func actionsChanged() {
        folders = nil
    }

    public func content(of row: SyncPreview.Row) -> SyncPreviewRowContent {
        let entry = preview.entry(row.id)
        let isChanged = preview.isOverridden(row.id)
        let isPair = entry.left?.kind == .directory && entry.right?.kind == .directory
        let allowed = preview.allowedActions(row.id)

        var check: SyncPreviewRowContent.Check = entry.action == .skip ? .off : .on
        var canCheck = (entry.action != .skip || isChanged) && !preview.isCopiedWithFolder(row.id)
        if entry.action == .skip, isPair || row.isExpandable {
            let folders = folderStates()
            let isIncluded = folders.included.contains(entry.relativePath)
            let isTurnedOff = folders.turnedOff.contains(entry.relativePath)
            if isIncluded { check = isTurnedOff ? .mixed : .on }
            canCheck = canCheck || isIncluded || isTurnedOff
        }

        let choices = allowed.contains { $0 != .skip } ? allowed : []
        let (title, symbol, tone) = action(of: entry, isFolderWithChoices: isPair && !choices.isEmpty)
        let left = entry.left.map { side($0, name: entry.relativePath.last, in: entry) }
        let right = entry.right.map { side($0, name: (entry.rightPath ?? entry.relativePath).last, in: entry) }
        let reason = SyncTexts.reason(entry.reason) ?? SyncTexts.difference(entry.difference, error: entry.error)
        return SyncPreviewRowContent(
            depth: row.depth, isExpandable: row.isExpandable, isExpanded: row.isExpanded, check: check,
            canCheck: canCheck, left: left, right: right, actionTitle: title, actionSymbol: symbol, tone: tone,
            choices: choices, isChanged: isChanged, reason: reason,
            accessibilityLabel: label(
                name: left?.name ?? right?.name ?? "", action: title, isChanged: isChanged, reason: reason))
    }

    private func folderStates() -> (included: Set<[FileName]>, turnedOff: Set<[FileName]>) {
        if let folders { return folders }
        var states = (included: Set<[FileName]>(), turnedOff: Set<[FileName]>())
        func mark(_ path: [FileName], in set: inout Set<[FileName]>) {
            var folder = path.dropLast()
            // What is above a folder that is there already is there too.
            while !folder.isEmpty, set.insert(Array(folder)).inserted { folder = folder.dropLast() }
        }
        for id in 0..<preview.count(.all) {
            let entry = preview.entry(id)
            if entry.action != .skip {
                mark(entry.relativePath, in: &states.included)
            } else if preview.isOverridden(id) {
                mark(entry.relativePath, in: &states.turnedOff)
            }
        }
        folders = states
        return states
    }

    private func action(of entry: SyncPlanEntry, isFolderWithChoices: Bool) -> (
        String, String, SyncPreviewRowContent.Tone
    ) {
        func text(_ key: StaticString, _ value: String.LocalizationValue) -> String { SyncTexts.text(key, value) }
        switch entry.action {
        case .copyToRight, .copyToLeft:
            let symbol = entry.action == .copyToRight ? "arrow.right" : "arrow.left"
            let destination = entry.action == .copyToRight ? entry.right : entry.left
            if entry.difference == .typeMismatch { return (text("sync.action.replace", "Replace"), symbol, .delete) }
            if destination != nil { return (text("sync.action.update", "Update"), symbol, .update) }
            return (text("sync.action.copy", "Copy"), symbol, .copy)
        case .deleteLeft: return (SyncTexts.choice(entry.action), "trash", .delete)
        case .deleteRight: return (SyncTexts.choice(entry.action), "trash", .delete)
        case .skip:
            if entry.difference == .unreadable {
                return (text("sync.action.unreadable", "Unreadable"), "exclamationmark.triangle", .conflict)
            }
            if entry.isConflict {
                return (text("sync.action.conflict", "Conflict"), "exclamationmark.triangle", .conflict)
            }
            // A folder of both sides has no action of its own: the pop-up is for what is in it.
            if isFolderWithChoices { return (text("sync.action.contents", "Contents"), "folder", .same) }
            if entry.difference == .identical { return (text("sync.action.same", "Same"), "equal", .same) }
            return (SyncTexts.choice(.skip), "minus", .same)
        }
    }

    private func side(_ item: Entry, name: FileName?, in entry: SyncPlanEntry) -> SyncPreviewRowContent.Side {
        let symbol =
            switch item.kind {
            case .directory: "folder"
            case .file: "doc"
            case .symlink: "arrow.up.forward.square"
            case .other: "questionmark.square"
            }
        var shownSize = ""
        if item.kind == .directory {
            if let contents = entry.contents {
                let bytes = Int64(clamping: contents.bytes).formatted(size)
                shownSize = String(
                    localized: "sync.folder.summary \(contents.items) \(bytes)", bundle: .module, locale: locale)
            }
        } else if let bytes = item.size {
            shownSize = Int64(clamping: bytes).formatted(size)
        }
        return SyncPreviewRowContent.Side(
            symbol: symbol, name: VisibleName.isolated(name?.display ?? item.name.display), size: shownSize,
            date: item.modified.map(date) ?? "")
    }

    private func label(name: String, action: String, isChanged: Bool, reason: String) -> String {
        isChanged
            ? String(localized: "sync.row.changed \(name) \(action) \(reason)", bundle: .module, locale: locale)
            : String(localized: "sync.row \(name) \(action) \(reason)", bundle: .module, locale: locale)
    }
}
