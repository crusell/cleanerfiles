import AppCore
import AppKit
import Diagnostics
import EngineProtocol
import SwiftUI
import VFS

/// What the banner of a pane says about the questions and notices of its connection (ui.md section 8), from top to
/// bottom. Text from outside is escaped and quoted.
struct PromptBannerContent: Equatable {
    struct Row: Equatable {
        enum Kind { case attention, lostQuestion, notice, keyNotSaved }

        let kind: Kind
        let text: String
    }

    let rows: [Row]

    @MainActor init(_ connection: ConnectionID, coordinator: PromptCoordinator) {
        var rows: [Row] = []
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

    private static func row(for notice: ConnectionNotice) -> Row {
        switch notice.kind {
        case .text:
            let text = "\u{2068}\(ServerText.cleaned(notice.text))\u{2069}"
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
    let window: WindowID
    let coordinator: PromptCoordinator

    @Environment(\.colorSchemeContrast) private var contrast
    /// Zero until it has been laid out.
    @State private var width: CGFloat = 0

    var body: some View {
        let rows = PromptBannerContent(connection, coordinator: coordinator).rows
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows, id: \.kind) { row($0) }
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            // The pane takes the ideal height, which has to be the one for the width that the pane gives.
            .frame(minWidth: 0, idealWidth: width > 0 ? width : nil, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .background(.orange.opacity(0.12))
            .border(.orange, width: contrast == .increased ? 1 : 0)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("connection.banner")
        }
    }

    private func row(_ row: PromptBannerContent.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The text says the same.
            Image(systemName: row.kind.symbol).foregroundStyle(row.kind == .notice ? Color.secondary : .orange)
                .accessibilityHidden(true)
            Text(verbatim: row.text).lineLimit(4).fixedSize(horizontal: false, vertical: true).help(row.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            if row.kind == .attention {
                Button(String(localized: "banner.review", bundle: .module)) {
                    coordinator.review(connection, in: window)
                }
                .accessibilityIdentifier("connection.review")
            }
        }
    }
}

/// Gives the banner the height of what it says. The pane sets the width.
final class PromptBannerController: NSViewController {
    /// An empty one would otherwise still be a group for VoiceOver. What is in it are elements of their own.
    private final class HostingView: NSHostingView<PromptBanner> {
        override func isAccessibilityElement() -> Bool { false }
    }

    private let banner: PromptBanner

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
        case .attention: "person.crop.circle.badge.exclamationmark"
        case .lostQuestion: "bolt.horizontal.circle"
        case .notice: "info.circle"
        case .keyNotSaved: "exclamationmark.triangle.fill"
        }
    }
}
