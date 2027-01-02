extension WindowModel {
    /// Of Synchronise Folders… and of a preset. What the panes show does not matter: the setup step says what cannot be
    /// synchronised.
    func stateForSync(_ command: Command) -> CommandState {
        guard onSync != nil else { return .disabled(.notAvailableYet) }
        // It has been deleted.
        if case .runSyncPreset(let preset) = command, remote?.syncPreset(preset) == nil {
            return .disabled(.connectionUnknown)
        }
        return .enabled
    }
}
