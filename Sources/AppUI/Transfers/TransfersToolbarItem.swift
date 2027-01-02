import AppCore
import EngineProtocol
import PaneUI
import SwiftUI
import VFS

/// What the toolbar item shows (design-spec.md section 12.1).
struct TransfersToolbarContent: Equatable {
    /// nil while idle: the item then has its arrows, else a ring with the count.
    let progress: Double?
    let count: Int
    let showsDot: Bool
    /// For VoiceOver and the help tag.
    let value: String

    /// `connectionNeedsAttention`: a question of a connection waits for Review.
    init(
        totals: TransferTotals, failed: Int, needsDecision: Bool, hasProblem: Bool,
        connectionNeedsAttention: Bool = false
    ) {
        count = totals.activeJobs
        progress = count > 0 ? totals.fraction ?? 0 : nil
        showsDot = totals.needsAttention || hasProblem || connectionNeedsAttention
        var parts: [String] = []
        if count > 0 {
            let done = (progress ?? 0).formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down))
            parts.append(String(localized: "transfers.value.active \(count)", bundle: .module))
            parts.append(String(localized: "transfers.value.done \(done)", bundle: .module))
        }
        if failed > 0 { parts.append(String(localized: "transfers.value.failed \(failed)", bundle: .module)) }
        if needsDecision { parts.append(String(localized: "transfers.value.decision", bundle: .module)) }
        if hasProblem { parts.append(String(localized: "transfers.value.problem", bundle: .module)) }
        if connectionNeedsAttention {
            parts.append(String(localized: "transfers.value.connection", bundle: .module))
        }
        value =
            parts.isEmpty
            ? String(localized: "transfers.value.idle", bundle: .module) : parts.formatted(.list(type: .and))
    }
}

/// Apart from the toolbar, so that only this follows the progress.
struct TransfersToolbarItem: View {
    let window: WindowModel
    let coordinator: PromptCoordinator?

    @State private var showsSummary = false

    var body: some View {
        // A window without an engine has no queue.
        if let transfers = window.transfers {
            button(transfers)
        }
    }

    func content(of transfers: TransferQueueModel) -> TransfersToolbarContent {
        TransfersToolbarContent(
            totals: transfers.coarseTotals, failed: transfers.count(.failed),
            needsDecision: transfers.needsDecision,
            hasProblem: !transfers.problems.isEmpty || window.prepared?.problem != nil,
            connectionNeedsAttention: coordinator?.needsAttention ?? false)
    }

    /// The connections whose question waits, by their host.
    var attention: [TransfersPopover.Attention] {
        guard let coordinator else { return [] }
        return coordinator.connections.states.keys.filter(coordinator.needsAttention)
            .map { TransfersPopover.Attention(id: $0, host: coordinator.connection($0)?.host ?? "") }
            .sorted { $0.host < $1.host }
    }

    func review(_ id: ConnectionID) {
        window.remote?.reconnect(id, in: window.id)
    }

    private func button(_ transfers: TransferQueueModel) -> some View {
        let content = content(of: transfers)
        return Button {
            showsSummary.toggle()
        } label: {
            Label {
                Text(Command.showTransfers.title)
            } icon: {
                icon(content)
            }
        }
        .help(content.value)
        .accessibilityLabel(Command.showTransfers.title)
        .accessibilityValue(content.value)
        .popover(isPresented: $showsSummary, arrowEdge: .bottom) {
            TransfersPopover(
                transfers: transfers, prepared: window.prepared, start: window.startPrepared, attention: attention,
                review: { id in
                    showsSummary = false
                    review(id)
                }
            ) {
                showsSummary = false
                window.bottomPanel.tab = .transfers
                window.bottomPanelHasFocus = true
            }
        }
    }

    private func icon(_ content: TransfersToolbarContent) -> some View {
        HStack(spacing: 4) {
            if let progress = content.progress {
                ProgressView(value: progress)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text(content.count, format: .number).monospacedDigit()
            } else {
                Image(systemName: "arrow.up.arrow.down")
            }
        }
        .overlay(alignment: .topTrailing) {
            // The dot is there or not, whatever its colour, and the value says why.
            if content.showsDot {
                Circle().fill(.orange).frame(width: 7, height: 7).offset(x: 4, y: -3)
            }
        }
    }
}

/// The summary below the toolbar item: at most five rows.
struct TransfersPopover: View {
    struct Row: Identifiable, Equatable {
        let id: JobID
        let name: String
        let symbol: String
        let symbolLabel: String
        /// nil: no bar.
        let fraction: Double?
        /// The speed or the time left, else the state.
        let detail: String
    }

