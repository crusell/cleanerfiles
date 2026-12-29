import AppCore
import PaneUI
import SwiftUI
import VFS

/// The shell of a main window around the two panes (ui.md section 1.3).
struct MainWindowView: View {
    static let sceneID = "main"

    @State private var window: MainWindow

    init(window: MainWindow) {
        _window = State(initialValue: window)
    }

    var body: some View {
        let folder = window.folder(window.model.activePane)
        NavigationSplitView(columnVisibility: sidebar) {
            // The content of the sidebar is M1-T17.
            List {}
                .navigationSplitViewColumnWidth(min: 160, ideal: 204, max: 320)
        } detail: {
            ContentAreaRepresentable(window: window)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(folder.title)
                .navigationSubtitle(folder.subtitle)
        }
        .toolbar(id: "main") { MainToolbar(window: window.model) }
        .frame(minWidth: 760, minHeight: 480)
        .focusedSceneValue(\.mainWindow, window.model)
    }

    private var sidebar: Binding<NavigationSplitViewVisibility> {
        Binding {
            window.model.sidebarVisible ? .all : .detailOnly
        } set: {
            window.model.sidebarVisible = $0 != .detailOnly
        }
    }
}

extension FocusedValues {
    /// The window that menu commands are for.
    @Entry var mainWindow: WindowModel?
}

private struct ContentAreaRepresentable: NSViewControllerRepresentable {
    let window: MainWindow

    func makeNSViewController(context: Context) -> ContentSplitViewController {
        ContentSplitViewController(window: window, chrome: PaneChrome())
    }

    func updateNSViewController(_ controller: ContentSplitViewController, context: Context) {}
}

extension PaneFolder {
    /// The name of the folder, or that of the volume at its root.
    var title: String {
        tab.location.path.components.last?.display ?? volumeName ?? "/"
    }

    var subtitle: String {
        guard let volumeName else { return "" }
        guard let bytes = summary.freeSpace else { return volumeName }
        let free = Int64(clamping: bytes).formatted(.byteCount(style: .file))
        return String(localized: "window.subtitle \(volumeName) \(free)", bundle: .module)
    }
}
