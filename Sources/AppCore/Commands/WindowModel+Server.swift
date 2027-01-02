import EngineProtocol
import VFS

/// The commands of the Server menu that are about one connection, and what the connection of the tab changes for others.
extension WindowModel {
    private var tab: TabModel { pane(activePane).currentTab }
    private var connection: ConnectionID? { tab.location.fileSystem.connectionID }
    /// The SMB connection whose share the tab shows. Disconnect ejects it.
    private var share: ConnectionID? { remote?.share(showing: tab.location) }

    func performOnServer(_ command: Command) {
        guard let remote else { return }
        switch command {
        case .connectToServer: connectSheet = QuickConnectModel(settings: settings) { remote.saved }
        case .connect(let id): onConnect?(id)
        case .disconnect: if let connection = connection ?? share { remote.disconnect(connection, from: id) }
        case .reconnect: if let connection { remote.reconnect(connection, in: id) }
        default: break
        }
    }

    func stateOnServer(_ command: Command) -> CommandState {
        guard let remote else { return .disabled(.notAvailableYet) }
        switch command {
        case .connectToServer: return .enabled
        case .connect(let id): return remote.connection(id) == nil ? .disabled(.connectionUnknown) : .enabled
        default: break
        }
        if command == .disconnect {
            guard let connection = connection ?? share else { return .disabled(.notOnServer) }
            return remote.isOpen(connection) ? .enabled : .disabled(.notConnected)
        }
        guard let connection else { return .disabled(.notOnServer) }
        if remote.state(of: connection) == .connected { return .disabled(.alreadyConnected) }
        return remote.connection(connection) == nil ? .disabled(.connectionUnknown) : .enabled
    }

    /// Why nothing can be changed in the folder of the tab, whatever the folder is.
    var reasonOfServer: CommandState.DisabledReason? {
        tab.location.fileSystem.isReachable(through: remote) ? nil : .notConnected
    }

    /// Connects instead of reading the folder, which is read when that has succeeded. False when there is no need to.
    func reconnectToReload() -> Bool {
        guard let remote, let connection, remote.state(of: connection) != .connected else { return false }
        remote.reconnect(connection, in: id)
        return true
    }

    // MARK: - Esc

    /// Also while an SMB share is being mounted for the tab.
    var isConnecting: Bool {
        tab.shareMount != nil || connection.flatMap { remote?.state(of: $0) } == .connecting
    }

    /// As `TabModel.cancel`. While the connection is connecting, it also ends, unless the tab has left and another one is
    /// on it. With rows from before or without an earlier folder the tab stays. A mount for the tab ends, and the tab
    /// stays where it is.
    func cancel() {
        if let mount = tab.shareMount { return mount.task.cancel() }
        guard isConnecting, !tab.hasOpenFilter, tab.search == nil, let connection else { return tab.cancel() }
        let leaves = tab.canCancelLoading
        if leaves {
            tab.cancel()
            // Esc ends a connect and starts none: an earlier folder on another closed server waits for Connect.
            tab.shownVisit = tab.visit
        }
        if !leaves || !isInOpenTab(connection) { remote?.cancelConnect(connection) }
    }
}
