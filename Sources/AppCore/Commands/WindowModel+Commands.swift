import VFS

extension WindowModel {
    private var tab: TabModel { pane(activePane).currentTab }

    /// Does nothing for a disabled command.
    public func perform(_ command: Command) {
        guard state(of: command).isEnabled else { return }
        switch command {
        case .open: selectedFolder.map(tab.navigate)
        case .back: tab.goBack()
        case .forward: tab.goForward()
        case .enclosingFolder: tab.goToEnclosingFolder()
        case .go(let location): tab.navigate(to: location)
        case .reload: tab.listing.refresh()
        case .switchPane: switchPane()
        case .newTab: pane(activePane).addTab(TabModel(location: tab.location))
        case .closeTab: closeTab(at: pane(activePane).selectedTab, in: activePane)
        case .setViewMode(let mode): tab.viewMode = mode
        case .sortBy(let key): tab.sort.key = key
        case .setLayout(let layout): self.layout = layout
        case .showHiddenFiles: showsHiddenFiles.toggle()
        default: break
        }
    }

    /// The only source for enabling, check marks and the reason of a disabled command (ui.md section 1.5).
    public func state(of command: Command) -> CommandState {
        switch command {
        case .reload, .switchPane, .newTab, .closeTab, .go:
            return .enabled
        case .setViewMode(let mode):
            return CommandState(isChecked: tab.viewMode == mode)
        case .sortBy(let key):
            return CommandState(isChecked: tab.sort.key == key)
        case .setLayout(let layout):
            return CommandState(isChecked: self.layout == layout)
        case .showHiddenFiles:
            return CommandState(isChecked: showsHiddenFiles)
        case .back:
            return tab.history.back.isEmpty ? .disabled("There is no earlier folder") : .enabled
        case .forward:
            return tab.history.forward.isEmpty ? .disabled("There is no later folder") : .enabled
        case .enclosingFolder:
            return tab.location.path.parent == nil ? .disabled("This is the top folder") : .enabled
        case .open:
            // Not from the kind of the item: the listing is not observable, so a menu would not see the item arrive.
            return tab.selection.names.isEmpty ? .disabled("Nothing is selected") : .enabled
        default:
            let isReadOnly = command.changedPanes(active: activePane).contains {
                pane($0).currentTab.capabilities?.readOnly == true
            }
            return isReadOnly ? .disabled("This location is read-only") : .disabled("Not available yet")
        }
    }

    /// The folder that Open enters: the only selected item, if it is shown and is not a package, which opens like a file.
    private var selectedFolder: Location? {
        let rows = tab.listing.rows
        guard tab.selection.names.count == 1, let name = tab.selection.names.first,
            let index = rows.indexByName[name], rows.order.contains(index), case let entry = rows.entries[Int(index)],
            entry.kind == .directory, !entry.isPackage, let path = try? tab.location.path.appending(name)
        else { return nil }
        return Location(fileSystem: tab.location.fileSystem, path: path)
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
