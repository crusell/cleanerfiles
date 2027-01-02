import AppCore

extension CommandState.DisabledReason {
    /// A few words for the end of a row in the command palette.
    var text: String {
        switch self {
        case .noEarlierFolder: String(localized: "palette.reason.noEarlierFolder", bundle: .module)
        case .noLaterFolder: String(localized: "palette.reason.noLaterFolder", bundle: .module)
        case .topFolder: String(localized: "palette.reason.topFolder", bundle: .module)
        case .nothingSelected: String(localized: "palette.reason.nothingSelected", bundle: .module)
        case .nothingToCancel: String(localized: "palette.reason.nothingToCancel", bundle: .module)
        case .readOnly: String(localized: "palette.reason.readOnly", bundle: .module)
        case .keyIsInUse: String(localized: "palette.reason.keyIsInUse", bundle: .module)
        case .searchIsLocalOnly: String(localized: "palette.reason.searchIsLocalOnly", bundle: .module)
        case .resultsAreAList: String(localized: "palette.reason.resultsAreAList", bundle: .module)
        case .severalSelected: String(localized: "palette.reason.severalSelected", bundle: .module)
        case .oneSelected: String(localized: "palette.reason.oneSelected", bundle: .module)
        case .nameIsBeingEdited: String(localized: "palette.reason.nameIsBeingEdited", bundle: .module)
        case .resultsAreShown: String(localized: "palette.reason.resultsAreShown", bundle: .module)
        case .nothingToPaste: String(localized: "palette.reason.nothingToPaste", bundle: .module)
        case .nothingToUndo: String(localized: "palette.reason.nothingToUndo", bundle: .module)
        case .nothingPrepared: String(localized: "palette.reason.nothingPrepared", bundle: .module)
        case .moveIsPrepared: String(localized: "palette.reason.moveIsPrepared", bundle: .module)
        case .listsAreNotRead: String(localized: "palette.reason.listsAreNotRead", bundle: .module)
        case .noTransferLists: String(localized: "palette.reason.noTransferLists", bundle: .module)
        case .undoIsUnderWay: String(localized: "palette.reason.undoIsUnderWay", bundle: .module)
        case .cannotUndo: String(localized: "palette.reason.cannotUndo", bundle: .module)
        case .notOnServer: String(localized: "palette.reason.notOnServer", bundle: .module)
        case .notConnected: String(localized: "palette.reason.notConnected", bundle: .module)
        case .alreadyConnected: String(localized: "palette.reason.alreadyConnected", bundle: .module)
        case .connectionUnknown: String(localized: "palette.reason.connectionUnknown", bundle: .module)
        case .noRoomForInspector: String(localized: "palette.reason.noRoomForInspector", bundle: .module)
        case .onlyOnMac: String(localized: "palette.reason.onlyOnMac", bundle: .module)
        case .noShell: String(localized: "palette.reason.noShell", bundle: .module)
        case .noAddress: String(localized: "palette.reason.noAddress", bundle: .module)
        case .onlyTab: String(localized: "palette.reason.onlyTab", bundle: .module)
        case .onePaneShows: String(localized: "palette.reason.onePaneShows", bundle: .module)
        case .notAvailableYet: String(localized: "palette.reason.notAvailableYet", bundle: .module)
        }
    }
}
