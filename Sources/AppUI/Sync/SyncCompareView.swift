import AppCore
import EngineProtocol
import SwiftUI
import VFS

/// While the folders are compared, and when that has failed (design-spec.md section 13.3). Nothing of the result shows
/// before it is complete.
struct SyncCompareView: View {
    let session: SyncSessionModel
    let context: SyncWindowContext

    var body: some View {
        switch session.phase {
        case .connecting(let server):
            SyncStateView(
                title: ConnectionStateView.connecting(to: context.serverName(server).map { VisibleName.isolated($0) })
            ) {
                stop
            }
        case .failed(let error): SyncFailureView(session: session, error: error)
        default:
            if let server = session.reconnecting { paused(server) } else { comparing }
        }
    }

    private var comparing: some View {
        SyncStateView(title: SyncWindowTexts.text("sync.comparing.title")) {
            stop
        } detail: {
            Text("sync.comparing.count \(session.itemsCompared)", bundle: .module).monospacedDigit()
            if let path = session.currentPath {
                Text("sync.comparing.path \(VisibleName.isolated(path.typed))", bundle: .module)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }

    private func paused(_ server: ConnectionID) -> some View {
        let attempt: Int? =
            if case .reconnecting(let attempt) = context.connectionState(server) { attempt } else { nil }
        return SyncStateView(title: SyncWindowTexts.text("sync.paused.title"), symbol: "wifi.slash", tint: .orange) {
            stop
            if let reconnect = context.reconnect {
                Button(SyncWindowTexts.text("sync.paused.retry")) { reconnect(server) }
                    .keyboardShortcut(.defaultAction)
            }
        } detail: {
            Text(verbatim: SyncWindowTexts.lost(context.serverName(server), after: session.itemsCompared))
            if let attempt { Text("sync.paused.attempt \(attempt)", bundle: .module) }
        }
    }

    private var stop: some View {
        Button(SyncWindowTexts.text("sync.stop"), action: session.stop).keyboardShortcut(.cancelAction)
    }
}

/// The comparison, or the reading of its result, has failed.
struct SyncFailureView: View {
    let session: SyncSessionModel
    let error: VFSError

    var body: some View {
        SyncStateView(
            title: SyncWindowTexts.text("sync.failed.title"), symbol: "exclamationmark.triangle.fill", tint: .red
        ) {
            Button(SyncWindowTexts.text("sync.back"), action: session.back).keyboardShortcut(.cancelAction)
            Button(SyncWindowTexts.text("sync.tryAgain"), action: session.compare).keyboardShortcut(.defaultAction)
        } detail: {
            Text(verbatim: SyncWindowTexts.reason(error)).help(error.technicalDetail)
        }
    }
}

/// A state in the middle of the window. Without a symbol it has a spinner.
struct SyncStateView<Buttons: View, Detail: View>: View {
    let title: String
    var symbol: String?
    var tint = Color.secondary
    @ViewBuilder let buttons: Buttons
    @ViewBuilder let detail: Detail

    init(
        title: String, symbol: String? = nil, tint: Color = .secondary, @ViewBuilder buttons: () -> Buttons,
        @ViewBuilder detail: () -> Detail = { EmptyView() }
    ) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.buttons = buttons()
        self.detail = detail()
    }

    var body: some View {
        VStack(spacing: 12) {
            // The title says it.
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.largeTitle).foregroundStyle(tint)
                } else {
                    ProgressView()
                }
            }
            .accessibilityHidden(true)
            Text(verbatim: title).font(.title3).accessibilityAddTraits(.isHeader)
            VStack(spacing: 4) { detail }.foregroundStyle(.secondary)
            HStack(spacing: 8) { buttons }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 480)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
