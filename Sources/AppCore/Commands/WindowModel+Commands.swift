import VFS

extension WindowModel {
    private var tab: TabModel { pane(activePane).currentTab }

    /// Does nothing for a disabled command.
    public func perform(_ command: Command) {
        guard state(of: command).isEnabled else { return }
        switch command {
        case .open:
            if isAtParentRow(tab) {
                tab.goToEnclosingFolder()
            } else if let folder = tab.selectedFolder {
                tab.navigate(to: folder)
            } else {
                onOpen?()
            }
        case .quickLook: onQuickLook?()
        case .editInExternalEditor: if let file = tab.selectedLocations.first { remoteEdits?.edit(file) }
        case .find:
            // The user can take the field out of the toolbar.
            if onFind?() != true { perform(.filterInPane) }
        case .filterInPane:
            tab.openFilter()
            onFilterInPane?()
        case .back: tab.goBack()
        case .forward: tab.goForward()
        case .enclosingFolder: tab.goToEnclosingFolder()
        case .go(let location): go(to: location)
        case .home: goHome()
        case .desktop: goHome("Desktop")
        case .documents: goHome("Documents")
        case .downloads: goHome("Downloads")
        case .goToFolder: onGoToFolder?()
        case .commandPalette: onCommandPalette?()
        case .sameFolderInOtherPane: go(to: tab.location, in: activePane.other)
        case .focusNextRegion: moveFocus(by: 1)
        case .focusPreviousRegion: moveFocus(by: -1)
        case .reload: if !reconnectToReload() { for listing in tab.listings { listing.reload() } }
        case .cancel:
            if let inspector, inspector.isCalculating {
                inspector.cancelMeasuring()
            } else if tab.canCancel || isConnecting {
                cancel()
            } else {
                pasteboard.clearCut()
            }
        case .openWith(let application): openSelection(with: application)
        case .share: onShare?()
        case .copyURL: copyURL()
        case .invertSelection: invertSelection()
        case .deselectAll: tab.selection = Selection()
        case .selectByPattern: selectByPattern()
        case .swapPanes: swapPanes()
        case .equalisePanes: paneSplit = 0.5
        case .showPreviousTab: showTab(by: -1)
        case .showNextTab: showTab(by: 1)
        case .moveTabToOtherPane: moveTabToOtherPane(at: pane(activePane).selectedTab, from: activePane)
        case .moveTabToNewWindow: moveTabToNewWindow(at: pane(activePane).selectedTab, from: activePane)
        case .selectAll: tab.selection.selectAll(in: tab.listing.rows.orderedNames)
        case .moveFocusRowUp: moveFocusRow(.up)
        case .moveFocusRowDown: moveFocusRow(.down)
        case .toggleFocusRow: tab.selection.toggleFocusRow(in: tab.listing.rows.orderedNames)
        case .toggleFocusRowAndMoveDown:
            // The parent row cannot be selected.
            if isAtParentRow(tab) { return moveFocusRow(.down) }
            let names = tab.listing.rows.orderedNames
            if tab.selection.toggleFocusRowOrFirst(in: names) { moveFocusRow(.down, inLine: true) }
        case .switchPane: switchPane()
        case .newTab: pane(activePane).addTab(settings.newTab(at: tab.location))
        case .closeTab: closeTab(at: pane(activePane).selectedTab, in: activePane)
        case .closeWindow: onCloseRequest?()
        case .setViewMode(let mode): tab.viewMode = mode
        case .sortBy(let key): tab.sort.key = key
        case .setDensity(let density): self.density = density
        case .setLayout(let layout): self.layout = layout
        case .showHiddenFiles: showsHiddenFiles.toggle()
        case .showTabBar: showsTabBar.toggle()
        case .showParentFolderRow: settings.showsParentFolderRow.toggle()
        case .showSidebar: sidebarVisible.toggle()
        case .showInspector: inspectorVisible.toggle()
        case .getInfo: inspectorVisible = true
        case .calculateSize:
            inspectorVisible = true
            inspector?.calculateSize()
        case .showTransfers:
            bottomPanel.tab = bottomPanel.tab == .transfers ? nil : .transfers
            // The panel that a key opens takes the focus (ui.md section 3.4).
            bottomPanelHasFocus = bottomPanel.tab != nil
        case .showTerminal: showTerminal()
        case .openTerminalHere: openTerminal()
        case .newWindow, .connections, .settings, .help, .keyboardShortcuts, .hide, .hideOthers, .quit, .minimise,
            .zoom,
            .enterFullScreen, .customiseToolbar:
            onAppCommand?(command)
        case .newFolder, .newFile, .copyToOtherPane, .moveToOtherPane, .rename, .duplicate, .trashOrDelete,
            .deleteImmediately, .copy, .cut, .paste, .moveItemHere, .copyPath:
            fileCommands.perform(command)
        case .prepareCopyToOtherPane: prepare(.copy)
        case .prepareMoveToOtherPane: prepare(.move)
        case .startPreparedTransfers: startPrepared()
        case .batchRename: openBatchRename()
        case .saveTransferList: transferListSheet = .save
        case .openTransferList(let name): openTransferList(name)
        case .manageTransferLists: transferListSheet = .manage
        case .connectToServer, .connect, .disconnect, .reconnect: performOnServer(command)
        case .synchroniseFolders: onSync?(nil)
        case .runSyncPreset(let preset): onSync?(preset)
        case .undo: undo.perform(.undo)
        case .redo: undo.perform(.redo)
        case .openContextMenu: onOpenContextMenu?()
        case .pauseAllTransfers: Task { [transfers] in await transfers?.pauseAll() }
        case .resumeAllTransfers: Task { [transfers] in await transfers?.resumeAll() }
        case .clearCompletedTransfers: Task { [transfers] in await transfers?.clearCompleted() }
        case .bigger: changeSize(by: 1)
        case .smaller: changeSize(by: -1)
        default: break
        }
    }

