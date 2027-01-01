extension WindowModel {
    /// Opens Rename Items… for the selected items of the active pane, in its sort order.
    func openBatchRename() {
        guard batchRename == nil else { return }
        let tab = pane(activePane).currentTab
        let entries = tab.selectedEntries
        guard !entries.isEmpty else { return }
        let folder = tab.location
        let model = BatchRenameModel(
            folder: folder, entries: entries, folderEntries: tab.listing.entries,
            caseSensitive: tab.capabilities?.caseSensitive == true, transfers: transfers, window: id,
            fileSystem: fileCommands.fileSystem(folder.fileSystem))
        let visit = tab.visit
        model.follow(tab.listing.changes) { [weak tab] in tab?.visit == visit && tab?.location == folder }
        model.onClose = { [weak self, weak model] in
            if let self, self.batchRename === model { self.batchRename = nil }
        }
        batchRename = model
    }
}
