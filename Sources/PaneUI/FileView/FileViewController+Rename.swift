import AppCore
import AppKit
import VFS

/// The inline rename editor of a row, and the spinner of a row that is being renamed (ui.md section 2.5). The model
/// holds the edit by the name of the item, so no row number is kept.
extension FileViewController {
    func observeRename() {
        track(for: self) {
            _ = window.fileCommands.rename
        } onChange: { controller in
            Task { [weak controller] in controller?.observeRename() }
        }
        placeRenameEditor()
        if let edit = window.fileCommands.rename, edit.id == renameEditor?.id {
            renameEditor?.view.show(problem: edit.problem.map(Self.text))
        }
    }

    func observeAccessories() {
        track(for: self) {
            _ = window.fileCommands.namesInRename(in: folder.location)
            for session in window.remoteEdits?.sessions ?? [] { _ = session.state }
        } onChange: { controller in
            Task { [weak controller] in
                controller?.observeAccessories()
                controller?.rewriteItems { _ in true }
            }
        }
    }

    func accessory(of entry: Entry) -> ItemAccessory? {
        if window.fileCommands.namesInRename(in: folder.location).contains(entry.name) { return .renaming }
        // Not the results of a search, which are on the Mac.
        guard let edits = window.remoteEdits, folder.location.fileSystem != .local,
            let path = folder.location.path.item(entry.name, isResult: false)
        else { return nil }
        return switch edits.mark(of: Location(fileSystem: folder.location.fileSystem, path: path)) {
        case .editing: .editing
        case .busy: .editTransfer
        case .problem: .editProblem
        case nil: nil
        }
    }

    /// The edit, if it is one of the rows of this view.
    private var shownEdit: RenameEdit? {
        guard let edit = window.fileCommands.rename, edit.tab == ObjectIdentifier(tab), edit.visit == tab.visit,
            folder.isActive, edit.folder == folder.location
        else { return nil }
        return edit
    }

    /// Makes, moves or removes the editor. To be called whenever the rows or their places can have changed.
    func placeRenameEditor() {
        guard let edit = shownEdit else {
            removeRenameEditor()
            return
        }
        if renameEditor?.id != edit.id { removeRenameEditor() }
        guard !isStale, view.window != nil else { return }
        guard let row = dataSource.row(of: edit.name) else {
            // The view may still be behind the listing. Without a row there is no place for the editor.
            if dataSource.shows(folder.listing.rows), folder.listing.state == .loaded, !folder.listing.isRefreshing {
                window.fileCommands.cancelRename()
                removeRenameEditor()
            }
            return
        }
        if let editor = renameEditor?.view {
            place(editor, at: row)
            raiseRenameEditor()
            return
        }
        let editor = RenameEditorView(
            name: edit.name.display, isFolder: edit.isFolder, font: nameFont, alignment: nameAlignment)
        editor.onCommit = { [weak self] in self?.window.fileCommands.commitRename($0) }
        editor.onCancel = { [weak self] in
            self?.window.fileCommands.cancelRename()
            self?.removeRenameEditor()
        }
        renameEditor = (edit.id, editor)
        content.addSubview(editor)
        content.scrollToRow(row)
        dropPendingAnchor()
        place(editor, at: row)
        editor.beginEditing()
    }

    private func place(_ editor: RenameEditorView, at row: Int) {
        let name = nameRect(ofRow: row)
        let origin = NSPoint(x: name.minX, y: (name.midY - editor.field.intrinsicContentSize.height / 2).rounded())
        editor.setFrameOrigin(origin)
        editor.setFrameSize(NSSize(width: name.width, height: 0))
        editor.setFrameSize(NSSize(width: name.width, height: editor.intrinsicContentSize.height))
    }

    /// For a row view or item that has just been made: it lies over the editor until the editor is raised again.
    func raiseRenameEditorLater() {
        guard renameEditor != nil else { return }
        Task { [weak self] in self?.raiseRenameEditor() }
    }

    /// Above the rows and items that have come since. Sorting the subviews, unlike adding one again, keeps the focus.
    private func raiseRenameEditor() {
        guard let editor = renameEditor?.view, content.subviews.last !== editor else { return }
        content.sortSubviews(
            { first, second, _ in
                MainActor.assumeIsolated {
                    if first is RenameEditorView { return .orderedDescending }
                    return second is RenameEditorView ? .orderedAscending : .orderedSame
                }
            }, context: nil)
    }

    /// Commits nothing. The edit stays with the model.
    func removeRenameEditor() {
        guard let editor = renameEditor?.view else { return }
        renameEditor = nil
        let hadFocus = editor.field.currentEditor() != nil
        editor.stop()
        if hadFocus { view.window?.makeFirstResponder(content) }
        editor.removeFromSuperview()
    }

    /// The view goes, and the edit of its tab with it.
    package func endRename() {
        removeRenameEditor()
        if window.fileCommands.rename?.tab == ObjectIdentifier(tab) { window.fileCommands.cancelRename() }
    }

    /// For a click in the view. The editor loses the focus, which commits its name.
    func commitRenameByClick() {
        if renameEditor?.view.field.currentEditor() != nil { view.window?.makeFirstResponder(nil) }
    }

    private static func text(_ problem: RenameProblem) -> String {
        switch problem {
        case .empty: String(localized: "rename.problem.empty", defaultValue: "Enter a name.", bundle: .module)
        case .hasSlash:
            String(
                localized: "rename.problem.slash", defaultValue: "A name cannot contain “/”. Remove it.",
                bundle: .module)
        case .hasNull:
            String(
                localized: "rename.problem.null", defaultValue: "A name cannot contain a null character. Remove it.",
                bundle: .module)
        case .exists:
            String(
                localized: "rename.problem.exists",
                defaultValue: "An item with this name already exists. Choose another name.", bundle: .module)
        case .notAllowed:
            String(
                localized: "rename.problem.notAllowed",
                defaultValue: "This name is not allowed here. Choose another name.", bundle: .module)
        }
    }
}