    private func go(to location: Location, in side: PaneSide? = nil) {
        pane(side ?? activePane).currentTab.open(location)
    }

    /// The home folder, or the folder of this name in it.
    private func goHome(_ folder: String? = nil) {
        guard let path = try? folder.map(homeFolder.appending) ?? homeFolder else { return }
        go(to: Location(fileSystem: .local, path: path))
    }

    /// The icons in icon view, and the text in the other views.
    private func changeSize(by step: Int) {
        guard tab.shownViewMode == .icons else {
            listTextSize += step
            return
        }
        let sizes = Self.iconSizes
        let index = sizes.firstIndex(of: iconSize)! + step
        if sizes.indices.contains(index) { iconSize = sizes[index] }
    }

    /// An arrow key, with ⇧ if it extends. Returns the row it moves to, and nil also for the parent row. ↑ and ↓ move by
    /// a line, and ← and →, which only the icon view has, by one item.
    package func moveSelection(
        _ direction: Selection.Direction, inLine: Bool = false, extends: Bool
    ) -> FileName? {
        let tab = tab
        let names = tab.listing.rows.orderedNames
        let step = inLine ? 1 : tab.lineLength
        // The parent row takes the first place of the first line.
        let before = hasParentRow(tab) ? 1 : 0
        if before > 0 {
            if tab.isAtParentRow {
                // Only down leaves it, for the item right below.
                guard direction == .down, let name = itemBelowParentRow(names, by: step) else { return nil }
                tab.selection.select(name)
                return name
            }
            if !extends && arrowReachesParentRow(direction, by: step, from: tab.selection.names, in: names) {
                tab.goToParentRow()
                return nil
            }
        }
        return extends
            ? tab.selection.extend(direction, by: step, before: before, in: names)
            : tab.selection.move(direction, by: step, before: before, in: names)
    }

    /// Either arrow reaches it in a listing without rows. Otherwise only up does, from the only selected item, if that is
    /// the first one or the one right below the parent row. The count comes first, so that nothing is looked up for a
    /// large selection.
    private func arrowReachesParentRow(
        _ direction: Selection.Direction, by step: Int, from selected: Set<FileName>,
        in names: some RandomAccessCollection<FileName>
    ) -> Bool {
        if names.isEmpty { return true }
        guard direction == .up, selected.count == 1, let name = selected.first else { return false }
        return name == names.first || name == itemBelowParentRow(names, by: step)
    }

    private func itemBelowParentRow(_ names: some RandomAccessCollection<FileName>, by step: Int) -> FileName? {
        names.dropFirst(step - 1).first
    }

    /// ⌥ with an arrow key. It never reaches the parent row.
    package func moveFocusRow(_ direction: Selection.Direction, inLine: Bool = false) {
        if direction == .up && isAtParentRow(tab) { return }
        tab.selection.moveFocusRow(
            direction, by: inLine ? 1 : tab.lineLength, before: hasParentRow(tab) ? 1 : 0,
            in: tab.listing.rows.orderedNames)
    }

    /// Selects the first row whose name starts with `text`, case and diacritics aside, and returns it.
    package func selectFirst(startingWith text: String) -> FileName? {
        guard let name = tab.listing.rows.firstName(startingWith: text) else { return nil }
        tab.selection.select(name)
        return name
    }

