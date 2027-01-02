import ConnectionStore
import Diagnostics
import VFS

private let log = Log(.appCore)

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

    /// Opens a connection: connects if it has to, and goes to its initial folder at once, so that the pane shows how that
    /// goes, a failure too. In the active pane its Local Folder then opens in the other one.
    public func open(
        _ connection: ConnectionSpec, isSaved: Bool, in target: Target = .activePane, saves: Bool = false
    ) async {
        guard let remote else { return }
        let (active, panes) = (model.pane(model.activePane), paneVisits())
        let location: Location
        do {
            location = try connection.initialLocation
        } catch {
            log.error("Cannot open a connection: \(.public(String(reflecting: type(of: error))))")
            return
        }
        // In the turn in which the state becomes `connecting`, so that the pane shows nothing else before.
        func go() {
            switch target {
            case .activePane: show(location, in: panes.active)
            case .otherPane: show(location, in: panes.other)
            case .newTab:
                let tab = model.settings.newTab(at: location)
                tab.shownVisit = tab.visit
                active.addTab(tab)
                model.onFocusFileView?()
            }
            // A connect does not bring a question that waits already to this window.
            if remote.coordinator.needsAttention(connection.id) {
                remote.coordinator.review(connection.id, in: model.id)
            }
        }
        if remote.state(of: connection.id) == .connected {
            go()
        } else {
            do {
                try await remote.connect(connection, isSaved: isSaved, in: model.id, onBegin: go)
            } catch {
                return
            }
            if target == .activePane { await showLocalFolder(of: connection, in: panes.other) }
        }
        if saves { await remote.save(connection) }
    }

    /// What the Connect to Server sheet has chosen.
    public func open(_ choice: QuickConnectModel.Choice) async {
        await open(choice.connection, isSaved: choice.isSaved, saves: choice.saves)
    }

    /// Shows a connection that is connected: its initial folder in the pane that was active, and its Local Folder, if
    /// there is one, in the other (protocols.md section 2.1).
    func show(_ connection: ConnectionSpec, in panes: (active: PaneVisit, other: PaneVisit)) async throws {
        show(try connection.initialLocation, in: panes.active)
        await showLocalFolder(of: connection, in: panes.other)
    }

    /// Whoever calls this connects, so the pane does not.
    private func show(_ location: Location, in pane: PaneVisit) {
        guard pane.isUnchanged else { return }
        pane.tab.open(location)
        pane.tab.shownVisit = pane.tab.visit
        model.onFocusFileView?()
    }

    private func showLocalFolder(of connection: ConnectionSpec, in pane: PaneVisit) async {
        guard let text = connection.localFolder,
            let path = TypedPath.absolute(text, homeFolder: services.homeFolder),
            let found = await services.findFolder(path, nil),
            pane.isUnchanged
        else { return }
        pane.tab.open(Location(fileSystem: .local, path: found.path))
    }
}

extension ConnectionSpec {
    fileprivate var initialLocation: Location {
        get throws { Location(fileSystem: .connection(id), path: try initialFolder) }
    }
}
