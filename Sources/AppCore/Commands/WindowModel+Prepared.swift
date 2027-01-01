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

    func stateForLists(_ command: Command) -> CommandState {
        guard let prepared else { return .disabled(.notAvailableYet) }
        let reason: CommandState.DisabledReason? =
            switch command {
            case .saveTransferList:
                switch prepared.refusalToSave {
                case .moveIsPrepared: .moveIsPrepared
                case .listsAreNotRead: .listsAreNotRead
                case .nothingPrepared, .nameIsEmpty, .nameIsTaken: .nothingPrepared
                case nil: nil
                }
            case .openTransferList: prepared.isStarting ? .nothingPrepared : nil
            default: prepared.savedLists.isEmpty ? .noTransferLists : nil
            }
        return CommandState(disabledReason: reason)
    }
}

public enum TransferListSheet: Identifiable, Sendable {
    case save, manage

    public var id: Self { self }
}
