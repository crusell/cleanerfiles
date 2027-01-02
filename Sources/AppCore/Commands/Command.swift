import Foundation
import VFS

public typealias SyncPresetID = UUID

/// Every user action that is not plain text editing (ui.md section 1.5): one case for each item of ui.md section 3.1.
public enum Command: Hashable, Sendable {
    case settings, hide, hideOthers, quit

    case newWindow, newTab, newFolder, newFile, open, editInExternalEditor, quickLook, copyToOtherPane
    case openWith(Application)
    case moveToOtherPane, prepareCopyToOtherPane, prepareMoveToOtherPane, rename, batchRename, duplicate
    case extractHere, extractToOtherPane, share, getInfo, calculateSize, trashOrDelete, deleteImmediately,
        closeTab,
        closeWindow

    case undo, redo, cut, copy, paste, moveItemHere, copyPath, copyURL, selectAll, selectByPattern, invertSelection
    case deselectAll, moveFocusRowUp, moveFocusRowDown, toggleFocusRow, toggleFocusRowAndMoveDown, find, filterInPane

    case showHiddenFiles, showParentFolderRow, bigger, smaller, showSidebar, showInspector, showTransfers, showTerminal,
        showTabBar
    case swapPanes, equalisePanes, commandPalette, customiseToolbar, enterFullScreen
    case setViewMode(ViewMode)
    case sortBy(SortKey)
    case setDensity(Density)
    case setLayout(PaneLayout)

    case back, forward, enclosingFolder, switchPane, sameFolderInOtherPane, focusNextRegion, focusPreviousRegion
    case home, desktop, documents, downloads, goToFolder, reload
    case go(Location)

    case connectToServer, connections, disconnect, reconnect, openTerminalHere, synchroniseFolders
    case startPreparedTransfers, saveTransferList, manageTransferLists, pauseAllTransfers, resumeAllTransfers
    case clearCompletedTransfers
    /// By name.
    case openTransferList(String)
    case connect(ConnectionID)
    case runSyncPreset(SyncPresetID)

    case minimise, zoom, showPreviousTab, showNextTab, moveTabToOtherPane, moveTabToNewWindow

    case help, keyboardShortcuts

    case openContextMenu, cancel

