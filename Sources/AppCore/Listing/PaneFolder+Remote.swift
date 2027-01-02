import EngineProtocol
import VFS

/// A pane on a server (ui.md sections 1.6 and 2.2).
extension PaneFolder {
    /// That of the current tab. nil for a folder on the Mac, as all of these are.
    public var connection: ConnectionID? { tab.location.fileSystem.connectionID }

    /// nil also when it has not been connected in this run of the app.
    public var connectionState: ConnectionState? { connection.flatMap { remote?.state(of: $0) } }

    /// The name of the connection, or of the SMB connection whose share is being mounted for the tab. nil also for one
    /// that is no longer known.
    public var serverName: String? { tab.shareMount?.name ?? connection.flatMap { remote?.connection($0)?.name } }

    /// The connection is still known.
    public var canConnect: Bool { connection.flatMap { remote?.connection($0) } != nil }

    /// Neither saved nor connected in this run of the app. False until the saved ones have been read.
    public var isUnsaved: Bool { remote?.hasReadLibrary == true && !canConnect }

    /// The server could not be reached, and there are no rows from before, as after a first connect.
    public var isOfflineWithoutRows: Bool {
        connectionState?.paneState == .offline && tab.listings.allSatisfy(\.entries.isEmpty)
    }

    /// A folder on a server whose connection is not open connects when the pane first shows it: in the background if the
    /// tab is a restored one, so that no sheet comes, else as the user's own request. The same visit never does it again.
    func connectIfFirstShown(_ tab: TabModel) {
        guard let remote, let connection = tab.location.fileSystem.connectionID else { return }
        let (isFirst, isRestored) = (tab.shownVisit != tab.visit, tab.isUnchecked)
        tab.shownVisit = tab.visit
        tab.isUnchecked = false
        guard isFirst, !remote.isOpen(connection) else { return }
        if isRestored {
            remote.restore(connection)
        } else {
            remote.reconnect(connection, in: window.id)
        }
    }
}

extension FileSystemID {
    /// False for a server that is not connected: the engine would connect for any question about its folders, and ask the
    /// user nowhere but in the banner.
    @MainActor func isReachable(through remote: RemoteConnections?) -> Bool {
        guard let remote, let connectionID else { return true }
        return remote.state(of: connectionID) == .connected
    }

    var isArchive: Bool { if case .archive = self { true } else { false } }
}
