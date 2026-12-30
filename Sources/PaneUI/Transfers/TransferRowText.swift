import AppCore
import EngineProtocol
import Foundation
import VFS

/// What one row of the transfers table shows (design-spec.md section 12.2), for a job or for one of its items.
struct TransferRowContent: Equatable {
    enum Tone: Equatable {
        case secondary, warning, failure
    }

    enum Bar: Equatable {
        case hidden
        case accent(Double)
        case grey(Double)
        case red(Double)
        case green
        case indeterminate
    }

    enum Action: Equatable {
        case cancel, pause, resume, retry, resolve, reveal
    }

    var name = ""
    var symbol = "doc"
    var symbolLabel = ""
    var detail = ""
    var tone = Tone.secondary
    var toolTip: String?
    var bar = Bar.hidden
    var percent = ""
    var speed = ""
    var timeLeft = ""
    var action: Action?
    var actionLabel = ""
    /// A job of more than one item.
    var isGroup = false
    /// Done and to be faded after a moment; nil for any other row.
    var finishedAt: Date?
    /// VoiceOver says so.
    var isActive: Bool { if case .accent = bar { true } else { false } }
}

public struct TransferRowText {
    /// What does not change while a job runs. Making it anew cost much of the time that an update of the table has.
    private struct Fixed {
        let name: String
        let direction: (symbol: String, label: String)
        /// The names of the folders, of a job that goes from one to another.
        let route: (from: String, to: String)?
    }

    private struct ActionKey: Hashable {
        let action: TransferRowContent.Action
        let name: String
        let isPartlyFailed: Bool
    }

    /// Far more than a table shows at a time.
    private struct Memo<Key: Hashable, Value> {
        private var values: [Key: Value] = [:]

        mutating func value(_ key: Key, _ make: () -> Value) -> Value {
            if let known = values[key] { return known }
            if values.count >= 500 { values = [:] }
            let made = make()
            values[key] = made
            return made
        }
    }

    private final class Known {
        var jobs = Memo<JobID, Fixed>()
        var actions = Memo<ActionKey, String>()
        var totals = Memo<UInt64, String>()
        var durations = Memo<Int64, String>()
    }

    private let locale: Locale
    private let known = Known()

    public init() { self.init(locale: .current) }

    init(locale: Locale) { self.locale = locale }

    // MARK: - Jobs

    func content(of row: TransferJob, waitingForEngine: Bool) -> TransferRowContent {
        let job = row.job
        var content = TransferRowContent()
        let fixed = fixed(row)
        content.name = fixed.name
        (content.symbol, content.symbolLabel) = fixed.direction
        content.isGroup = job.counters.itemsTotal > 1
        let fraction = row.fractionDone
        let reached = fraction ?? 0

        if waitingForEngine, !job.state.isTerminal {
            content.detail = waiting
            content.action = .cancel
        } else if job.state == .paused {
            switch job.pauseReason {
            case .destinationFull:
                content.detail = text("transfer.state.pausedFull", "Paused: the destination is full")
                content.tone = .warning
            case .restoredPaused:
                content.detail = text("transfer.state.pausedRestored", "Paused after a restart")
            case .user, nil: content.detail = text("transfer.state.paused", "Paused")
            }
            content.bar = .grey(reached)
            content.action = .resume
        } else if row.needsDecision, job.state != .waitingForConnection {
            // No sheet asks while the connection is gone, so the row says that instead.
            content.detail = needsDecision(row.question)
            content.tone = .warning
            content.action = row.question == nil ? nil : .resolve
        } else {
            switch job.state {
            case .queued:
                content.detail = waiting
                content.action = .cancel
            case .waitingForConnection:
                content.detail = offline
                content.bar = .grey(reached)
            case .running:
                if let running = row.progress?.runningItems, !running.isEmpty,
                    running.allSatisfy({ $0.state == .verifying })
                {
                    content.detail = verifying
                    content.bar = .indeterminate
                } else {
                    content.detail = between(fixed, and: amount(of: row))
                    content.bar = .accent(reached)
                    content.speed = row.progress?.bytesPerSecond.map(speed) ?? ""
                    content.timeLeft = row.progress?.secondsLeft.map(duration) ?? ""
                    content.action = .pause
                }
            case .failed, .completedWithErrors:
                let error = job.summary?.frequentErrors.first?.error
                if job.state == .failed {
                    content.detail =
                        error?.transferReason.map { text("transfer.state.failedReason", "Failed: \($0)") }
                        ?? text("transfer.state.failed", "Failed")
                } else {
                    let count = job.counters.itemsFailed
                    content.detail = text("transfer.state.partlyFailed", "\(count) items failed")
                    if let reason = error?.transferReason {
                        content.detail = text("transfer.state.withReason", "\(content.detail): \(reason)")
                    }
                }
                content.tone = .failure
                content.toolTip = error?.technicalDetail
                content.bar = .red(reached)
                content.action = .retry
            case .completed:
                var done =
                    job.finishedAt.map { date in
                        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
                        return text("transfer.state.doneAt", "done \(time)")
                    } ?? text("transfer.state.done", "Done")
                let warnings = (job.summary?.warnings ?? []).compactMap(TransferWarningText.text(for:))
                if let warning = warnings.first {
                    done = text("transfer.state.withReason", "\(done): \(warning)")
                    content.toolTip = warnings.joined(separator: "\n")
                }
                content.detail = between(fixed, and: done)
                content.bar = .green
                content.finishedAt = job.finishedAt
                content.action = destination(of: job.spec.operation) == nil ? nil : .reveal
            case .cancelled: content.detail = text("transfer.state.cancelled", "Cancelled")
            case .paused: break
            }
        }

        if content.bar != .hidden, content.bar != .indeterminate, content.bar == .green || fraction != nil {
            content.percent = percent(content.bar == .green ? 1 : reached)
        }
        content.actionLabel = content.action.map { actionLabel($0, on: content.name, job.state) } ?? ""
        return content
    }

