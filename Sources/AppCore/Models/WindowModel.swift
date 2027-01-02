import Foundation
import LocalFS
import Observation
import VFS

public typealias WindowID = UUID

/// One main window: two panes, which of them is active and how they are laid out (ui.md section 2.1).
@MainActor @Observable
public final class WindowModel {
    public let id: WindowID
    public let panes: (first: PaneModel, second: PaneModel)
    public var activePane = PaneSide.first
    public var layout = PaneLayout.sideBySide
    public var density = Density.regular
    /// The tab strip then also shows for one tab.
    public var showsTabBar = false
    public nonisolated static let listTextSizes = 10...18
    /// In points, always within `listTextSizes`.
    public var listTextSize: Int {
        get { textSize }
        set { textSize = min(max(newValue, Self.listTextSizes.lowerBound), Self.listTextSizes.upperBound) }
    }
    private var textSize = 13
    package static let iconSizes = [48, 64, 96, 128]
    /// Of the icon view, in points, always one of `iconSizes`. Another value is ignored.
    package var iconSize: Int {
        get { sizeOfIcons }
        set { if Self.iconSizes.contains(newValue) { sizeOfIcons = newValue } }
    }
    private var sizeOfIcons = 64
    public var sidebarVisible = true {
        didSet { leaveHiddenSidebar() }
    }
    /// False in a window that is too narrow for the sidebar. Set by whoever lays out the window.
    public var hasRoomForSidebar = true {
        didSet { leaveHiddenSidebar() }
    }
    var showsSidebar: Bool { sidebarVisible && hasRoomForSidebar }
    public var inspectorVisible = false {
        didSet { leaveHiddenInspector() }
    }
    /// As `hasRoomForSidebar`.
    public var hasRoomForInspector = true {
        didSet { leaveHiddenInspector() }
    }
    var showsInspector: Bool { inspectorVisible && hasRoomForInspector }
    /// Follows the focus, and setting it moves the focus.
    public var sidebarHasFocus = false
    /// As `sidebarHasFocus`.
    public var inspectorHasFocus = false
    /// Hiding it moves the focus to the active pane.
    public var bottomPanel = BottomPanelState() {
        didSet {
            guard oldValue.tab != nil, bottomPanel.tab == nil else { return }
            bottomPanelHasFocus = false
            onFocusFileView?()
        }
    }
    /// Follows the focus, and setting it moves the focus, as `sidebarHasFocus` does.
    public var bottomPanelHasFocus = false
    /// The part of the pane area that the first pane has when both show, from 0 to 1.
    public var paneSplit = 0.5
    /// The place and size on the screen, as AppKit writes them. Set by whoever shows the window.
    public var frame: String?
    /// Set by whoever sees the first responder.
    public var keyFocus = KeyFocus.elsewhere
    /// Whether a sheet or an alert hangs on the window and has its keyboard. `keyFocus` knows nothing of it. Set by
    /// whoever shows the window.
    public var hasSheet = false
    /// As `hasSheet`: the command palette is open over the window.
    public var hasPalette = false
    /// No command of the menus or the file view is for the window then.
    public var isCovered: Bool { hasSheet || hasPalette }
    /// Asks whoever shows the window to close it, which it may refuse.
    @ObservationIgnored public var onCloseRequest: (() -> Void)?
    /// Carries out a command that only the app can do, such as to open another window. Set by `MainWindows`.
    @ObservationIgnored public var onAppCommand: ((Command) -> Void)?
    /// Moves the focus to the file view of the active pane.
    @ObservationIgnored public var onFocusFileView: (() -> Void)?
    /// Lets the user type a folder for the active pane.
    @ObservationIgnored public var onGoToFolder: (() -> Void)?
    /// Opens the command palette, or closes it.
    @ObservationIgnored public var onCommandPalette: (() -> Void)?
    /// Moves the focus to the search field of the toolbar. False when the field is not there.
    @ObservationIgnored public var onFind: (() -> Bool)?
    /// Moves the focus to the filter field of the active pane.
    @ObservationIgnored public var onFilterInPane: (() -> Void)?
    /// Shows or hides the preview of what is selected in the active pane.
    @ObservationIgnored public var onQuickLook: (() -> Void)?
    /// Opens the context menu of the selection in the active pane, or of the folder when nothing is selected.
    @ObservationIgnored public var onOpenContextMenu: (() -> Void)?
    /// Opens the share picker of macOS at the selection of the active pane.
    @ObservationIgnored public var onShare: (() -> Void)?
    /// Opens a window that begins with this tab, which has left its pane. Set by `MainWindows`.
    @ObservationIgnored var onTabForNewWindow: ((TabModel) -> Void)?
    /// Opens the selection of the active pane when it is not one folder.
    @ObservationIgnored var onOpen: (() -> Void)?
    /// Opens a connection in the active pane.
    @ObservationIgnored var onConnect: ((ConnectionID) -> Void)?
    /// Opens a sync window: nil with the folders of the two panes, else of this preset. nil without an engine.
    @ObservationIgnored var onSync: ((SyncPresetID?) -> Void)?
    /// Whether a tab of any window is on this connection.
    @ObservationIgnored var isInOpenTab: (ConnectionID) -> Bool = { _ in false }