    /// The only source for enabling, check marks and the reason of a disabled command (ui.md section 1.5).
    public func state(of command: Command) -> CommandState {
        let isReadOnly = command.changedPanes(active: activePane).contains {
            pane($0).currentTab.capabilities?.readOnly == true
        }
        if isReadOnly { return .disabled(.readOnly) }
        switch command {
        case .reload, .switchPane, .newWindow, .newTab, .closeTab, .closeWindow, .go, .selectAll, .moveFocusRowUp,
            .moveFocusRowDown, .toggleFocusRow, .toggleFocusRowAndMoveDown, .home, .desktop, .documents, .downloads,
            .goToFolder,
            .sameFolderInOtherPane, .focusNextRegion, .focusPreviousRegion, .filterInPane, .help,
            .keyboardShortcuts, .bigger, .smaller, .connections, .settings, .openContextMenu,
            .commandPalette, .invertSelection, .selectByPattern, .swapPanes,
            // macOS carries these out.
            .hide, .hideOthers, .quit, .minimise, .zoom, .enterFullScreen, .customiseToolbar:
            return .enabled
        case .setViewMode(let mode):
            return CommandState(
                disabledReason: mode != .list && tab.showsResults ? .resultsAreAList : nil,
                isChecked: tab.shownViewMode == mode)
        case .sortBy(let key):
            return CommandState(isChecked: tab.sort.key == key)
        case .setDensity(let density):
            return CommandState(isChecked: self.density == density)
        case .setLayout(let layout):
            return CommandState(isChecked: self.layout == layout)
        case .showHiddenFiles:
            return CommandState(isChecked: showsHiddenFiles)
        case .showTabBar:
            return CommandState(isChecked: showsTabBar)
        case .showParentFolderRow:
            return CommandState(isChecked: settings.showsParentFolderRow)
        case .showSidebar:
            return CommandState(isChecked: sidebarVisible)
        case .showInspector, .getInfo:
            guard inspector != nil else { return .disabled(.notAvailableYet) }
            guard hasRoomForInspector else { return .disabled(.noRoomForInspector) }
            return CommandState(isChecked: command == .showInspector && inspectorVisible)
        case .calculateSize:
            guard let inspector, folderSizes != nil else { return .disabled(.notAvailableYet) }
            guard hasRoomForInspector else { return .disabled(.noRoomForInspector) }
            // Not from the kind of the item, as for Open.
            return inspector.isConnected ? .enabled : .disabled(.notConnected)
        case .showTransfers:
            return CommandState(isChecked: bottomPanel.tab == .transfers)
        case .showTerminal:
            guard terminals != nil else { return .disabled(.notAvailableYet) }
            return CommandState(isChecked: bottomPanel.tab == .terminal)
        case .openTerminalHere: return stateForTerminal
        case .back:
            return tab.history.back.isEmpty ? .disabled(.noEarlierFolder) : .enabled
        case .forward:
            return tab.history.forward.isEmpty ? .disabled(.noLaterFolder) : .enabled
        case .enclosingFolder:
            return tab.location.path.parent == nil ? .disabled(.topFolder) : .enabled
        case .cancel:
            return tab.canCancel || isConnecting || inspector?.isCalculating == true || !pasteboard.cut.isEmpty
                ? .enabled : .disabled(.nothingToCancel)
        case .quickLook:
            return switch tab.location.fileSystem {
            case .local: .enabled
            case .connection: previews == nil ? .disabled(.notAvailableYet) : .enabled
            case .archive: .disabled(.notAvailableYet)
            }
        case .editInExternalEditor:
            switch tab.location.fileSystem {
            case .local: return .disabled(.notOnServer)
            case .archive: return .disabled(.notAvailableYet)
            case .connection: break
            }
            guard remoteEdits != nil else { return .disabled(.notAvailableYet) }
            if let reason = reasonOfServer { return .disabled(reason) }
            // Not from the kind of the item, as for Open.
            switch tab.selection.names.count {
            case 0: return .disabled(.nothingSelected)
            case 1: return .enabled
            default: return .disabled(.severalSelected)
            }
        case .find:
            // Not a capability: the kind of location says whether Spotlight and LocalFS can reach the path. The type of
            // a backend is never asked for.
            return tab.location.fileSystem == .local ? .enabled : .disabled(.searchIsLocalOnly)
        case .open:
            // Not from the kind of the item: the listing is not observable, so a menu would not see the item arrive.
            return tab.selection.names.isEmpty && !isAtParentRow(tab) ? .disabled(.nothingSelected) : .enabled
        case .copyToOtherPane, .moveToOtherPane, .prepareCopyToOtherPane, .prepareMoveToOtherPane:
            let other = pane(activePane.other).currentTab
            if tab.location.fileSystem.isArchive || other.location.fileSystem.isArchive {
                return .disabled(.notAvailableYet)
            }
            let state = stateForItems()
            guard state.isEnabled || state.disabledReason == .nothingSelected,
                !other.location.fileSystem.isReachable(through: remote)
            else { return state }
            return .disabled(.notConnected)
        case .trashOrDelete, .deleteImmediately: return stateForItems()
        case .duplicate: return tab.showsResults ? stateForFolder() : stateForItems()
        case .rename:
            let state = tab.showsResults ? stateForFolder() : stateForItems()
            return state.isEnabled && tab.selection.names.count > 1 ? .disabled(.severalSelected) : state
        case .batchRename:
            // Results come from several folders, and a batch renames in one.
            if tab.showsResults { return .disabled(.resultsAreShown) }
            let state = stateForItems()
            return state.isEnabled && tab.selection.names.count < 2 ? .disabled(.oneSelected) : state
        case .newFolder, .newFile: return stateForFolder()
        case .connectToServer, .connect, .disconnect, .reconnect: return stateOnServer(command)
        case .copy, .cut, .paste, .moveItemHere, .copyPath: return stateForPasteboard(command)
        case .synchroniseFolders, .runSyncPreset: return stateForSync(command)
        case .startPreparedTransfers: return stateForPrepared
        case .saveTransferList, .openTransferList, .manageTransferLists: return stateForLists(command)
        case .openWith, .share: return stateForLocalItems
        case .copyURL: return stateForCopyURL
        case .deselectAll: return tab.selection.names.isEmpty ? .disabled(.nothingSelected) : .enabled
        case .equalisePanes: return layout == .single ? .disabled(.onePaneShows) : .enabled
        case .showPreviousTab, .showNextTab, .moveTabToNewWindow: return stateForTabs
        case .moveTabToOtherPane: return stateForMovingToOtherPane
        case .undo: return stateForUndo(.undo)
        case .redo: return stateForUndo(.redo)
        case .pauseAllTransfers: return stateForTransfers { $0.count(.active) }
        case .resumeAllTransfers: return stateForTransfers(\.pausedCount)
        case .clearCompletedTransfers: return stateForTransfers(\.finishedCount)
        default:
            return .disabled(.notAvailableYet)
        }
    }

