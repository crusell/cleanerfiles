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
    private static let minimumInspectorWidth: CGFloat = 220

    @Environment(\.openWindow) private var openWindow
    /// The windows to open beside this one.
    private let others: () -> [WindowID]

    init(window: MainWindow, others: @escaping () -> [WindowID]) {
        window.model.fileCommands.names = .localised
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
                .inspector(isPresented: inspector) {
                    if let model = window.model.inspector {
                        InspectorView(inspector: model)
                            .modifier(InspectorFocus(window: window.model))
                            .inspectorColumnWidth(min: Self.minimumInspectorWidth, ideal: 252, max: 360)
                    }
                }
                .modifier(WindowTitle(window: window))
                // On the split view itself, a second window would get the sidebar button twice, which ends the app.
                .toolbar(id: "main") {
                    MainToolbar(window: window.model, search: window.searchField, coordinator: window.coordinator)
                }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .onChange(of: hasRoomForSidebar, initial: true) { window.model.hasRoomForSidebar = $1 }
        .onChange(of: hasRoomForInspector, initial: true) { window.model.hasRoomForInspector = $1 }
        .focusedSceneValue(\.mainWindow, window.model)
        .modifier(EjectAlerts(window: window))
        .modifier(ShareAlerts(window: window))
        .modifier(TransferListSheets(window: window.model))
        .modifier(ConnectToServerSheets(window: window))
        .modifier(BatchRenameSheets(window: window.model))
        .modifier(SelectByPatternSheets(window: window.model))
        .onAppear {
            for id in others() { openWindow(id: Self.sceneID, value: id) }
        }
    }

    /// In a window that is too narrow for it and the panes it is hidden (design-spec.md section 21), and it comes back
    /// when there is room again.
    private var hasRoomForSidebar: Bool {
        width == 0 || width >= sidebarWidth + ContentSplitViewController.minimumWidth(for: window.model.layout)
    }

    /// It makes way before the sidebar does, which therefore counts also while it has no room itself.
    private var hasRoomForInspector: Bool {
        let panes = ContentSplitViewController.minimumWidth(for: window.model.layout)
        return width == 0
            || width >= (window.model.sidebarVisible ? sidebarWidth : 0) + panes + Self.minimumInspectorWidth
    }

    private var inspector: Binding<Bool> {
        Binding {
            window.model.inspectorVisible && hasRoomForInspector
        } set: {
            if hasRoomForInspector { window.model.inspectorVisible = $0 }
        }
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

/// What an eject asks or says, in the window that asked for it. Apart from the window, as `WindowTitle` is.
private struct EjectAlerts: ViewModifier {
    let window: MainWindow

    func body(content: Content) -> some View {
        let eject = window.eject
        let prompt = eject.prompt.flatMap { $0.window == window.model.id ? $0.prompt : nil }
        let alert = prompt.map(EjectAlertContent.init)
        // The buttons answer the prompt. The system also clears the binding after `confirm`, and the next prompt must
        // not be dismissed by that.
        content.alert(
            alert?.title ?? "", isPresented: Binding(get: { prompt != nil }, set: { _ in }), presenting: alert
        ) { alert in
            Button(alert.confirm, role: alert.isDestructive ? .destructive : nil) { eject.confirm() }
            Button(String(localized: "eject.cancel", bundle: .module), role: .cancel) { eject.dismiss() }
        } message: { alert in
            Text(alert.message)
        }
    }
}

/// A share that could not be mounted (local-files.md section 12.1). A cancel shows nothing.
private struct ShareAlerts: ViewModifier {
    let window: MainWindow

    func body(content: Content) -> some View {
        let failure = window.model.shareFailure
        content.alert(
            failure.map { String(localized: "share.failed.title \(VisibleName.isolated($0.name))", bundle: .module) }
                ?? "",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { window.dismissShareFailure() } })
        ) {
            Button(String(localized: "connections.ok", bundle: .module)) { window.dismissShareFailure() }
        } message: {
            Text(verbatim: failure.map(Self.message) ?? "")
        }
    }

    static func message(_ failure: (name: String, error: VFSError)) -> String {
        ConnectionEditorTexts.reason(failure.error, of: .smb)
            ?? String(localized: "connections.editor.result.failure", bundle: .module)
    }
}

/// The texts of one prompt of `EjectModel`.
struct EjectAlertContent: Equatable {
    let title: String
    let message: String
    /// The button beside Cancel.
    let confirm: String
    let isDestructive: Bool

    init(_ prompt: EjectModel.Prompt) {
        switch prompt {
        case .cancelTransfers(let volume, let jobs):
            title = String(localized: "eject.transfers.title \(jobs)", bundle: .module)
            message = String(localized: "eject.transfers.text \(volume)", bundle: .module)
            confirm = String(localized: "eject.transfers.confirm", bundle: .module)
            isDestructive = true
        case .inUse(let volume):
            title = String(localized: "eject.failed.title \(volume)", bundle: .module)
            message = String(localized: "eject.inUse.text \(volume)", bundle: .module)
            confirm = String(localized: "eject.tryAgain", bundle: .module)
            isDestructive = false
        case .failed(let volume, let error):
            title = String(localized: "eject.failed.title \(volume)", bundle: .module)
            message = error.transferReason ?? String(localized: "eject.failed.text", bundle: .module)
            confirm = String(localized: "eject.tryAgain", bundle: .module)
            isDestructive = false
        }
    }
}

extension FocusedValues {
    /// The window that menu commands are for.
    @Entry var mainWindow: WindowModel?
}

private struct ContentAreaRepresentable: NSViewControllerRepresentable {
    let window: MainWindow

    final class Coordinator {
        var sheets: PromptSheetPresenter?
        var alerts: FileCommandAlerts?
        var palette: PalettePresenter?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSViewController(context: Context) -> ContentSplitViewController {
        let controller = ContentSplitViewController(window: window, chrome: PaneChrome(coordinator: window.coordinator))
        context.coordinator.sheets = PromptSheetPresenter(
            source: .init(window), surroundings: .init(window: { [weak controller] in controller?.view.window }))
        context.coordinator.alerts = FileCommandAlerts(
            commands: window.model.fileCommands, window: { [weak controller] in controller?.view.window })
        context.coordinator.palette = PalettePresenter(
            window: window, parent: { [weak controller] in controller?.view.window })
        return controller
    }

    func updateNSViewController(_ controller: ContentSplitViewController, context: Context) {}

    static func dismantleNSViewController(_ controller: ContentSplitViewController, coordinator: Coordinator) {
        coordinator.sheets?.takeDown()
        coordinator.palette?.close()
    }
}

extension PaneFolder {
    /// The name of the folder, or that of the volume or server at its root.
    var title: String {
        tab.location.path.components.last?.display ?? volumeName ?? serverName.map { VisibleName.isolated($0) } ?? "/"
    }

    var subtitle: String {
        guard let volumeName else { return "" }
        guard let bytes = summary.freeSpace else { return volumeName }
        let free = Int64(clamping: bytes).formatted(.byteCount(style: .file))
        return String(localized: "window.subtitle \(volumeName) \(free)", bundle: .module)
    }
}