    let homeFolder: VFSPath
    public let recentFolders: RecentFolders
    public let settings: SettingsModel
    /// The queue of the app. nil without an engine.
    public let transfers: TransferQueueModel?
    /// Those of the app. nil without an engine.
    public internal(set) var prepared: PreparedTransfersModel?
    /// The Prepared section of the transfer panel.
    public var preparedListHasFocus = false
    /// To be shown over the window.
    public var transferListSheet: TransferListSheet?
    /// Those of the app. nil where nothing connects.
    public internal(set) var remote: RemoteConnections?
    /// The sessions of the terminal panel. Shared by all windows. nil where nothing connects.
    public internal(set) var terminals: TerminalSessionModel? { didSet { followInTerminal() } }
    /// The Connect to Server sheet, to be shown over the window.
    public var connectSheet: QuickConnectModel?
    /// Rename Items…, while its sheet is open.
    public internal(set) var batchRename: BatchRenameModel?
    /// Select by Pattern…, while its sheet is open.
    public internal(set) var patternSelection: PatternSelection?
    /// Those of Open With. nil until the window has them.
    var applications: Applications?
    public let fileCommands: FileCommandsModel
    /// The same one in all windows.
    public let pasteboard: PasteboardModel
    /// Of the drags over this window.
    package let springLoading: SpringLoading
    /// Where promised files are received, the same one in all windows. nil where none can be.
    package let staging: DropStaging?
    public let undo: UndoModel
    /// nil until the window has what it needs to read items.
    public internal(set) var inspector: InspectorModel?
    /// The files of servers that Quick Look shows. Shared by all windows. nil without an engine.
    public internal(set) var previews: QuickLookCache?
    /// The files of servers that are open in an editor. Shared by all windows. nil without an engine.
    public internal(set) var remoteEdits: RemoteEditRegistry?
    /// Shared by all windows. nil without an engine.
    var folderSizes: FolderSizes?

    package init(
        id: WindowID = WindowID(), first: PaneModel, second: PaneModel, homeFolder: VFSPath = LocalFS.homeFolder,
        recentFolders: RecentFolders = RecentFolders(), settings: SettingsModel = SettingsModel(),
        transfers: TransferQueueModel? = nil, pasteboard: PasteboardModel = PasteboardModel(),
        staging: DropStaging? = nil, springLoading: SpringLoading = SpringLoading()
    ) {
        self.id = id
        panes = (first, second)
        self.homeFolder = homeFolder
        self.recentFolders = recentFolders
        self.settings = settings
        self.transfers = transfers
        self.pasteboard = pasteboard
        self.staging = staging
        self.springLoading = springLoading
        fileCommands = FileCommandsModel(transfers: transfers)
        undo = UndoModel(window: id, transfers: transfers, staging: staging)
        fileCommands.window = self
        undo.onPrompt = { [weak fileCommands] in fileCommands?.show($0) }
    }

