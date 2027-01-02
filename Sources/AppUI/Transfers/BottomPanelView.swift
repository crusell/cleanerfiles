import AppCore
import AppKit
import EngineProtocol
import PaneUI
import SwiftUI
import VFS

/// What the panel of one window remembers and does (design-spec.md section 12.2).
@MainActor @Observable final class TransfersPanelModel {
    let window: MainWindow
    let transfers: TransferQueueModel
    var filter = TransferFilter.all
    /// Active jobs that the user wants to cancel. Set while the user is asked.
    var cancelRequest: [JobID]?

    init(window: MainWindow, transfers: TransferQueueModel) {
        self.window = window
        self.transfers = transfers
    }

    func cancel(_ jobs: [JobID]) async {
        cancelRequest = nil
        await transfers.cancel(jobs)
    }

    /// Opens the folder in the active pane.
    func reveal(_ folder: Location) {
        let tab = window.model.pane(window.model.activePane).currentTab
        if tab.location != folder { tab.navigate(to: folder) }
        window.model.onFocusFileView?()
    }

    func close() { window.model.bottomPanel.tab = nil }

    func perform(_ action: TransfersBanner.Action, on problem: TransferProblem) async {
        switch action {
        case .tryAgain: await transfers.reopenQueue()
        // The engine has set the old file aside already, so only the banner is left to close.
        case .discard, .dismiss: transfers.dismiss(problem)
        }
    }
}

/// The bottom panel with its tabs. The tab control is there only where a terminal can be.
struct BottomPanelView: View {
    let model: TransfersPanelModel
    /// Goes on showing while the panel slides away.
    @State private var tab = BottomPanelState.Tab.transfers

    var body: some View {
        let showsTerminal = tab == .terminal
        ZStack {
            // Always there, so that the table keeps its expanded rows and its selection.
            TransfersPanel(model: model)
                .opacity(showsTerminal ? 0 : 1)
                .disabled(showsTerminal)
                .accessibilityHidden(showsTerminal)
            if showsTerminal { TerminalPanel(window: model.window.model) }
        }
        .onChange(of: model.window.model.bottomPanel.tab, initial: true) { if let new = $1 { tab = new } }
    }
}

private struct TransfersPanel: View {
    let model: TransfersPanelModel

    var body: some View {
        VStack(spacing: 0) {
            TransfersHeader(model: model)
            Divider()
            TransfersBanners(model: model)
            if let prepared = model.window.model.prepared {
                let window = model.window.model
                PreparedSection(prepared: prepared, start: window.startPrepared, window: window) {
                    window.preparedListHasFocus = $0
                }
            }
            TransfersContent(model: model)
        }
        .modifier(CancelConfirmation(model: model))
    }
}

/// Only `TotalsText` in it follows the progress.
struct TransfersHeader: View {
    @Bindable var model: TransfersPanelModel

    enum Pausing: Equatable { case pause, resume }

