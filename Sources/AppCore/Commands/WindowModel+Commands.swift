import VFS

extension WindowModel {
    private var tab: TabModel { pane(activePane).currentTab }

    /// Does nothing for a disabled command.
    public func perform(_ command: Command) {
        guard state(of: command).isEnabled else { return }
        switch command {
        case .open:
            if let folder = tab.selectedFolder { tab.navigate(to: folder) } else { onOpen?() }
        case .quickLook: onQuickLook?()
        case .back: tab.goBack()
        case .forward: tab.goForward()
        case .enclosingFolder: tab.goToEnclosingFolder()
        case .go(let location): go(to: location)
        case .home: goHome()
        case .desktop: goHome("Desktop")
        case .documents: goHome("Documents")
        case .downloads: goHome("Downloads")
        case .goToFolder: onGoToFolder?()
        case .sameFolderInOtherPane: go(to: tab.location, in: activePane.other)
        case .focusNextRegion: moveFocus(by: 1)
        case .focusPreviousRegion: moveFocus(by: -1)
        case .reload: for listing in tab.listings { listing.reload() }
        case .cancel: tab.cancelLoading()
        case .selectAll: tab.selection.selectAll(in: tab.listing.rows.orderedNames)
        case .moveFocusRowUp: tab.selection.moveFocusRow(.up, by: tab.lineLength, in: tab.listing.rows.orderedNames)
        case .moveFocusRowDown: tab.selection.moveFocusRow(.down, by: tab.lineLength, in: tab.listing.rows.orderedNames)
        case .toggleFocusRow: tab.selection.toggleFocusRow(in: tab.listing.rows.orderedNames)
        case .switchPane: switchPane()
        case .newTab: pane(activePane).addTab(TabModel(location: tab.location))
        case .closeTab: closeTab(at: pane(activePane).selectedTab, in: activePane)
        case .closeWindow: onCloseRequest?()
        case .setViewMode(let mode): tab.viewMode = mode
        case .sortBy(let key): tab.sort.key = key
        case .setDensity(let density): self.density = density
        case .setLayout(let layout): self.layout = layout
        case .showHiddenFiles: showsHiddenFiles.toggle()
        case .showTabBar: showsTabBar.toggle()
        case .showSidebar: sidebarVisible.toggle()
        case .bigger: changeSize(by: 1)
        case .smaller: changeSize(by: -1)
        default: break
        }
    }

    /// Does nothing when the pane shows the folder already: another visit would empty the history of Forward, the
    /// selection and the filter.
    private func go(to location: Location, in side: PaneSide? = nil) {
        let tab = pane(side ?? activePane).currentTab
        if tab.location != location { tab.navigate(to: location) }
    }

    /// The home folder, or the folder of this name in it.
    private func goHome(_ folder: String? = nil) {
        guard let path = try? folder.map(homeFolder.appending) ?? homeFolder else { return }
        go(to: Location(fileSystem: .local, path: path))
    }

    /// The icons in icon view, and the text in the other views.
    private func changeSize(by step: Int) {
        guard tab.viewMode == .icons else {
            listTextSize += step
            return
        }
        let sizes = Self.iconSizes
        let index = (sizes.firstIndex(of: iconSize) ?? 0) + step
        iconSize = sizes[min(max(index, 0), sizes.count - 1)]
    }

    /// An arrow key, with ⇧ if it extends. Returns the row it moves to. ↑ and ↓ move by a line, and ← and →, which only
    /// the icon view has, by one item.
    package func moveSelection(
        _ direction: Selection.Direction, inLine: Bool = false, extends: Bool
    ) -> FileName? {
        let names = tab.listing.rows.orderedNames
        let step = inLine ? 1 : tab.lineLength
        return extends
            ? tab.selection.extend(direction, by: step, in: names) : tab.selection.move(direction, by: step, in: names)
    }

    /// ⌥← and ⌥→ in icon view.
    package func moveFocusInLine(_ direction: Selection.Direction) {
        tab.selection.moveFocusRow(direction, in: tab.listing.rows.orderedNames)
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
            .moveFocusRowDown, .toggleFocusRow, .home, .desktop, .documents, .downloads, .goToFolder,
            .sameFolderInOtherPane, .focusNextRegion, .focusPreviousRegion, .help, .keyboardShortcuts, .bigger,
            .smaller:
            return .enabled
        case .setViewMode(let mode):
            return CommandState(isChecked: tab.viewMode == mode)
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
        case .showSidebar:
            return CommandState(isChecked: sidebarVisible)
        case .back:
            return tab.history.back.isEmpty ? .disabled(.noEarlierFolder) : .enabled
        case .forward:
            return tab.history.forward.isEmpty ? .disabled(.noLaterFolder) : .enabled
        case .enclosingFolder:
            return tab.location.path.parent == nil ? .disabled(.topFolder) : .enabled
        case .cancel:
            return tab.canCancelLoading ? .enabled : .disabled(.nothingToCancel)
        case .quickLook:
            // Previews of files on servers are M3-T23.
            return tab.location.fileSystem == .local ? .enabled : .disabled(.notAvailableYet)
        case .open:
            // Not from the kind of the item: the listing is not observable, so a menu would not see the item arrive.
            return tab.selection.names.isEmpty ? .disabled(.nothingSelected) : .enabled
        default:
            return .disabled(.notAvailableYet)
        }
    }
}

extension Command {
    /// The panes in whose folder the command creates, changes or removes something.
    fileprivate func changedPanes(active: PaneSide) -> [PaneSide] {
        switch self {
        case .newFolder, .newFile, .rename, .batchRename, .duplicate, .trashOrDelete, .extractHere, .cut, .paste,
            .moveItemHere:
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
