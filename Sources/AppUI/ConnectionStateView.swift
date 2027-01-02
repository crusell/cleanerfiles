import AppCore
import EngineProtocol
import SwiftUI

/// Not Connected and Connecting (design-spec.md section 9.2, mockup 03). Their texts follow the connection.
struct ConnectionStateView: View {
    let folder: PaneFolder
    let isConnecting: Bool
    let perform: (Command) -> Void

    var body: some View {
        let server = folder.serverName.map { VisibleName.isolated($0) }
        if isConnecting {
            VStack(spacing: 12) {
                // The title says it.
                ProgressView().accessibilityHidden(true)
                Text(Self.connecting(to: server)).font(.title3).multilineTextAlignment(.center)
                Button(String(localized: "state.connecting.cancel", bundle: .module)) { perform(.cancel) }
            }
            .padding()
        } else {
            ContentUnavailableView {
                Label(String(localized: "state.notConnected.title", bundle: .module), systemImage: "server.rack")
            } description: {
                if folder.isUnsaved {
                    Text("state.notConnected.unsaved", bundle: .module)
                } else {
                    Text(Self.reason(folder.connectionState, server: server))
                    if let keys = folder.window.settings.shortcuts.chords(for: .connectToServer).first?.symbols {
                        Text("state.notConnected.hint \(keys)", bundle: .module)
                    }
                }
            } actions: {
                if folder.canConnect {
                    // Not the default button of the window: Return would then connect from a text field or the other pane.
                    Button(String(localized: "state.notConnected.connect", bundle: .module)) { perform(.reconnect) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    static func connecting(to server: String?) -> String {
        guard let server else { return String(localized: "state.connecting.title", bundle: .module) }
        return String(localized: "state.connecting.titleNamed \(server)", bundle: .module)
    }

    /// Why there is no connection.
    static func reason(_ state: ConnectionState?, server: String?) -> String {
        guard let server else { return String(localized: "state.notConnected.unnamed", bundle: .module) }
        return switch state {
        case .disconnected(.requested): String(localized: "state.notConnected.requested \(server)", bundle: .module)
        case .disconnected(.idle): String(localized: "state.notConnected.idle \(server)", bundle: .module)
        case .disconnected(.failed(.cancelled)):
            String(localized: "state.notConnected.cancelled \(server)", bundle: .module)
        default: String(localized: "state.notConnected.restored \(server)", bundle: .module)
        }
    }
}
