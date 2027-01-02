import AppCore
import AppKit
import EngineProtocol
import SwiftUI
import VFS

/// What the banner of a pane says about the state, the questions and the notices of its connection (ui.md section 8),
/// from top to bottom. Text from outside is escaped and quoted.
struct PromptBannerContent: Equatable {
    struct Row: Equatable {
        enum Kind { case reconnecting, engineRestarted, offline, stopped, attention, lostQuestion, notice, keyNotSaved }

        let kind: Kind
        let text: String
    }

    let rows: [Row]

    @MainActor init(_ connection: ConnectionID, coordinator: PromptCoordinator) {
        var rows: [Row] = []
        if let row = Self.stateRow(of: connection, coordinator: coordinator) { rows.append(row) }
        if coordinator.needsAttention(connection), let host = coordinator.connection(connection)?.host {
            let name = VisibleName.isolated(host)
            rows.append(Row(kind: .attention, text: String(localized: "banner.attention \(name)", bundle: .module)))
        }
        if coordinator.lostQuestion(connection) {
            rows.append(Row(kind: .lostQuestion, text: String(localized: "banner.lostQuestion", bundle: .module)))
        }
        if let notice = coordinator.connections.notices[connection] { rows.append(Self.row(for: notice)) }
        self.rows = rows
    }

    /// nil when connected, and for a state that has a view of its own in the middle of the pane.
    @MainActor private static func stateRow(of connection: ConnectionID, coordinator: PromptCoordinator) -> Row? {
        guard let state = coordinator.connections.states[connection] else { return nil }
        let name = VisibleName.isolated(coordinator.connection(connection)?.host ?? "")
        let kind: Row.Kind
        let text: String
        switch state.paneState {
        case .reconnecting(let attempt?):
            kind = .reconnecting
            text = String(localized: "banner.reconnecting \(name) \(attempt)", bundle: .module)
        case .reconnecting:
            kind = .engineRestarted
            text = String(localized: "banner.engineRestarted", bundle: .module)
        case .offline:
            kind = .offline
            text = offline(state, name: name)
        default: return nil
        }
        guard coordinator.connections.engine != .stopped else {
            return Row(kind: .stopped, text: String(localized: "banner.stopped", bundle: .module))
        }
        return Row(kind: kind, text: text)
    }

    private static func offline(_ state: ConnectionState, name: String) -> String {
        let reason: VFSError? = if case .disconnected(.failed(let error)) = state { error } else { nil }
        return switch reason {
        case .timedOut: String(localized: "banner.offline.timedOut \(name)", bundle: .module)
        case .serverBusy: String(localized: "banner.offline.busy \(name)", bundle: .module)
        case .hostNotFound: String(localized: "banner.offline.hostNotFound \(name)", bundle: .module)
        case .connectionRefused: String(localized: "banner.offline.refused \(name)", bundle: .module)
        default: String(localized: "banner.offline.lost \(name)", bundle: .module)
        }
    }

    private static func row(for notice: ConnectionNotice) -> Row {
        switch notice.kind {
        case .text:
            let text = VisibleName.isolated(serverText: notice.text)
            return Row(kind: .notice, text: String(localized: "banner.notice \(text)", bundle: .module))
        case .hostKeyNotSaved(let host, let port):
            let (name, number) = (VisibleName.isolated(host), String(port))
            return Row(
                kind: .keyNotSaved, text: String(localized: "banner.hostKeyNotSaved \(name) \(number)", bundle: .module)
            )
        }
    }
}

/// The banner of a pane on a connection. The pane keeps it while the connection changes, so with nothing to say it is
/// there without any size.
struct PromptBanner: View {
    let connection: ConnectionID
    let window: WindowModel
    let coordinator: PromptCoordinator

    @Environment(\.colorSchemeContrast) private var contrast
    /// Zero until it has been laid out.
    @State private var width: CGFloat = 0

    var body: some View {
        let rows = PromptBannerContent(connection, coordinator: coordinator).rows
        let edits = window.remoteEdits.map { RemoteEditBannerContent(connection, edits: $0) }
        if !rows.isEmpty || edits?.isEmpty == false {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows, id: \.kind) { row($0) }
                if let registry = window.remoteEdits, let edits {
                    RemoteEditBanner(content: edits, edits: registry)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            // The pane takes the ideal height, which has to be the one for the width that the pane gives.
            .frame(minWidth: 0, idealWidth: width > 0 ? width : nil, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .background(tint(of: rows, edits).opacity(0.12))
            .border(tint(of: rows, edits), width: contrast == .increased ? 1 : 0)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("connection.banner")
        }
    }

    /// That of the first row.
    private func tint(of rows: [PromptBannerContent.Row], _ edits: RemoteEditBannerContent?) -> Color {
        switch rows.first?.kind {
        case .offline, .stopped: .red
        case nil: edits?.tint ?? .secondary
        default: .orange
        }
    }

    private func row(_ row: PromptBannerContent.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The text says the same.
            Image(systemName: row.kind.symbol).foregroundStyle(row.kind.colour)
                .accessibilityHidden(true)
            Text(verbatim: row.text).lineLimit(4).fixedSize(horizontal: false, vertical: true).help(row.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            buttons(of: row.kind)
        }
    }

    @ViewBuilder private func buttons(of kind: PromptBannerContent.Row.Kind) -> some View {
        switch kind {
        case .reconnecting:
            Button(String(localized: "banner.retryNow", bundle: .module), action: reconnect)
            Button(Command.disconnect.title) { window.remote?.disconnect(connection) }
        case .engineRestarted:
            Button(Command.reconnect.title, action: reconnect)
        case .offline:
            Button(Command.reconnect.title, action: reconnect)
            Button(Command.showTransfers.title) {
                window.perform(.showTransfers)
                if window.bottomPanel.tab != nil { window.bottomPanelHasFocus = true }
            }
        case .stopped:
            Button(String(localized: "state.error.tryAgain", bundle: .module), action: reconnect)
        case .attention:
            Button(String(localized: "banner.review", bundle: .module), action: reconnect)
                .accessibilityIdentifier("connection.review")
        case .lostQuestion, .notice, .keyNotSaved:
            EmptyView()
        }
    }

    /// Shows the question that waits instead when there is one, and starts an engine that has stopped.
    private func reconnect() {
        window.remote?.reconnect(connection, in: window.id)
    }
}

/// Gives the banner the height of what it says. The pane sets the width.
final class PromptBannerController: NSViewController {
    /// An empty one would otherwise still be a group for VoiceOver. What is in it are elements of their own.
    private final class HostingView: NSHostingView<PromptBanner> {
        override func isAccessibilityElement() -> Bool { false }
    }

    let banner: PromptBanner

    init(_ banner: PromptBanner) {
        self.banner = banner
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func loadView() {
        let view = HostingView(rootView: banner)
        view.sizingOptions = [.intrinsicContentSize]
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        self.view = view
    }
}

extension PromptBannerContent.Row.Kind {
    fileprivate var symbol: String {
        switch self {
        case .reconnecting, .engineRestarted: "arrow.triangle.2.circlepath"
        case .offline: "wifi.slash"
        case .stopped: "exclamationmark.octagon.fill"
        case .attention: "person.crop.circle.badge.exclamationmark"
        case .lostQuestion: "bolt.horizontal.circle"
        case .notice: "info.circle"
        case .keyNotSaved: "exclamationmark.triangle.fill"
        }
    }

    fileprivate var colour: Color {
        switch self {
        case .offline, .stopped: .red
        case .notice: .secondary
        case .reconnecting, .engineRestarted, .attention, .lostQuestion, .keyNotSaved: .orange
        }
    }
}