    /// Stable, because the user's own shortcuts are stored under it. A folder, server, list, preset or app is not part of it.
    public var id: String {
        switch self {
        case .settings: "app.settings"
        case .hide: "app.hide"
        case .hideOthers: "app.hideOthers"
        case .quit: "app.quit"
        case .newWindow: "file.newWindow"
        case .newTab: "file.newTab"
        case .newFolder: "file.newFolder"
        case .newFile: "file.newFile"
        case .open: "file.open"
        case .editInExternalEditor: "file.editInExternalEditor"
        case .quickLook: "file.quickLook"
        case .copyToOtherPane: "file.copyToOtherPane"
        case .moveToOtherPane: "file.moveToOtherPane"
        case .prepareCopyToOtherPane: "file.prepareCopyToOtherPane"
        case .prepareMoveToOtherPane: "file.prepareMoveToOtherPane"
        case .rename: "file.rename"
        case .batchRename: "file.batchRename"
        case .duplicate: "file.duplicate"
        case .extractHere: "file.extractHere"
        case .extractToOtherPane: "file.extractToOtherPane"
        case .openWith: "file.openWith"
        case .share: "file.share"
        case .getInfo: "file.getInfo"
        case .calculateSize: "file.calculateSize"
        case .trashOrDelete: "file.trashOrDelete"
        case .deleteImmediately: "file.deleteImmediately"
        case .closeTab: "file.closeTab"
        case .closeWindow: "file.closeWindow"
        case .undo: "edit.undo"
        case .redo: "edit.redo"
        case .cut: "edit.cut"
        case .copy: "edit.copy"
        case .paste: "edit.paste"
        case .moveItemHere: "edit.moveItemHere"
        case .copyPath: "edit.copyPath"
        case .copyURL: "edit.copyURL"
        case .selectAll: "edit.selectAll"
        case .selectByPattern: "edit.selectByPattern"
        case .invertSelection: "edit.invertSelection"
        case .deselectAll: "edit.deselectAll"
        case .moveFocusRowUp: "edit.moveFocusRowUp"
        case .moveFocusRowDown: "edit.moveFocusRowDown"
        case .toggleFocusRow: "edit.toggleFocusRow"
        case .toggleFocusRowAndMoveDown: "edit.toggleFocusRowAndMoveDown"
        case .find: "edit.find"
        case .filterInPane: "edit.filterInPane"
        case .showHiddenFiles: "view.showHiddenFiles"
        case .showParentFolderRow: "view.showParentFolderRow"
        case .bigger: "view.bigger"
        case .smaller: "view.smaller"
        case .showSidebar: "view.showSidebar"
        case .showInspector: "view.showInspector"
        case .showTransfers: "view.showTransfers"
        case .showTerminal: "view.showTerminal"
        case .showTabBar: "view.showTabBar"
        case .swapPanes: "view.swapPanes"
        case .equalisePanes: "view.equalisePanes"
        case .commandPalette: "view.commandPalette"
        case .customiseToolbar: "view.customiseToolbar"
        case .enterFullScreen: "view.enterFullScreen"
        case .setViewMode(.list): "view.asList"
        case .setViewMode(.columns): "view.asColumns"
        case .setViewMode(.icons): "view.asIcons"
        case .sortBy(.name): "view.sortBy.name"
        case .sortBy(.modified): "view.sortBy.modified"
        case .sortBy(.created): "view.sortBy.created"
        case .sortBy(.size): "view.sortBy.size"
        case .sortBy(.kind): "view.sortBy.kind"
        case .setDensity(.compact): "view.density.compact"
        case .setDensity(.regular): "view.density.regular"
        case .setDensity(.comfortable): "view.density.comfortable"
        case .setLayout(.sideBySide): "view.layout.sideBySide"
        case .setLayout(.stacked): "view.layout.stacked"
        case .setLayout(.single): "view.layout.single"
        case .back: "go.back"
        case .forward: "go.forward"
        case .enclosingFolder: "go.enclosingFolder"
        case .switchPane: "go.switchPane"
        case .sameFolderInOtherPane: "go.sameFolderInOtherPane"
        case .focusNextRegion: "go.focusNextRegion"
        case .focusPreviousRegion: "go.focusPreviousRegion"
        case .home: "go.home"
        case .desktop: "go.desktop"
        case .documents: "go.documents"
        case .downloads: "go.downloads"
        case .goToFolder: "go.goToFolder"
        case .reload: "go.reload"
        case .go: "go.location"
        case .connectToServer: "server.connectToServer"
        case .connections: "server.connections"
        case .disconnect: "server.disconnect"
        case .reconnect: "server.reconnect"
        case .openTerminalHere: "server.openTerminalHere"
        case .synchroniseFolders: "server.synchroniseFolders"
        case .startPreparedTransfers: "server.startPreparedTransfers"
        case .saveTransferList: "server.saveTransferList"
        case .openTransferList: "server.openTransferList"
        case .manageTransferLists: "server.manageTransferLists"
        case .pauseAllTransfers: "server.pauseAllTransfers"
        case .resumeAllTransfers: "server.resumeAllTransfers"
        case .clearCompletedTransfers: "server.clearCompletedTransfers"
        case .connect: "server.connect"
        case .runSyncPreset: "server.runSyncPreset"
        case .minimise: "window.minimise"
        case .zoom: "window.zoom"
        case .showPreviousTab: "window.showPreviousTab"
        case .showNextTab: "window.showNextTab"
        case .moveTabToOtherPane: "window.moveTabToOtherPane"
        case .moveTabToNewWindow: "window.moveTabToNewWindow"
        case .help: "help.help"
        case .keyboardShortcuts: "help.keyboardShortcuts"
        case .openContextMenu: "context.openContextMenu"
        case .cancel: "context.cancel"
        }
    }
}