    struct Attention: Identifiable, Equatable {
        let id: ConnectionID
        let host: String
    }

    let transfers: TransferQueueModel
    var prepared: PreparedTransfersModel?
    var start: () -> Void = {}
    var attention: [Attention] = []
    var review: (ConnectionID) -> Void = { _ in }
    let showAll: () -> Void

    static func rows(of transfers: TransferQueueModel) -> [Row] {
        transfers.relevant.map { row($0, waitingForEngine: transfers.isWaitingForEngine) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let rows = Self.rows(of: transfers)
            let problems =
                (prepared?.problem.map { [TransfersBanner($0).title] } ?? [])
                + transfers.problems.map { TransfersBanner($0).title }
            if let prepared { PreparedSummary(prepared: prepared, start: start) }
            // The panel says more and has the buttons.
            ForEach(problems, id: \.self) { title in
                Label {
                    Text(title)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            ForEach(attention) { connection in
                HStack {
                    Label {
                        Text("banner.attention \(VisibleName.isolated(connection.host))", bundle: .module)
                    } icon: {
                        Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
                    }
                    Spacer(minLength: 8)
                    Button(String(localized: "banner.review", bundle: .module)) { review(connection.id) }
                }
            }
            if rows.isEmpty, problems.isEmpty, attention.isEmpty {
                Text(TransfersEmptyState.title).foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Image(systemName: row.symbol).accessibilityLabel(row.symbolLabel)
                        Text(row.name).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(row.detail).foregroundStyle(.secondary).monospacedDigit().layoutPriority(1)
                    }
                    .lineLimit(1)
                    if let fraction = row.fraction {
                        ProgressView(value: fraction).controlSize(.small).accessibilityLabel(row.name)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Button(String(localized: "transfers.showAll", bundle: .module), action: showAll)
                .buttonStyle(.link)
        }
        .padding(12)
        .frame(width: 320, alignment: .leading)
    }

    private static func row(_ transfer: TransferJob, waitingForEngine: Bool) -> Row {
        let state = transfer.job.state
        let (symbol, symbolLabel) = direction(of: transfer.job.spec.operation)
        var detail = ""
        var fraction: Double?
        if transfer.needsDecision {
            detail = String(localized: "transfers.state.decision", bundle: .module)
        } else if waitingForEngine, !state.isTerminal {
            detail = String(localized: "transfers.state.waiting", bundle: .module)
        } else {
            switch state {
            case .queued: detail = String(localized: "transfers.state.waiting", bundle: .module)
            case .waitingForConnection: detail = String(localized: "transfers.state.offline", bundle: .module)
            case .running:
                fraction = transfer.fractionDone
                if let speed = transfer.progress?.bytesPerSecond {
                    detail = TransferRowText().speed(speed)
                } else if let seconds = transfer.progress?.secondsLeft {
                    detail = TransferRowText().duration(seconds)
                }
            case .paused:
                fraction = transfer.fractionDone
                detail = String(localized: "transfers.state.paused", bundle: .module)
            case .failed, .completedWithErrors:
                detail = String(localized: "transfers.state.failed", bundle: .module)
            case .completed: detail = String(localized: "transfers.state.completed", bundle: .module)
            case .cancelled: detail = String(localized: "transfers.state.cancelled", bundle: .module)
            }
        }
        return Row(
            id: transfer.id, name: name(of: transfer.job.spec.operation), symbol: symbol, symbolLabel: symbolLabel,
            fraction: fraction, detail: detail)
    }

    /// The one item by its name, several by their number. The table of the panel says more.
    private static func name(of operation: JobSpec.Operation) -> String {
        let locations: [Location] =
            switch operation {
            case .copy(let sources, _), .move(let sources, _): sources.map(\.location)
            case .delete(let targets), .trash(let targets), .setAttributes(let targets, _): targets
            case .renameBatch(let folder, _): [folder]
            case .makeDirectory(let location), .createFile(let location), .uploadEditedFile(_, let location, _, _),
                .fetchToCache(let location, _):
                [location]
            case .createSymlink(let links): links.map(\.at)
            case .syncExecution: []
            }
        if case .syncExecution = operation { return String(localized: "transfers.name.sync", bundle: .module) }
        if locations.count == 1, let location = locations.first { return location.path.components.last?.display ?? "/" }
        return String(localized: "transfers.name.items \(locations.count)", bundle: .module)
    }

    private static func direction(of operation: JobSpec.Operation) -> (String, String) {
        switch operation {
        case .copy, .move, .delete, .trash: TransferRowText().direction(of: operation)
        default: ("doc", String(localized: "transfers.operation.other", bundle: .module))
        }
    }
}
