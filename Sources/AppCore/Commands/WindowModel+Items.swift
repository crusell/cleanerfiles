import Foundation
import LocalFS
import VFS

/// Open With, Share…, Copy URL and the commands that change what is selected.
extension WindowModel {
    private var tab: TabModel { pane(activePane).currentTab }

    // MARK: - The apps and the share picker of the Mac

    /// Apps and the share picker take files of this Mac.
    var stateForLocalItems: CommandState {
        guard tab.location.fileSystem == .local else { return .disabled(.onlyOnMac) }
        return tab.selection.names.isEmpty ? .disabled(.nothingSelected) : .enabled
    }

    /// For Open With. Empty when no app opens all of the selected items.
    var applicationsForSelection: [Application] {
        guard let applications, stateForLocalItems.isEnabled,
            tab.selection.names.count <= Applications.itemLimit
        else { return [] }
        let entries = tab.selectedEntries
        // The listing is not observable, so a menu would not see the items arrive.
        if entries.count < tab.selection.names.count { _ = tab.rowChanges }
        return applications.applications(for: entries)
    }

    /// The selected files, for an app or the share picker.
    public var selectedFileURLs: [URL] {
        tab.location.fileSystem == .local ? tab.selectedLocations.compactMap { fileURL($0.path) } : []
    }

    func openSelection(with application: Application) {
        let files = selectedFileURLs
        if !files.isEmpty { applications?.open(files, application) }
    }

    // MARK: - Copy URL

    var stateForCopyURL: CommandState {
        guard pasteboard.pasteboard != nil else { return .disabled(.notAvailableYet) }
        switch tab.location.fileSystem {
        case .local: return .enabled
        case .connection(let id): return remote?.connection(id) == nil ? .disabled(.connectionUnknown) : .enabled
        case .archive: return .disabled(.notAvailableYet)
        }
    }

    /// Of the selected items, or of the folder when nothing is selected, one in each line.
    func copyURL() {
        let selected = tab.selectedLocations
        let addresses = (selected.isEmpty ? [tab.location] : selected).compactMap { location in
            switch location.fileSystem {
            case .local: fileURL(location.path)?.absoluteString
            case .connection(let id): remote?.connection(id)?.address(of: location.path)
            case .archive: nil
            }
        }
        if !addresses.isEmpty { pasteboard.write(text: addresses.joined(separator: "\n")) }
    }

    // MARK: - Selection

    func invertSelection() {
        let names = tab.listing.rows.orderedNames.filter { [selected = tab.selection.names] in !selected.contains($0) }
        tab.selection = Selection(names: Set(names), anchor: names.first)
    }

    func selectByPattern() {
        let tab = tab
        let visit = tab.visit
        patternSelection = PatternSelection(names: tab.listing.rows.orderedNames) { names in
            // The folder can have been moved or ejected meanwhile.
            if tab.visit == visit { tab.selection = Selection(names: Set(names), anchor: names.first) }
        } onClose: { [weak self] in
            self?.patternSelection = nil
        }
    }
}
