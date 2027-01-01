import ConnectionStore
import VFS

extension WindowModel {
    /// Adds the selection of the active pane, with the folder of the other one. Nothing else would show that it worked,
    /// so the transfer panel opens.
    func prepare(_ operation: PreparedTransfer.Operation) {
        let tab = pane(activePane).currentTab
        let sources = tab.selectedEntries.compactMap(tab.path(of:)).map {
            Location(fileSystem: tab.location.fileSystem, path: $0)
        }
        guard let prepared, !sources.isEmpty else { return }
        prepared.add(operation, sources, to: pane(activePane.other).currentTab.location)
        bottomPanel.tab = .transfers
    }

    /// Go. The panel shows what stays, and why.
    public func startPrepared() {
        guard let prepared else { return }
        Task {
            await prepared.go(from: id)
            if !prepared.reasons.isEmpty { bottomPanel.tab = .transfers }
        }
    }

    var stateForPrepared: CommandState {
        guard let prepared else { return .disabled(.notAvailableYet) }
        return prepared.entries.isEmpty || prepared.isStarting ? .disabled(.nothingPrepared) : .enabled
    }
}
