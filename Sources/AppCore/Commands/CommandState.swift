/// How a menu item, button or palette row shows a command.
public struct CommandState: Equatable, Sendable {
    /// The text for the user belongs to whoever shows it.
    public enum DisabledReason: Hashable, Sendable {
        case noEarlierFolder, noLaterFolder, topFolder, nothingSelected, nothingToCancel, readOnly, keyIsInUse
        /// Servers and archives.
        case searchIsLocalOnly
        /// Icons and columns, while the results of a search show.
        case resultsAreAList
        /// Rename takes one item.
        case severalSelected
        /// Rename Items… takes several.
        case oneSelected
        case nameIsBeingEdited
        /// Results come from many folders, so there is none to put an item into.
        case resultsAreShown
        /// Paste takes files and folders only.
        case nothingToPaste
        case nothingToUndo
        /// Or Go is under way.
        case nothingPrepared
        /// A list holds copies only.
        case moveIsPrepared
        /// The file could not be read, or not yet, and so a new list would not be kept.
        case listsAreNotRead
        case noTransferLists
        /// The last undo or redo has not ended.
        case undoIsUnderWay
        case cannotUndo(UndoObstacle)
        /// Disconnect and Reconnect, in a folder on the Mac.
        case notOnServer
        case notConnected
        case alreadyConnected
        /// It was deleted, or not saved in an earlier run of the app.
        case connectionUnknown
        /// No address that Connect to Server reads says how to connect.
        case noAddress
        /// Open Terminal Here, on a server that is not reached over SSH.
        case noShell
        /// The window is too narrow.
        case noRoomForInspector
        /// Open With and Share…, for an item on a server or in an archive.
        case onlyOnMac
        /// A pane keeps its last tab.
        case onlyTab
        case onePaneShows
        case notAvailableYet
    }

    /// Why the command is disabled; nil when it is enabled.
    public var disabledReason: DisabledReason?
    public var isChecked: Bool

    public var isEnabled: Bool { disabledReason == nil }

    public init(disabledReason: DisabledReason? = nil, isChecked: Bool = false) {
        self.disabledReason = disabledReason
        self.isChecked = isChecked
    }

    public static let enabled = CommandState()

    public static func disabled(_ reason: DisabledReason) -> CommandState {
        CommandState(disabledReason: reason)
    }
}
