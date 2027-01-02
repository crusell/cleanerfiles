import AppCore
import AppKit
import VFS

extension FileViewController {
    func connectKeyboard() {
        let actions = content.actions
        actions.onKeyDown = { [weak self] in self?.keyDown($0) ?? false }
        actions.isOwnKey = { [weak self] event in
            guard let self else { return false }
            return isTypedSpace(event) || isReturnAtParentRow(event)
        }
        actions.onMouseDown = { [weak self] in self?.willClick(with: $0) ?? false }
        // AppKit brings the Edit actions here also from a sheet that has no use for them.
        actions.onCommand = { [weak self] in
            if let self, !window.hasSheet { perform($0) }
        }
        actions.isCommandEnabled = { [weak self] in
            guard let self, !window.hasSheet else { return false }
            window.pasteboard.refresh()
            return window.state(of: $0).isEnabled
        }
        actions.undoOffer = { [weak self] in self?.window.undo.offer($0) }
    }

    /// Returns whether the key is used. A chord with ⌘ or ⌃ or a function key gets here only when no menu has taken it.
    private func keyDown(_ event: NSEvent) -> Bool {
        let chord = KeyChord(event)
        if isReturnAtParentRow(event) {
            perform(.open)
        } else if !isTypedSpace(event), let command = command(for: event) {
            typeSelect = TypeSelect()
            if command == .cancel { content.cancelOperation(nil) } else { perform(command) }
        } else if let (direction, extends) = chord.flatMap(Self.step(for:)) {
            typeSelect = TypeSelect()
            moveSelection(direction, extends: extends)
        } else if let chord, let isForward = Self.isForward(chord), moveSideways(isForward: isForward, chord.modifiers)
        {
            typeSelect = TypeSelect()
        } else if let text = typeSelect.add(event) {
            show(window.selectFirst(startingWith: text))
        } else {
            return false
        }
        return true
    }

    private func command(for event: NSEvent) -> Command? {
        let shortcuts = window.settings.shortcuts
        return KeyChord(event).flatMap(shortcuts.command)
            ?? KeyChord.recorded(event).flatMap { shortcuts.command(for: $0.chord) }
    }

    /// A space inside a name that is being typed belongs to it.
    private func isTypedSpace(_ event: NSEvent) -> Bool {
        KeyChord(event) == KeyChord([], .space) && typeSelect.isTyping(at: event.timestamp)
    }

    /// Return is the key of Rename, but the parent row has no name to change.
    private func isReturnAtParentRow(_ event: NSEvent) -> Bool {
        KeyChord(event) == KeyChord([], .return) && isAtParentRow
    }

    /// For an arrow key.
    func moveSelection(_ direction: Selection.Direction, inLine: Bool = false, extends: Bool) {
        let name = window.moveSelection(direction, inLine: inLine, extends: extends)
        show(name)
        if name == nil, isAtParentRow { scrollToParentRow() }
    }

    /// Shows a new selection at once and not only when the observation tells of it.
    func perform(_ command: Command) {
        window.perform(command)
        // To look up 100,000 names takes a third of the time of Select All.
        let isEveryRow =
            command == .selectAll && folder.selection.names.count == dataSource.entryRows.count
            && dataSource.shows(folder.listing.rows)
        followSelection(in: isEveryRow ? IndexSet(dataSource.entryRows) : nil)
    }

    /// The arrow keys are not left to the view, which goes on from the row that it has itself selected last (see also
    /// `selectionIndexesForProposedSelection`).
    private static func step(for chord: KeyChord) -> (Selection.Direction, extends: Bool)? {
        guard chord.modifiers.isSubset(of: .shift) else { return nil }
        switch chord.key {
        case .up: return (.up, chord.modifiers == .shift)
        case .down: return (.down, chord.modifiers == .shift)
        default: return nil
        }
    }

    /// nil for a key other than → and ←.
    private static func isForward(_ chord: KeyChord) -> Bool? {
        switch chord.key {
        case .right: true
        case .left: false
        default: nil
        }
    }

    /// Whether the keys are for this tab. One that comes after ⇥ and before the focus has moved is for the other pane.
    private var isActive: Bool { window.pane(window.activePane).currentTab === tab && folder.isActive }

    /// Whether the keyboard is at a parent row that shows. The model has the row before the baseline that brings it, and
    /// row 0 is a file until then.
    private var isAtParentRow: Bool { dataSource.hasParentRow && window.isAtParentRow(tab) && isActive }

    /// Shows a selection that a key has just made in the active pane, whose view follows it by itself if it is another.
    func show(_ name: FileName?) {
        followSelection()
        if isActive, let name { scrollToVisible(name) }
    }

    /// The table reports no change for a click on the only selected row, but that clears the focus row too.
    /// Returns whether the click was on the parent row, which AppKit must not select.
    private func willClick(with event: NSEvent) -> Bool {
        // A click elsewhere commits the open name first. A refused name must not be lost to another column.
        if let text = view.window?.firstResponder as? NSText, (text.delegate as? NSView)?.superview is RenameEditorView
        {
            view.window?.makeFirstResponder(nil)
        }
        if !folder.isActive, let edit = window.fileCommands.rename, edit.tab == ObjectIdentifier(tab),
            edit.problem != nil
        {
            return true
        }
        // On the reason below the field.
        if let editor = renameEditor?.view, editor.frame.contains(content.convert(event.locationInWindow, from: nil)) {
            return true
        }
        onUse?()
        typeSelect = TypeSelect()
        if dataSource.hasParentRow {
            let place = content.convert(event.locationInWindow, from: nil)
            if content.frame(ofRow: ListingDataSource.parentRow).contains(place) {
                view.window?.makeFirstResponder(content)
                clickParentRow(with: event)
                return true
            }
            if tab.isAtParentRow, !event.modifierFlags.contains(.command) {
                tab.leaveParentRow()
                showFocusRow()
            }
        }
        if !event.modifierFlags.contains(.command), folder.selection.focusRow != nil {
            folder.selection.focusRow = nil
            followSelection()
        }
        return false
    }

    /// Acts on this tab, whichever pane is the active one.
    private func clickParentRow(with event: NSEvent) {
        guard !isStale, event.modifierFlags.isDisjoint(with: [.command, .shift]) else { return }
        if event.clickCount < 2 {
            tab.goToParentRow()
            followSelection()
        } else if event.clickCount.isMultiple(of: 2) {
            // After going up, the row is under the pointer again and the count goes on. The clicks in between must not
            // empty the selection of the folder that was left.
            tab.goToEnclosingFolder()
        }
    }

    // MARK: - The focus row

    /// The focus row, if it is to be drawn: only in the active pane.
    private var shownFocusRow: FileName? {
        isActive ? folder.selection.focusRow : nil
    }

    func showFocusRow() {
        content.showFocusRow(
            isAtParentRow ? ListingDataSource.parentRow : shownFocusRow.flatMap(dataSource.row))
    }

    /// For one row view or item. Compares the names, because looking up a row by its name for each is slow.
    func isFocusRow(_ row: Int) -> Bool {
        dataSource.isParentRow(row) ? isAtParentRow : dataSource.entry(at: row).name == shownFocusRow
    }

    func observeActivePane() {
        track(for: self) {
            _ = window.activePane
        } onChange: { controller in
            Task { [weak controller] in
                controller?.observeActivePane()
                controller?.showFocusRow()
            }
        }
    }
}