    var body: some View {
        HStack(spacing: 10) {
            if model.window.model.terminals == nil {
                Text("transfers.title", bundle: .module).font(.headline)
            } else {
                PanelTabs(window: model.window.model)
            }
            Picker(selection: $model.filter) {
                ForEach(TransferFilter.allCases, id: \.self) { filter in
                    Text(Self.title(of: filter, count: model.transfers.count(filter))).tag(filter)
                }
            } label: {
                Text("transfers.filter", bundle: .module)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
            TotalsText(transfers: model.transfers)
            pauseButton
            Button(String(localized: "transfers.clearCompleted", bundle: .module)) {
                Task { await model.transfers.clearCompleted() }
            }
            .disabled(!Self.hasCompleted(model.transfers))
            Button {
                model.close()
            } label: {
                Label {
                    Text("transfers.close", bundle: .module)
                } icon: {
                    Image(systemName: "xmark")
                }
                .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(Text("transfers.close", bundle: .module))
        }
        .controlSize(.small)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    private var pauseButton: some View {
        let pausing = Self.pausing(model.transfers)
        return Button(
            pausing == .resume
                ? String(localized: "transfers.resumeAll", bundle: .module)
                : String(localized: "transfers.pauseAll", bundle: .module)
        ) {
            Task {
                if pausing == .resume {
                    await model.transfers.resumeAll()
                } else {
                    await model.transfers.pauseAll()
                }
            }
        }
        .disabled(pausing == nil)
    }

    static func title(of filter: TransferFilter, count: Int) -> String {
        switch filter {
        case .all: String(localized: "transfers.filter.all \(count)", bundle: .module)
        case .active: String(localized: "transfers.filter.active \(count)", bundle: .module)
        case .failed: String(localized: "transfers.filter.failed \(count)", bundle: .module)
        case .done: String(localized: "transfers.filter.done \(count)", bundle: .module)
        }
    }

    /// nil while no job reports a speed. There is no time left while the totals are estimates.
    static func total(_ totals: TransferTotals) -> String? {
        guard totals.activeJobs > 0, let perSecond = totals.bytesPerSecond else { return nil }
        let speed = TransferRowText().speed(perSecond)
        if totals.areEstimates { return String(localized: "transfers.total.estimate \(speed)", bundle: .module) }
        guard let seconds = totals.secondsLeft else {
            return String(localized: "transfers.total.speed \(speed)", bundle: .module)
        }
        let time = TransferRowText().duration(seconds)
        return String(localized: "transfers.total.speedAndTime \(speed) \(time)", bundle: .module)
    }

    /// Pause All while something is active, else Resume All for what is paused. Not from the totals, which change with
    /// every progress event.
    static func pausing(_ transfers: TransferQueueModel) -> Pausing? {
        if transfers.count(.active) > 0 { return .pause }
        return transfers.pausedCount > 0 ? .resume : nil
    }

    static func hasCompleted(_ transfers: TransferQueueModel) -> Bool { transfers.finishedCount > 0 }
}

private struct TotalsText: View {
    let transfers: TransferQueueModel

    var body: some View {
        if let total = TransfersHeader.total(transfers.totals) {
            Text(total).font(.callout).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

// MARK: - Banners

/// What the panel says about a problem of the queue.
struct TransfersBanner: Equatable {
    enum Action: Equatable {
        case tryAgain, discard, dismiss

        var title: String {
            switch self {
            case .tryAgain: String(localized: "transfers.banner.tryAgain", bundle: .module)
            case .discard: String(localized: "transfers.banner.discard", bundle: .module)
            case .dismiss: String(localized: "transfers.banner.dismiss", bundle: .module)
            }
        }
    }

    let title: String
    let text: String
    /// Behind Show Details.
    let detail: String
    let actions: [Action]

    init(_ problem: TransferProblem) {
        switch problem {
        case .journalReplaced(let old):
            title = String(localized: "transfers.problem.replaced.title", bundle: .module)
            text = String(localized: "transfers.problem.replaced.text", bundle: .module)
            detail = String(localized: "transfers.problem.replaced.detail \(old)", bundle: .module)
            actions = [.discard]
        case .journalUnavailable(let error):
            title = String(localized: "transfers.problem.unavailable.title", bundle: .module)
            text = error.transferReason ?? String(localized: "transfers.problem.unavailable.text", bundle: .module)
            detail = error.technicalDetail
            actions = [.tryAgain]
        case .cacheUnavailable(let error):
            title = String(localized: "transfers.problem.cache.title", bundle: .module)
            text = error.transferReason ?? String(localized: "transfers.problem.cache.text", bundle: .module)
            detail = error.technicalDetail
            actions = [.dismiss]
        case .engineStopped:
            title = String(localized: "transfers.problem.stopped.title", bundle: .module)
            text = String(localized: "transfers.problem.stopped.text", bundle: .module)
            detail = String(localized: "transfers.problem.stopped.detail", bundle: .module)
            actions = [.tryAgain]
        case .listUnavailable(let error):
            title = String(localized: "transfers.problem.list.title", bundle: .module)
            text = String(localized: "transfers.problem.list.text", bundle: .module)
            detail = error.technicalDetail
            actions = [.tryAgain]
        }
    }
}

private struct TransfersBanners: View {
    let model: TransfersPanelModel

    var body: some View {
        if let prepared = model.window.model.prepared, let problem = prepared.problem {
            TransfersBannerView(banner: TransfersBanner(problem)) { _ in prepared.dismissProblem() }
        }
        ForEach(model.transfers.problems.indices, id: \.self) { index in
            // The list can have become shorter meanwhile.
            if model.transfers.problems.indices.contains(index) {
                let problem = model.transfers.problems[index]
                TransfersBannerView(banner: TransfersBanner(problem)) { action in
                    Task { await model.perform(action, on: problem) }
                }
            }
        }
    }
}

struct TransfersBannerView: View {
    let banner: TransfersBanner
    let perform: (TransfersBanner.Action) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showsDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(banner.title).fontWeight(.semibold)
                    Text(banner.text).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                ForEach(banner.actions, id: \.self) { action in
                    Button(action.title) { perform(action) }
                }
                Button(
                    showsDetail
                        ? String(localized: "transfers.banner.hideDetails", bundle: .module)
                        : String(localized: "transfers.banner.showDetails", bundle: .module)
                ) { showsDetail.toggle() }
            }
            if showsDetail {
                Text(banner.detail).font(.callout).textSelection(.enabled)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.red.opacity(0.12))
        .border(.red, width: contrast == .increased ? 1 : 0)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - The table

struct TransfersEmptyState: View {
    static var title: String { String(localized: "transfers.empty.title", bundle: .module) }
    static func text(_ shortcuts: KeyBindingTable) -> String {
        guard let keys = shortcuts.chords(for: .copyToOtherPane).first?.symbols else {
            return String(localized: "transfers.empty.text", bundle: .module)
        }
        return String(localized: "transfers.empty.textWithKeys \(keys)", bundle: .module)
    }

    let shortcuts: KeyBindingTable

    var body: some View {
        ContentUnavailableView {
            Label(Self.title, systemImage: "arrow.up.arrow.down")
        } description: {
            Text(Self.text(shortcuts))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TransfersContent: View {
    let model: TransfersPanelModel

    private var hasFocus: Bool {
        let window = model.window.model
        return window.bottomPanelHasFocus && window.bottomPanel.tab != .terminal
    }

    var body: some View {
        ZStack {
            // Always there, so that it keeps its expanded rows and its selection.
            TransfersTable(model: model, filter: model.filter, hasFocus: hasFocus)
            // Nothing before the queue has been read.
            if model.transfers.hasLoaded, model.transfers.count(.all) == 0 {
                TransfersEmptyState(shortcuts: model.window.model.settings.shortcuts)
                    .background(Color(nsColor: .controlBackgroundColor))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TransfersTable: NSViewControllerRepresentable {
    let model: TransfersPanelModel
    let filter: TransferFilter
    let hasFocus: Bool

    final class Coordinator {
        var hadFocus = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSViewController(context: Context) -> TransfersTableController {
        let controller = TransfersTableController(transfers: model.transfers)
        controller.onCancelRequest = { [weak model] in model?.cancelRequest = $0 }
        controller.onReveal = { [weak model] in model?.reveal($0) }
        controller.onResolve = { [weak window = model.window] job in
            if let window { window.conflicts?.resolve(job, in: window.model.id) }
        }
        controller.onFocusChange = { [weak window = model.window.model] in window?.bottomPanelHasFocus = $0 }
        return controller
    }

    func updateNSViewController(_ controller: TransfersTableController, context: Context) {
        controller.filter = filter
        if hasFocus, !context.coordinator.hadFocus {
            // The panel can be on its way onto the screen.
            Task { controller.focusTable() }
        }
        context.coordinator.hadFocus = hasFocus
    }
}

private struct CancelConfirmation: ViewModifier {
    @Bindable var model: TransfersPanelModel

    func body(content: Content) -> some View {
        content.alert(
            String(localized: "transfers.cancel.title \(model.cancelRequest?.count ?? 0)", bundle: .module),
            isPresented: Binding(get: { model.cancelRequest != nil }, set: { if !$0 { model.cancelRequest = nil } }),
            presenting: model.cancelRequest
        ) { jobs in
            Button(String(localized: "transfers.cancel.confirm", bundle: .module), role: .destructive) {
                Task { await model.cancel(jobs) }
            }
            Button(String(localized: "transfers.cancel.keep", bundle: .module), role: .cancel) {}
        } message: { _ in
            Text("transfers.cancel.text", bundle: .module)
        }
    }
}