    /// Of a command that changes the selected items.
    private func stateForItems() -> CommandState {
        if let reason = reasonAgainstChanges ?? reasonOfServer { return .disabled(reason) }
        return tab.selection.names.isEmpty ? .disabled(.nothingSelected) : .enabled
    }

    /// Of a command that puts an item into the folder.
    private func stateForFolder() -> CommandState {
        if let reason = reasonAgainstChanges ?? reasonOfServer { return .disabled(reason) }
        return tab.showsResults ? .disabled(.resultsAreShown) : .enabled
    }

    private func stateForPasteboard(_ command: Command) -> CommandState {
        guard pasteboard.pasteboard != nil,
            [.copy, .copyPath].contains(command) || !tab.location.fileSystem.isArchive
        else {
            return .disabled(.notAvailableYet)
        }
        switch command {
        case .copy, .copyPath: return tab.selection.names.isEmpty ? .disabled(.nothingSelected) : .enabled
        case .cut: return stateForItems()
        default:
            let state = stateForFolder()
            return state.isEnabled && !pasteboard.canPaste ? .disabled(.nothingToPaste) : state
        }
    }

    private func stateForUndo(_ direction: UndoDirection) -> CommandState {
        if let reason = reasonAgainstChanges { return .disabled(reason) }
        guard let offer = undo.offer(direction) else { return .disabled(.nothingToUndo) }
        if undo.isUnderWay { return .disabled(.undoIsUnderWay) }
        return CommandState(disabledReason: offer.obstacle.map(CommandState.DisabledReason.cannotUndo))
    }

    private var reasonAgainstChanges: CommandState.DisabledReason? {
        if transfers == nil { return .notAvailableYet }
        return fileCommands.isEditingName ? .nameIsBeingEdited : nil
    }

    /// `count`: how many jobs the command would act on.
    private func stateForTransfers(_ count: (TransferQueueModel) -> Int) -> CommandState {
        guard let transfers else { return .disabled(.notAvailableYet) }
        return count(transfers) > 0 ? .enabled : .disabled(.nothingToCancel)
    }
}

extension Command {
    /// The panes in whose folder the command creates, changes or removes something.
    fileprivate func changedPanes(active: PaneSide) -> [PaneSide] {
        switch self {
        case .newFolder, .newFile, .rename, .batchRename, .duplicate, .trashOrDelete, .deleteImmediately, .extractHere,
            .cut, .paste, .moveItemHere:
            [active]
        case .copyToOtherPane, .prepareCopyToOtherPane, .extractToOtherPane:
            [active.other]
        case .moveToOtherPane, .prepareMoveToOtherPane:
            [active, active.other]
        default:
            []
        }
    }
}
