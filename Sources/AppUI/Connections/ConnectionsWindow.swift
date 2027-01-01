import AppCore
import AppKit
import SwiftUI
import VFS

/// The Connections window (ui.md section 7): the list on the left, the editor of the selected connection on the right.
struct ConnectionsWindow: View {
    static let sceneID = "connections.window"

    /// Makes the model when it is first asked, so only the body asks.
    let windows: MainWindows

    var body: some View {
        if let model = windows.connections { ConnectionsContent(model: model) }
    }
}

private struct ConnectionsContent: View {
    private let model: ConnectionsModel
    @State private var actions: ConnectionListActions
    @Environment(\.openWindow) private var openWindow

    init(model: ConnectionsModel) {
        self.model = model
        _actions = State(initialValue: ConnectionListActions(model: model))
    }

    var body: some View {
        HStack(spacing: 0) {
            ConnectionListView(actions: actions, connect: connect)
                .frame(width: 260)
            Divider()
            Group {
                if let editor = model.editor {
                    ConnectionEditorView(model: model, editor: editor) { connect(editor.draft.id) }
                        .id(editor.draft.id)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 760, minHeight: 480)
        .background(ConnectionsWindowAnchor(model: model))
        .task { await model.loadSSHAliases() }
    }

    /// The main window first: its sheets open only once it is key.
    private func connect(_ id: ConnectionID) {
        guard let target = model.target else { return }
        openWindow(id: MainWindowView.sceneID, value: target)
        Task { await model.connect(id) }
    }
}

/// Ties what lasts as long as the window to its `NSWindow`: the sheets of Test Connection, and the end of the model's
/// work when it closes.
private struct ConnectionsWindowAnchor: NSViewRepresentable {
    let model: ConnectionsModel

    func makeNSView(context: Context) -> AnchorView { AnchorView(model: model) }

    func updateNSView(_ view: AnchorView, context: Context) {}

    static func dismantleNSView(_ view: AnchorView, coordinator: Void) { view.takeDown() }

    final class AnchorView: NSView {
        private let model: ConnectionsModel
        private var presenter: PromptSheetPresenter?

        init(model: ConnectionsModel) {
            self.model = model
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(
                self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
            // SwiftUI can keep the view of a closed window and show it again.
            center.addObserver(
                self, selector: #selector(present), name: NSWindow.didBecomeKeyNotification, object: window)
            present()
        }

        @objc private func present() {
            guard presenter == nil, window != nil else { return }
            presenter = PromptSheetPresenter(
                source: .init(model.test), surroundings: .init(window: { [weak self] in self?.window }))
        }

        @objc private func windowWillClose() {
            takeDown()
            Task { [model] in await model.close() }
        }

        func takeDown() {
            presenter?.takeDown()
            presenter = nil
        }
    }
}
