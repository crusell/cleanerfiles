import AppCore
import AppKit

/// What the context menu of a file view needs from its pane.
package struct ContextMenuHost {
    package var activate: @MainActor () -> Void
    package var title: @MainActor (_ id: String, _ hasTrash: Bool) -> String
}

/// The context menu (ui.md section 2.4, design-spec.md section 9.1): which commands it has is `MenuBar`'s, whether they
/// can be used is the window model's.
extension FileViewController {
    func connectContextMenu() {
        let actions = content.actions
        actions.onMenu = { [weak self] event in
            guard let self else { return nil }
            return contextMenu(atRow: content.row(at: content.convert(event.locationInWindow, from: nil)))
        }
        actions.onControlClick = { [weak self] event in
            guard let self else { return }
            let point = content.convert(event.locationInWindow, from: nil)
            if let menu = contextMenu(atRow: content.row(at: point)) { popUpMenu(menu, point, content) }
        }
        actions.onShowMenu = { [weak self] in self?.openContextMenu() ?? false }
    }

    /// For ⌃↩ and VoiceOver: at the first selected row that shows, else that of the selection, else at the top of the
    /// list, for empty space. Returns whether there was a menu.
    @discardableResult
    package func openContextMenu() -> Bool {
        var row: Int?
        if window.isAtParentRow(tab), dataSource.hasParentRow, folder === tab {
            row = ListingDataSource.parentRow
        } else {
            row = firstSelectedRow
        }
        if let row { content.scrollToRow(row) }
        guard let menu = contextMenu(atRow: row) else { return false }
        let visible = content.visibleRect
        var point = NSPoint(x: visible.minX + 20, y: visible.minY + 20)
        if let row {
            let frame = content.frame(ofRow: row)
            point = NSPoint(x: frame.minX + min(frame.width / 2, 40), y: frame.midY)
        }
        popUpMenu(menu, point, content)
        return true
    }

    /// One that shows, if there is one.
    private var firstSelectedRow: Int? {
        let selected = content.shownSelectedRows
        let visible = content.fileRows(in: content.visibleRect)
        return selected.first(where: visible.contains) ?? selected.first
    }

    /// The share picker of macOS, at the first selected row.
    package func share() {
        let files = window.selectedFileURLs
        guard !files.isEmpty, let row = firstSelectedRow else { return }
        content.scrollToRow(row)
        showShare(files, content.frame(ofRow: row), content)
    }

    package func emptySpaceMenu() -> NSMenu? { contextMenu(atRow: nil) }

    /// The menu for this row, or with nil for empty space, after the pane has become active and the selection is that
    /// which the menu acts on. nil while a refused name keeps the editor.
    func contextMenu(atRow row: Int?) -> NSMenu? {
        guard !isStale else { return nil }
        commitRenameByClick()
        guard window.fileCommands.rename?.problem == nil else { return nil }
        contextMenuHost?.activate()
        if !folder.isActive { onUse?() }
        typeSelect = TypeSelect()

        let isParentRow = row.map(dataSource.isParentRow) ?? false
        if isParentRow {
            tab.goToParentRow()
        } else {
            tab.leaveParentRow()
            if let row {
                let name = dataSource.entry(at: row).name
                if !folder.selection.names.contains(name) { folder.selection.select(name) }
            } else {
                folder.selection = Selection()
            }
        }
        let target: MenuBar.ContextTarget =
            row == nil ? .emptySpace : .items(isLocal: tab.location.fileSystem == .local)
        followSelection()
        showFocusRow()
        view.window?.makeFirstResponder(content)
        window.pasteboard.refresh()
        return menu(for: target, isParentRow: isParentRow)
    }

    private func menu(for target: MenuBar.ContextTarget, isParentRow: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for group in MenuBar.contextGroups(for: target) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for item in group {
                switch item {
                case .command(let command):
                    // The row `..` is the source of no command.
                    menu.addItem(menuItem(for: command, isAllowed: !isParentRow || command == .open))
                case .submenu(let id, let commands):
                    let submenu = NSMenu()
                    submenu.autoenablesItems = false
                    for command in window.commands(inSubmenu: id, or: commands) {
                        submenu.addItem(menuItem(for: command, isAllowed: true))
                    }
                    let parent = NSMenuItem(title: title(id), action: nil, keyEquivalent: "")
                    parent.submenu = submenu
                    parent.isEnabled = submenu.items.contains(where: \.isEnabled)
                    menu.addItem(parent)
                }
            }
        }
        return menu
    }

    /// Without a key equivalent, which the menu bar has already.
    private func menuItem(for command: Command, isAllowed: Bool) -> NSMenuItem {
        let state = window.state(of: command)
        // An app is named by itself.
        let name = if case .openWith(let application) = command { application.name } else { title(command.id) }
        let item = NSMenuItem(title: name, action: #selector(performContextItem), keyEquivalent: "")
        item.target = self
        item.representedObject = command
        item.isEnabled = isAllowed && state.isEnabled
        item.state = state.isChecked ? .on : .off
        return item
    }

    private func title(_ id: String) -> String {
        contextMenuHost?.title(id, tab.movesToTrash) ?? id
    }

    @objc private func performContextItem(_ item: NSMenuItem) {
        if let command = item.representedObject as? Command { perform(command) }
    }
}
