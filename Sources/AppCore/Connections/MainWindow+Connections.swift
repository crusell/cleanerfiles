import ConnectionStore
import VFS

/// A pane as it is now, so that one that goes elsewhere meanwhile is left alone.
@MainActor struct PaneVisit {
    private let pane: PaneModel
    let tab: TabModel
    private let visit: Int

    init(_ pane: PaneModel) {
        self.pane = pane
        tab = pane.currentTab
        visit = tab.visit
    }

    var isUnchanged: Bool { pane.currentTab === tab && tab.visit == visit }
}

extension MainWindow {
    /// The active pane and the other one.
    func paneVisits() -> (active: PaneVisit, other: PaneVisit) {
        (PaneVisit(model.pane(model.activePane)), PaneVisit(model.pane(model.activePane.other)))
    }

    /// Shows a connection that is connected: its initial folder in the pane that was active, and its Local Folder, if
    /// there is one, in the other (protocols.md section 2.1).
    func show(_ connection: ConnectionSpec, in panes: (active: PaneVisit, other: PaneVisit)) async throws {
        let folder = try connection.initialFolder
        if panes.active.isUnchanged {
            panes.active.tab.open(Location(fileSystem: .connection(connection.id), path: folder))
            model.onFocusFileView?()
        }
        guard let text = connection.localFolder,
            let path = TypedPath.absolute(text, homeFolder: services.homeFolder),
            let found = await services.findFolder(path, nil),
            panes.other.isUnchanged
        else { return }
        panes.other.tab.open(Location(fileSystem: .local, path: found.path))
    }
}