    // MARK: - Items

    func content(of item: JobItem, job: TransferJob, waitingForEngine: Bool) -> TransferRowContent {
        var content = TransferRowContent()
        content.name = (item.destination ?? item.source)?.path.components.last?.display ?? ""
        content.symbol =
            switch item.kind {
            case .file: "doc"
            case .directory: "folder"
            case .symlink: "link"
            }
        content.symbolLabel =
            switch item.kind {
            case .file: text("transfer.kind.file", "File")
            case .directory: text("transfer.kind.folder", "Folder")
            case .symlink: text("transfer.kind.link", "Symbolic link")
            }
        let fraction = item.size == 0 ? nil : min(1, Double(item.bytesDone) / Double(item.size))
        let reached = fraction ?? 0
        let warnings = item.warnings.compactMap(TransferWarningText.text(for:))

        let isOver = item.state == .done || item.state == .skipped || item.state == .failed || item.state == .cancelled
        if waitingForEngine, !isOver {
            content.detail = waiting
        } else {
            switch item.state {
            case .pending, .awaitingChildren, .retryWait: content.detail = waiting
            case .running:
                content.detail = amount(done: item.bytesDone, total: item.size, estimated: false)
                content.bar = .accent(reached)
            case .verifying:
                content.detail = verifying
                content.bar = .indeterminate
            case .needsDecision:
                content.detail = needsDecision(item.conflict?.kind)
                content.tone = .warning
            case .paused:
                content.detail = text("transfer.state.paused", "Paused")
                content.bar = .grey(reached)
            case .waitingForConnection:
                content.detail = offline
                content.bar = .grey(reached)
            case .done:
                content.detail = text("transfer.state.done", "Done")
                if let warning = warnings.first {
                    content.detail = text("transfer.state.withReason", "\(content.detail): \(warning)")
                }
            case .skipped: content.detail = warnings.first ?? text("transfer.state.skipped", "Skipped")
            case .failed:
                content.detail =
                    item.lastError?.transferReason.map { text("transfer.state.failedReason", "Failed: \($0)") }
                    ?? text("transfer.state.failed", "Failed")
                content.tone = .failure
                content.toolTip = item.lastError?.technicalDetail
                content.bar = .red(reached)
            case .cancelled: content.detail = text("transfer.state.cancelled", "Cancelled")
            }
        }
        if content.toolTip == nil, !warnings.isEmpty { content.toolTip = warnings.joined(separator: "\n") }
        if content.bar != .hidden, content.bar != .indeterminate, fraction != nil { content.percent = percent(reached) }
        return content
    }

    // MARK: - Places

