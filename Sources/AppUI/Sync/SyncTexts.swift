import AppCore
import EngineProtocol
import PaneUI
import SwiftUI
import VFS

/// The texts of the sync window (design-spec.md section 13). Those of the rows are in `SyncTexts` of PaneUI.
enum SyncWindowTexts {
    static func text(_ key: String.LocalizationValue) -> String { String(localized: key, bundle: .module) }

    // MARK: - Setup

    static func name(_ side: SyncSide) -> String {
        switch side {
        case .left: text("sync.side.left")
        case .right: text("sync.side.right")
        }
    }

    static func name(_ mode: SyncSpec.Mode) -> String {
        switch mode {
        case .oneWay: text("sync.mode.oneWay")
        case .twoWay: text("sync.mode.twoWay")
        case .mirror: text("sync.mode.mirror")
        }
    }

    /// What a mode does, and always whether it deletes something.
    static func explanation(_ mode: SyncSpec.Mode, _ direction: SyncSpec.Direction) -> String {
        switch (mode, direction) {
        case (.oneWay, .leftToRight): text("sync.mode.oneWay.toRight")
        case (.oneWay, .rightToLeft): text("sync.mode.oneWay.toLeft")
        case (.twoWay, _): text("sync.mode.twoWay.text")
        case (.mirror, .leftToRight): text("sync.mode.mirror.toRight")
        case (.mirror, .rightToLeft): text("sync.mode.mirror.toLeft")
        }
    }

    /// nil for Mirror, which does not ask which file is newer.
    static func clockNote(_ mode: SyncSpec.Mode) -> String? {
        mode == .mirror ? nil : text("sync.note.clock")
    }

    static func name(_ direction: SyncSpec.Direction) -> String {
        switch direction {
        case .leftToRight: text("sync.direction.leftToRight")
        case .rightToLeft: text("sync.direction.rightToLeft")
        }
    }

    /// Where things go, for VoiceOver.
    static func arrow(_ mode: SyncSpec.Mode, _ direction: SyncSpec.Direction) -> (symbol: String, label: String) {
        if mode == .twoWay { return ("arrow.left.arrow.right", text("sync.direction.both")) }
        return (direction == .leftToRight ? "arrow.right" : "arrow.left", name(direction))
    }

    static func name(_ comparison: SyncSpec.Comparison) -> String {
        switch comparison {
        case .sizeAndModified: text("sync.compareBy.sizeAndModified")
        case .sizeOnly: text("sync.compareBy.sizeOnly")
        case .checksum: text("sync.compareBy.checksum")
        }
    }

    /// nil when every side keeps the dates, as far as that is known.
    static func datesNote(_ sides: [SyncSide]) -> String? {
        switch sides {
        case []: nil
        case [.left]: text("sync.note.dates.left")
        case [.right]: text("sync.note.dates.right")
        default: text("sync.note.dates.both")
        }
    }

    /// Of a folder that no comparison can read.
    static func refusal(_ folder: Location) -> String? {
        if case .archive = folder.fileSystem { text("sync.problem.archive") } else { nil }
    }

    /// Under the card of a folder.
    static func problem(_ error: VFSError, with folder: Location) -> String {
        let path = VisibleName.isolated(folder.path.typed)
        return switch error {
        case SyncSessionModel.unknownServer: text("sync.problem.unknownServer")
        case .notFound: text("sync.problem.notFound \(path)")
        case .notADirectory: text("sync.problem.notAFolder \(path)")
        case .permissionDenied: text("sync.problem.noPermission \(path)")
        default: reason(error)
        }
    }

    // MARK: - Folders

    /// "/srv/www", or "web01:/srv/www" on a server.
    static func path(_ folder: Location, server: String?) -> String {
        guard folder.fileSystem.connectionID != nil else { return VisibleName.isolated(folder.path.typed) }
        let server = VisibleName.isolated(server ?? text("sync.server"))
        return text("sync.path.server \(server) \(VisibleName.isolated(folder.path.typed))")
    }

    // MARK: - Compare

    /// For a sentence of its own.
    static func reason(_ error: VFSError) -> String {
        switch error {
        case SyncSessionModel.intoItself: text("sync.problem.intoItself")
        case .unsupported(operation: "checksum"): text("sync.problem.noChecksum")
        case .cancelled: text("sync.problem.cancelled")
        default: error.transferReason ?? text("sync.problem.cancelled")
        }
    }

    static func lost(_ server: String?, after items: Int) -> String {
        text("sync.paused.text \(VisibleName.isolated(server ?? text("sync.server"))) \(items)")
    }

    // MARK: - Preview

    static func filter(_ filter: SyncPreview.Filter, _ count: Int) -> String {
        switch filter {
        case .all: text("sync.filter.all \(count)")
        case .changes: text("sync.filter.changes \(count)")
        case .conflicts: text("sync.filter.conflicts \(count)")
        }
    }

    /// The default button, which says exactly what will happen.
    @MainActor static func runTitle(_ preview: SyncPreview) -> String {
        let deletions = preview.counts.delete
        return deletions > 0
            ? text("sync.run.delete \(deletions)") : text("sync.run \(preview.actionCount)")
    }

    // MARK: - After Run

    static func title(of state: JobState) -> String {
        switch state {
        case .queued, .running, .waitingForConnection, .paused: text("sync.running.title")
        case .completed: text("sync.ended.completed")
        case .completedWithErrors: text("sync.ended.withErrors")
        case .failed: text("sync.ended.failed")
        case .cancelled: text("sync.ended.cancelled")
        }
    }

    /// Why a job that has not ended makes no progress.
    static func state(_ state: JobState) -> String? {
        switch state {
        case .queued: text("transfers.state.waiting")
        case .waitingForConnection: text("transfers.state.offline")
        case .paused: text("transfers.state.paused")
        case .running, .completed, .completedWithErrors, .failed, .cancelled: nil
        }
    }

    // MARK: - Presets

    static func refusal(_ refusal: RemoteConnections.PresetRefusal) -> String? {
        switch refusal {
        case .nameIsEmpty: nil
        case .nameIsTaken: text("sync.preset.taken")
        case .notStored: text("sync.preset.notStored")
        }
    }

    static func replaceTitle(_ name: String) -> String {
        text("sync.preset.replace.title \(VisibleName.isolated(name))")
    }

    static func deleteTitle(_ name: String) -> String {
        text("sync.preset.delete.title \(VisibleName.isolated(name))")
    }
}