    public func pane(_ side: PaneSide) -> PaneModel {
        switch side {
        case .first: panes.first
        case .second: panes.second
        }
    }

    public var visiblePanes: [PaneSide] {
        layout == .single ? [activePane] : [.first, .second]
    }

    /// Held by the listings of all tabs, which are not observable. Setting it changes every tab of the window. A search
    /// leaves hidden items out itself, so results are searched for again.
    public var showsHiddenFiles: Bool {
        get {
            access(keyPath: \.showsHiddenFiles)
            return pane(activePane).currentTab.listing.arrangement.showsHiddenFiles
        }
        set {
            withMutation(keyPath: \.showsHiddenFiles) {
                for tab in panes.first.tabs + panes.second.tabs {
                    guard tab.listing.arrangement.showsHiddenFiles != newValue else { continue }
                    for listing in tab.listings { listing.arrangement.showsHiddenFiles = newValue }
                    if tab.showsResults { tab.listing.reload() }
                }
            }
        }
    }

    /// Whether the tab has the row ".." above its items. The setting comes first, so that nothing else is read while it
    /// is off.
    package func hasParentRow(_ tab: TabModel) -> Bool {
        settings.showsParentFolderRow && tab.location.path.parent != nil && !tab.showsResults
            && tab.shownViewMode != .columns
    }

    /// Whether the keyboard is at that row.
    package func isAtParentRow(_ tab: TabModel) -> Bool {
        hasParentRow(tab) && tab.isAtParentRow
    }

    private func leaveHiddenSidebar() {
        guard sidebarHasFocus, !showsSidebar else { return }
        sidebarHasFocus = false
        onFocusFileView?()
    }

    private func leaveHiddenInspector() {
        guard inspectorHasFocus, !showsInspector else { return }
        inspectorHasFocus = false
        onFocusFileView?()
    }

    private enum Region: Equatable {
        case sidebar
        case pane(PaneSide)
        case bottomPanel
        case inspector
    }

    /// Moves the focus by `step` among the visible regions: the sidebar, the panes, the bottom panel and the inspector.
    func moveFocus(by step: Int) {
        let regions =
            (showsSidebar ? [Region.sidebar] : []) + visiblePanes.map(Region.pane)
            + (bottomPanel.tab == nil || bottomPanel.tab == .terminal && terminal == nil ? [] : [.bottomPanel])
            + (showsInspector ? [.inspector] : [])
        let focused: Region =
            sidebarHasFocus
            ? .sidebar
            : bottomPanelHasFocus ? .bottomPanel : inspectorHasFocus ? .inspector : .pane(activePane)
        let current = regions.firstIndex(of: focused) ?? 0
        switch regions[(current + step + regions.count) % regions.count] {
        case .pane(let side):
            activePane = side
            onFocusFileView?()
            (bottomPanelHasFocus, inspectorHasFocus) = (false, false)
        case .sidebar:
            (bottomPanelHasFocus, inspectorHasFocus) = (false, false)
            sidebarHasFocus = true
        case .bottomPanel:
            (sidebarHasFocus, inspectorHasFocus) = (false, false)
            bottomPanelHasFocus = true
        case .inspector:
            (sidebarHasFocus, bottomPanelHasFocus) = (false, false)
            inspectorHasFocus = true
        }
    }

    public func switchPane() {
        activePane = activePane.other
    }

    /// Closing a pane's only tab asks the window to close instead, and keeps the tab.
    public func closeTab(at index: Int, in side: PaneSide) {
        if pane(side).removeTab(at: index) == nil {
            onCloseRequest?()
        }
    }

    /// Does nothing for a pane's only tab. The active pane does not change.
    public func moveTabToOtherPane(at index: Int, from side: PaneSide) {
        guard let tab = pane(side).removeTab(at: index) else { return }
        pane(side.other).addTab(tab)
    }
}
