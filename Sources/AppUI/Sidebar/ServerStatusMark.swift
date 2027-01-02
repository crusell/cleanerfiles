import AppCore
import EngineProtocol
import SwiftUI
import VFS

/// The mark at the end of a server's row (design-spec.md section 4.3).
struct ServerStatusMark: View {
    enum Status: CaseIterable {
        case notConnected, connecting, connected, reconnecting, lost, disconnected

        init(_ state: ConnectionState?) {
            guard let state else {
                self = .notConnected
                return
            }
            self =
                switch state.paneState {
                case nil: .connected
                case .connecting: .connecting
                case .reconnecting: .reconnecting
                case .offline, .error: .lost
                default: .disconnected
                }
        }

        /// Also the VoiceOver value of the row.
        var text: String {
            switch self {
            case .notConnected: String(localized: "connections.status.none", bundle: .module)
            case .connecting: String(localized: "connections.status.connecting", bundle: .module)
            case .connected: String(localized: "connections.status.connected", bundle: .module)
            case .reconnecting: String(localized: "connections.status.reconnecting", bundle: .module)
            case .lost: String(localized: "sidebar.status.offline", bundle: .module)
            case .disconnected: String(localized: "sidebar.status.disconnected", bundle: .module)
            }
        }

        /// `withoutColour`: Differentiate Without Colour is on, so the shape alone has to tell.
        func symbol(withoutColour: Bool) -> String {
            switch self {
            case .notConnected, .disconnected: "circle"
            case .connected: "circle.fill"
            case .connecting, .reconnecting: withoutColour ? "circle.dotted" : "circle.fill"
            case .lost: withoutColour ? "exclamationmark.circle.fill" : "circle.fill"
            }
        }

        var colour: Color {
            switch self {
            case .notConnected, .disconnected: .secondary
            case .connected: .green
            case .connecting, .reconnecting: .orange
            case .lost: .red
            }
        }

        var isBusy: Bool { self == .connecting || self == .reconnecting }
    }

    let status: Status

    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var withoutColour

    var body: some View {
        Image(systemName: status.symbol(withoutColour: withoutColour))
            .imageScale(.small)
            .foregroundStyle(status.colour)
            .symbolEffect(.pulse, isActive: status.isBusy && !reducesMotion)
            .help(status.text)
            // The row says it as its value.
            .accessibilityHidden(true)
    }
}