    /// The folder that a job writes to, or the one that its targets are in. nil for a sync, whose plan has the places.
    func destination(of operation: JobSpec.Operation) -> Location? {
        switch operation {
        case .copy(_, let folder), .move(_, let folder): folder
        case .delete(let targets), .trash(let targets), .setAttributes(let targets, _): targets.first?.folder
        case .renameBatch(let folder, _): folder
        case .makeDirectory(let location), .createFile(let location), .uploadEditedFile(_, let location, _, _):
            location.folder
        case .createSymlink(let links): links.first?.at.folder
        case .fetchToCache(let source, _): source.folder
        case .syncExecution: nil
        }
    }

    // MARK: - Parts

    private func fixed(_ row: TransferJob) -> Fixed {
        known.jobs.value(row.id) {
            let operation = row.job.spec.operation
            return Fixed(name: name(of: operation), direction: direction(of: operation), route: route(of: operation))
        }
    }

    private func name(of operation: JobSpec.Operation) -> String {
        func one(_ location: Location) -> String { location.path.components.last?.display ?? "/" }
        switch operation {
        case .copy(let sources, _):
            if sources.count == 1, let source = sources.first { return source.newName?.display ?? one(source.location) }
            return text("transfer.name.copy", "Copy \(sources.count) items")
        case .move(let sources, _):
            if sources.count == 1, let source = sources.first { return source.newName?.display ?? one(source.location) }
            return text("transfer.name.move", "Move \(sources.count) items")
        case .delete(let targets):
            if targets.count == 1, let target = targets.first { return one(target) }
            return text("transfer.name.delete", "Delete \(targets.count) items")
        case .trash(let targets):
            if targets.count == 1, let target = targets.first { return one(target) }
            return text("transfer.name.trash", "Move \(targets.count) items to the Trash")
        case .setAttributes(let targets, _):
            if targets.count == 1, let target = targets.first { return one(target) }
            return text("transfer.name.attributes", "Change \(targets.count) items")
        case .renameBatch(_, let renames): return text("transfer.name.rename", "Rename \(renames.count) items")
        case .createSymlink(let links):
            if links.count == 1, let link = links.first { return one(link.at) }
            return text("transfer.name.links", "Create \(links.count) links")
        case .makeDirectory(let location), .createFile(let location), .uploadEditedFile(_, let location, _, _),
            .fetchToCache(let location, _):
            return one(location)
        case .syncExecution: return text("transfer.name.sync", "Folder synchronisation")
        }
    }

    public func direction(of operation: JobSpec.Operation) -> (symbol: String, label: String) {
        switch operation {
        case .copy(let sources, let destination):
            switch (sources.first?.location.fileSystem == .local, destination.fileSystem == .local) {
            case (true, false): ("arrow.up", text("transfer.operation.upload", "Upload"))
            case (false, true): ("arrow.down", text("transfer.operation.download", "Download"))
            default: ("doc.on.doc", text("transfer.operation.copy", "Copy"))
            }
        case .move: ("arrow.right", text("transfer.operation.move", "Move"))
        case .delete: ("xmark.bin", text("transfer.operation.delete", "Delete"))
        case .trash: ("trash", text("transfer.operation.trash", "Move to Trash"))
        case .renameBatch: ("pencil", text("transfer.operation.rename", "Rename"))
        case .makeDirectory: ("folder.badge.plus", text("transfer.operation.folder", "New folder"))
        case .createFile: ("doc.badge.plus", text("transfer.operation.file", "New file"))
        case .createSymlink: ("link", text("transfer.operation.link", "New link"))
        case .setAttributes: ("slider.horizontal.3", text("transfer.operation.attributes", "Change attributes"))
        case .syncExecution: ("arrow.triangle.2.circlepath", text("transfer.operation.sync", "Synchronise"))
        case .fetchToCache: ("arrow.down", text("transfer.operation.download", "Download"))
        case .uploadEditedFile: ("arrow.up", text("transfer.operation.upload", "Upload"))
        }
    }

    /// "From → To · state", or the state alone for a job that does not go from one folder to another.
    private func between(_ fixed: Fixed, and state: String) -> String {
        guard let (from, to) = fixed.route else { return state }
        return text("transfer.state.between", "\(from) → \(to) · \(state)")
    }

    private func route(of operation: JobSpec.Operation) -> (from: String, to: String)? {
        switch operation {
        case .copy(let sources, let destination), .move(let sources, let destination):
            func folder(_ location: Location) -> String { location.path.components.last?.display ?? "/" }
            return sources.first.map { (folder($0.location.folder), folder(destination)) }
        default: return nil
        }
    }

