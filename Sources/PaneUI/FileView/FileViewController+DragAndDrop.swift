import AppCore
import AppKit
import VFS

/// What a drag over a file view would drop on.
enum DropPlace: Equatable {
    /// The folder of this row.
    case row(Int)
    /// The folder that the view shows.
    case folder
}

/// Dragging items out of the list, the icons and the columns, dropping on them, and the rows of cut items (ui.md sections
/// 4.1 and 4.4 to 4.6).
extension FileViewController {
    /// What other apps, and the Dock with its Trash, may do with an item of a server: never move or delete it.
    func dragOperations(for context: NSDraggingContext) -> NSDragOperation {
        let isLocal = (draggedFileSystem ?? folder.location.fileSystem) == .local
        return context == .withinApplication || isLocal ? [.copy, .move, .link] : .copy
    }

    func connectDragAndDrop() {
        content.actions.dragOperations = { [weak self] in self?.dragOperations(for: $0) ?? [] }
        content.registerForDraggedTypes(DropController.types)
        content.actions.onDragExited = { [weak self] in
            self?.forgetDropPlace()
            self?.drops?.exited()
        }
        content.actions.onDragEnded = { [weak self] in
            self?.forgetDropPlace()
            self?.drops?.ended()
        }
        observeCut()
    }

    /// The item of this row: a result is where it was found.
    private func location(of entry: Entry) -> Location? {
        let path = folder === tab ? tab.path(of: entry) : try? folder.location.path.appending(entry.name)
        return path.map { Location(fileSystem: folder.location.fileSystem, path: $0) }
    }

    // MARK: - Dragging out

    /// nil for a row that cannot be dragged now: the parent row, one of a folder that was left, and every row while a name
    /// is edited.
    private func draggedEntry(ofRow row: Int) -> Entry? {
        guard !isStale, window.fileCommands.rename?.tab != ObjectIdentifier(tab), dataSource.allRows.contains(row)
        else { return nil }
        return dataSource.listedEntry(at: row)
    }

    func dragWriter(forRow row: Int) -> (any NSPasteboardWriting)? {
        guard let drops else { return nil }
        let entry = draggedEntry(ofRow: row)
        let location = entry.flatMap(location)
        offered[row] = location
        guard let entry, let location else { return nil }
        return drops.writer(for: location, isFolder: entry.kind == .directory)
    }

    /// `rows` are those that gave a writer.
    func dragBegan(_ session: NSDraggingSession, rows: IndexSet) {
        session.draggingFormation = .stack
        // Spring-loading can take the view away before the session ends.
        dragSource = self
        // There can be 100,000 of them, and their writers have just been made.
        let locations = rows.compactMap { offered[$0] ?? draggedEntry(ofRow: $0).flatMap(location) }
        offered = [:]
        draggedFileSystem = locations.first?.fileSystem
        drops?.began(
            locations, sequenceNumber: session.draggingSequenceNumber,
            changeCount: session.draggingPasteboard.changeCount)
    }

    func dragEnded(_ session: NSDraggingSession) {
        drops?.sourceEnded(sequenceNumber: session.draggingSequenceNumber)
        dragSource = nil
        draggedFileSystem = nil
    }

    // MARK: - Dropping

    /// For every movement of a drag over the view. `row` is nil between the rows and beside them.
    func dragUpdated(_ info: any NSDraggingInfo, over row: Int?) -> NSDragOperation {
        let (place, target) = dropPlace(at: row)
        dropTarget = target
        let operation = drops?.update(info, over: target) ?? []
        showDropPlace(operation.isEmpty ? nil : place)
        return operation
    }

    /// Into the folder that was shown as the target, whatever has come under the pointer since.
    func performDrop(_ info: any NSDraggingInfo) -> Bool {
        let target = dropTarget
        forgetDropPlace()
        return drops?.perform(info, on: target) ?? false
    }

    private func forgetDropPlace() {
        dropTarget = nil
        showDropPlace(nil)
    }

    private func dropPlace(at row: Int?) -> (DropPlace?, DropTarget?) {
        guard !isStale else { return (nil, nil) }
        if let row, let location = folderLocation(ofRow: row) {
            let target = DropTarget(
                folder: location, id: [ObjectIdentifier(tab), location] as [AnyHashable],
                open: { [window, tab] in window.springLoading.navigate(tab, to: location) })
            return (.row(row), target)
        }
        if tab.dropFolder == nil { return (nil, nil) }
        return (.folder, DropTarget(folder: folder.location, id: "fileView.background", open: nil))
    }

    /// nil for a file.
    private func folderLocation(ofRow row: Int) -> Location? {
        guard dataSource.allRows.contains(row) else { return nil }
        guard let entry = dataSource.listedEntry(at: row) else {
            return folder.location.path.parent.map { Location(fileSystem: folder.location.fileSystem, path: $0) }
        }
        return entry.isFolder ? location(of: entry) : nil
    }

    // MARK: - Cut items

    private func observeCut() {
        track(for: self) {
            _ = window.pasteboard.cut
        } onChange: { controller in
            Task { [weak controller] in
                controller?.observeCut()
                controller?.rewriteItems { _ in true }
            }
        }
    }

    func isCut(_ entry: Entry) -> Bool {
        let cut = window.pasteboard.cut
        return !cut.isEmpty && location(of: entry).map(cut.contains) == true
    }

    /// What VoiceOver reads for the name of a cut item.
    static func spokenCut(_ name: String) -> String {
        String(localized: "pane.item.cut", defaultValue: "\(name), cut", bundle: .module)
    }
}
