import VFS

/// The terminal panel of the window and its two commands.
extension WindowModel {
    private var location: Location { pane(activePane).currentTab.location }

    /// The session that shows in the panel, or would.
    public var terminal: TerminalSession? { terminals?.session(in: id) }

    /// Of Open Terminal Here.
    var stateForTerminal: CommandState {
        guard let remote, terminals != nil else { return .disabled(.notAvailableYet) }
        guard let connection = location.fileSystem.connectionID else { return .disabled(.notOnServer) }
        guard let spec = remote.connection(connection) else { return .disabled(.connectionUnknown) }
        guard spec.options.ssh != nil else { return .disabled(.noShell) }
        return remote.state(of: connection) == .connected ? .enabled : .disabled(.notConnected)
    }

    func openTerminal() {
        guard let connection = location.fileSystem.connectionID else { return }
        terminals?.open(connection, in: location.path, window: id)
        bottomPanel.tab = .terminal
        bottomPanelHasFocus = true
    }

    /// Shows the session of the server in the active pane, and opens one if there is none.
    func showTerminal() {
        guard bottomPanel.tab != .terminal else {
            bottomPanel.tab = nil
            return
        }
        let connection = location.fileSystem.connectionID
        if let session = terminals?.sessions(in: id).last(where: { $0.connection == connection }) {
            if terminal?.connection != connection { terminals?.show(session) }
        } else if stateForTerminal.isEnabled {
            openTerminal()
        }
        bottomPanel.tab = .terminal
        if terminal != nil { bottomPanelHasFocus = true } else { leaveEmptyTerminal() }
    }

    /// The session that shows.
    public func closeTerminal() {
        guard let terminal else { return }
        let hadFocus = bottomPanelHasFocus
        terminals?.close(terminal)
        if hadFocus, self.terminal == nil {
            bottomPanelHasFocus = true
            leaveEmptyTerminal()
        }
    }

    /// Nothing in it takes the keyboard.
    private func leaveEmptyTerminal() {
        guard bottomPanelHasFocus else { return }
        bottomPanelHasFocus = false
        onFocusFileView?()
    }
}
