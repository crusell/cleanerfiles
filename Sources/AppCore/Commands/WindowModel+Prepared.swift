import ConnectionStore
import VFS

extension WindowModel {
    /// Adds the selection of the active pane, with the folder of the other one. Nothing else would show that it worked,
    /// so the transfer panel opens.
    func prepare(_ operation: PreparedTransfer.Operation) {
        let sources = pane(activePane).currentTab.selectedLocations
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

    /// The panel shows what was added.
    func openTransferList(_ name: String) {
        prepared?.openList(named: name)
        bottomPanel.tab = .transfers
    }

    /// If the file cannot be written, the panel says so.
    public func saveTransferList(as name: String, replacing: Bool) throws(PreparedTransfersModel.ListRefusal) {
        guard let prepared else { return }
        try prepared.saveList(as: name, replacing: replacing)
        Task {
            await prepared.saved()
            if prepared.problem == .notSaved { bottomPanel.tab = .transfers }
        }
    }

    func stateForLists(_ command: Command) -> CommandState {
        guard let prepared else { return .disabled(.notAvailableYet) }
        let reason: CommandState.DisabledReason? =
            switch command {
            case .saveTransferList: prepared.refusalToSave
            case .openTransferList: prepared.isStarting ? .nothingPrepared : nil
            default:
                if !prepared.canKeepLists {
                    .listsAreNotRead
                } else if prepared.savedLists.isEmpty {
                    .noTransferLists
                } else {
                    nil
                }
            }
        return CommandState(disabledReason: reason)
    }
}

public enum TransferListSheet: Identifiable, Sendable {
    case save, manage

    public var id: Self { self }
}