    private func amount(of row: TransferJob) -> String {
        let counters = row.job.counters
        let total = row.progress?.bytesTotal ?? counters.bytesTotal
        if total > 0 {
            return amount(
                done: row.progress?.bytesDone ?? counters.bytesDone, total: total,
                estimated: row.totalsAreEstimates)
        }
        let done = row.progress?.itemsDone ?? counters.itemsDone
        let items = row.progress?.itemsTotal ?? counters.itemsTotal
        return text("transfer.amount.items", "\(done) of \(items) items")
    }

    private func amount(done: UInt64, total: UInt64, estimated: Bool) -> String {
        let all = known.totals.value(total) { bytes(total) }
        return estimated
            ? text("transfer.amount.about", "\(bytes(done)) of about \(all)")
            : text("transfer.amount.bytes", "\(bytes(done)) of \(all)")
    }

    private func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(ByteCountFormatStyle(style: .file, locale: locale))
    }

    public func speed(_ perSecond: Double) -> String {
        // The number comes from another process.
        let count = perSecond > 0 ? UInt64(min(perSecond, 1e15)) : 0
        return text("transfer.speed", "\(bytes(count))/s")
    }

    public func duration(_ seconds: Double) -> String {
        let whole = Int64(seconds > 0 ? min(seconds, 1e9).rounded(.up) : 0)
        return known.durations.value(whole) {
            Duration.seconds(whole).formatted(
                .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 1).locale(locale))
        }
    }

    private func percent(_ fraction: Double) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down).locale(locale))
    }

    private func needsDecision(_ kind: ConflictKind?) -> String {
        switch kind {
        case .fileExists: text("transfer.decision.fileExists", "Needs decision: file exists")
        case .directoryExists: text("transfer.decision.directoryExists", "Needs decision: folder exists")
        case .typeMismatch:
            text("transfer.decision.typeMismatch", "Needs decision: an item of another type is in the way")
        case .caseCollision:
            text("transfer.decision.caseCollision", "Needs decision: names differ only in capitals")
        case .partialExists: text("transfer.decision.partialExists", "Needs decision: a partial file exists")
        case .remoteChanged:
            text("transfer.decision.remoteChanged", "Needs decision: the file on the server has changed")
        case nil: text("transfer.decision.other", "Needs decision")
        }
    }

    private var waiting: String { text("transfer.state.waiting", "Waiting") }
    private var offline: String { text("transfer.state.offline", "Waiting for connection") }
    private var verifying: String { text("transfer.state.verifying", "Verifying…") }

    private func actionLabel(_ action: TransferRowContent.Action, on name: String, _ state: JobState) -> String {
        let key = ActionKey(action: action, name: name, isPartlyFailed: state == .completedWithErrors)
        return known.actions.value(key) { label(of: action, on: name, isPartlyFailed: key.isPartlyFailed) }
    }

    private func label(of action: TransferRowContent.Action, on name: String, isPartlyFailed: Bool) -> String {
        switch action {
        case .cancel: text("transfer.action.cancel", "Cancel \(name)")
        case .pause: text("transfer.action.pause", "Pause \(name)")
        case .resume: text("transfer.action.resume", "Resume \(name)")
        case .retry:
            isPartlyFailed
                ? text("transfer.action.retryFailed", "Retry only the failed items of \(name)")
                : text("transfer.action.retry", "Retry \(name)")
        case .resolve: text("transfer.action.resolve", "Resolve the question about \(name)")
        case .reveal: text("transfer.action.reveal", "Show the destination of \(name)")
        }
    }

    /// What VoiceOver reads for the row.
    func rowLabel(_ content: TransferRowContent) -> String {
        var label =
            content.isActive
            ? text("transfer.row.active", "\(content.name), \(content.symbolLabel), active, \(content.detail)")
            : text("transfer.row.label", "\(content.name), \(content.symbolLabel), \(content.detail)")
        if !content.percent.isEmpty { label = text("transfer.row.percent", "\(label), \(content.percent)") }
        return label
    }

    func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .module, locale: locale)
    }
}

extension Location {
    /// The folder that the item is in; the root for the root.
    var folder: Location { Location(fileSystem: fileSystem, path: path.parent ?? .root) }
}
