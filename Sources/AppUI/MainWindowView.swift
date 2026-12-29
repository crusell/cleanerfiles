import AppCore
import PaneUI
import SwiftUI
import VFS

/// The shell of a main window around the two panes (ui.md section 1.3).
struct MainWindowView: View {
    static let sceneID = "main"

    @State private var window: MainWindow
    @State private var width: CGFloat = 0
    /// While it shows.
    @State private var sidebarWidth: CGFloat = 0

    @Environment(\.openWindow) private var openWindow
    /// The windows to open beside this one.
    private let others: () -> [WindowID]

    init(window: MainWindow, others: @escaping () -> [WindowID]) {
        _window = State(initialValue: window)
        self.others = others
    }

    var body: some View {
        NavigationSplitView(columnVisibility: sidebar) {
            SidebarView(window: window)
                .navigationSplitViewColumnWidth(min: 160, ideal: 204, max: 320)
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { if hasRoomForSidebar { sidebarWidth = $0 } }
        } detail: {
            ContentAreaRepresentable(window: window)
                .ignoresSafeArea(edges: .bottom)
                .modifier(WindowTitle(window: window))
                // On the split view itself, a second window would get the sidebar button twice, which ends the app.
                .toolbar(id: "main") { MainToolbar(window: window.model, search: window.searchField) }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .onChange(of: hasRoomForSidebar, initial: true) { window.model.hasRoomForSidebar = $1 }
        .focusedSceneValue(\.mainWindow, window.model)
        .onAppear {
            for id in others() { openWindow(id: Self.sceneID, value: id) }
        }
    }

    /// In a window that is too narrow for it and the panes it is hidden (design-spec.md section 21), and it comes back
    /// when there is room again.
    private var hasRoomForSidebar: Bool {
        width == 0 || width >= sidebarWidth + ContentSplitViewController.minimumWidth(for: window.model.layout)
    }

    private var sidebar: Binding<NavigationSplitViewVisibility> {
        Binding {
            window.model.sidebarVisible && hasRoomForSidebar ? .all : .detailOnly
        } set: {
            if hasRoomForSidebar { window.model.sidebarVisible = $0 != .detailOnly }
        }
    }
}

/// Apart from the window, whose view would otherwise be evaluated for every change of the selection.
private struct WindowTitle: ViewModifier {
    let window: MainWindow

    func body(content: Content) -> some View {
        let folder = window.folder(window.model.activePane)
        content
            .navigationTitle(folder.title)
            .navigationSubtitle(folder.subtitle)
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
