import Foundation
import LocalFS
import VFS

/// A main window with what lists its two panes. Whoever shows the window keeps it alive.
@MainActor
public final class MainWindow {
    public let model: WindowModel
    public let folders: (first: PaneFolder, second: PaneFolder)
    private let services: FolderServices
    private let openFile: @MainActor (URL) -> Void

    init(
        id: WindowID, left: VFSPath, right: VFSPath, services: FolderServices,
        openFile: @escaping @MainActor (URL) -> Void
    ) {
        func pane(_ path: VFSPath) -> PaneModel {
            PaneModel(tab: TabModel(location: Location(fileSystem: .local, path: path)))
        }
        model = WindowModel(id: id, first: pane(left), second: pane(right))
        folders = (
            PaneFolder(window: model, side: .first, services: services),
            PaneFolder(window: model, side: .second, services: services)
        )
        self.services = services
        self.openFile = openFile
        model.onOpen = { [weak self] in self?.openSelection() }
    }

    public func folder(_ side: PaneSide) -> PaneFolder {
        side == .first ? folders.first : folders.second
    }

    /// Opens the selected files in their default apps. A symbolic link to a folder is entered if nothing else is
    /// selected, and keeps its own path (local-files.md section 2.4).
    private func openSelection() {
        let tab = model.pane(model.activePane).currentTab
        let (location, visit, entries) = (tab.location, tab.visit, tab.selectedEntries)
        guard let fileSystem = services.fileSystem(location.fileSystem) else { return }
        Task {
            for entry in entries where !entry.isFolder {
                guard let path = try? location.path.appending(entry.name) else { continue }
                // A link that leads nowhere is left to macOS, which says so.
                if entry.kind == .symlink, let target = try? await fileSystem.stat(path, followSymlinks: true),
                    target.isFolder
                {
                    if entries.count == 1, tab.visit == visit {
                        tab.navigate(to: Location(fileSystem: location.fileSystem, path: path))
                    }
                } else if location.fileSystem == .local, let url = fileURL(path) {
                    openFile(url)
                }
            }
        }
    }
}

/// The main windows by the identifier of their scene.
@MainActor
public final class MainWindows {
    private struct Weak {
        weak var window: MainWindow?
    }

    private var windows: [WindowID: Weak] = [:]
    private var launchFolders: LaunchFolders?
    private let services: FolderServices
    private let openFile: @MainActor (URL) -> Void

    /// `openFile` opens a file in its default app. AppCore does not import AppKit.
    public init(
        arguments: [String], services: FolderServices = .system, openFile: @escaping @MainActor (URL) -> Void
    ) {
        launchFolders = LaunchFolders(arguments: arguments, homeFolder: services.homeFolder)
        self.services = services
        self.openFile = openFile
    }

    /// The same window for as long as somebody holds it. The first one gets the folders of the launch arguments, and any
    /// other the home folder.
    public func window(_ id: WindowID) -> MainWindow {
        if let window = windows[id]?.window { return window }
        let window = MainWindow(
            id: id, left: launchFolders?.left ?? services.homeFolder,
            right: launchFolders?.right ?? services.homeFolder, services: services, openFile: openFile)
        launchFolders = nil
        windows = windows.filter { $0.value.window != nil }
        windows[id] = Weak(window: window)
        return window
    }
}
