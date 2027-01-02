import AppCore
import AppKit
import EngineProtocol
import SwiftUI
import VFS

/// The window of one folder sync (ui.md section 9.3): setup, comparison, preview, and the progress after Run.
struct SyncWindow: View {
    static let sceneID = "sync"
    static let title = Text("sync.title", bundle: .module)

    let windows: MainWindows
    let id: SyncSessionID?

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    /// Keeps a main window that is still to open, so that it opens with the transfer panel.
    @State private var opening: MainWindow?

    var body: some View {
        if let id, let sessions = windows.sync, let session = sessions.session(id) {
            let main = sessions.mainWindow(of: id)
            SyncContent(session: session, context: context(id, sessions, main: main))
                .onChange(of: main) { opening = nil }
        } else {
            // A session ends with its window and with the app.
            Color.clear.onAppear { dismiss() }
        }
    }

    private func context(_ id: SyncSessionID, _ sessions: SyncSessions, main: WindowID?) -> SyncWindowContext {
        let remote = sessions.remote
        let showMainWindow = { if let main { openWindow(id: MainWindowView.sceneID, value: main) } }
        var context = SyncWindowContext()
        context.presets = remote
        context.serverName = { remote?.connection($0)?.name }
        context.connectionState = { remote?.state(of: $0) }
        context.showMainWindow = showMainWindow
        context.showSyncWindow = { openWindow(id: Self.sceneID, value: id) }
        context.close = { dismiss() }
        context.closed = { sessions.close(id) }
        if let remote, let main {
            context.reconnect = { server in
                // Its question shows there, as a sheet.
                if remote.coordinator.needsAttention(server) { showMainWindow() }
                remote.reconnect(server, in: main)
            }
        }
        context.showTransfers = {
            let target = main ?? windows.nextWindow()
            let window = Self.showTransfers(in: target, of: windows)
            if main == nil { opening = window }
            openWindow(id: MainWindowView.sceneID, value: target)
        }
        return context
    }

    static func showTransfers(in id: WindowID, of windows: MainWindows) -> MainWindow {
        let window = windows.window(id)
        window.model.bottomPanel.tab = .transfers
        window.model.bottomPanelHasFocus = true
        return window
    }
}

/// What the views of the window need besides the session.
@MainActor struct SyncWindowContext {
    /// Where presets are kept. nil where nothing connects.
    var presets: RemoteConnections?
    /// nil for a server that is not known any more.
    var serverName: (ConnectionID) -> String? = { _ in nil }
    var connectionState: (ConnectionID) -> ConnectionState? = { _ in nil }
    /// Retry Now. nil without a main window for the questions.
    var reconnect: ((ConnectionID) -> Void)?
    var showMainWindow: () -> Void = {}
    var showSyncWindow: () -> Void = {}
    var showTransfers: () -> Void = {}
    /// Closes the window.
    var close: () -> Void = {}
    /// The window has closed.
    var closed: () -> Void = {}
}

struct SyncContent: View {
    let session: SyncSessionModel
    let context: SyncWindowContext

    /// SwiftUI can show the content before the window is in front.
    @State private var isInFront = false

    private var isConnecting: Bool {
        if case .connecting = session.phase { isInFront } else { false }
    }

    var body: some View {
        Group {
            switch session.phase {
            case .setup: SyncSetupView(session: session, context: context)
            case .connecting, .comparing, .failed: SyncCompareView(session: session, context: context)
            case .preview: SyncPreviewView(session: session, context: context)
            case .submitting, .submitted: SyncProgressView(session: session, context: context)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .background(SyncWindowAnchor(becameKey: { isInFront = true }, closed: context.closed))
        // The question for a password is a sheet of the main window, which opens only when that is key.
        .onChange(of: isConnecting) { _, isConnecting in
            if isConnecting { context.showMainWindow() } else { context.showSyncWindow() }
        }
    }
}

/// After Run. The job goes on without this window.
private struct SyncProgressView: View {
    let session: SyncSessionModel
    let context: SyncWindowContext

    /// As it was last: a job that has ended can be cleared from the queue.
    @State private var last: TransferJob?

    var body: some View {
        let job = session.job ?? last
        Group {
            if let job { view(job) } else { starting }
        }
        .onChange(of: session.job, initial: true) { if let job = $1 { last = job } }
    }

    /// Until the queue has its row.
    private var starting: some View {
        SyncStateView(title: SyncWindowTexts.text("sync.running.title")) {
            EmptyView()
        }
    }

    private func view(_ job: TransferJob) -> some View {
        let state = job.job.state
        return SyncStateView(title: SyncWindowTexts.title(of: state), symbol: state.symbol, tint: state.tint) {
            Button(SyncWindowTexts.text("sync.showTransfers"), action: context.showTransfers)
            Button(SyncWindowTexts.text(state.isTerminal ? "sync.done" : "sync.close"), action: context.close)
                .keyboardShortcut(.defaultAction)
        } detail: {
            if !state.isTerminal {
                ProgressView(value: job.fractionDone).frame(width: 280)
                    .accessibilityLabel(SyncWindowTexts.text("sync.running.title"))
                if let text = SyncWindowTexts.state(state) { Text(verbatim: text) }
                Text("sync.running.text", bundle: .module)
            } else if state != .completed {
                Text("sync.ended.text", bundle: .module)
            }
        }
    }
}

extension JobState {
    fileprivate var symbol: String? {
        switch self {
        case .queued, .running, .waitingForConnection, .paused: "arrow.triangle.2.circlepath"
        case .completed: "checkmark.circle.fill"
        case .completedWithErrors, .failed: "exclamationmark.triangle.fill"
        case .cancelled: "xmark.circle"
        }
    }

    fileprivate var tint: Color {
        switch self {
        case .queued, .running, .waitingForConnection, .paused, .cancelled: .secondary
        case .completed: .green
        case .completedWithErrors: .orange
        case .failed: .red
        }
    }
}

/// Tells when the `NSWindow` is in front for the first time and when it closes, each once. SwiftUI can keep the view of
/// a closed window, so its end says nothing.
private struct SyncWindowAnchor: NSViewRepresentable {
    let becameKey: () -> Void
    let closed: () -> Void

    func makeNSView(context: Context) -> AnchorView { AnchorView() }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.becameKey = becameKey
        view.closed = closed
    }

    final class AnchorView: NSView {
        var becameKey: (() -> Void)?
        var closed: (() -> Void)?
        private var hasBeenKey = false
        private var hasClosed = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(
                self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
            center.addObserver(
                self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window)
            if window.isKeyWindow { windowDidBecomeKey() }
        }

        @objc private func windowDidBecomeKey() {
            guard !hasBeenKey else { return }
            hasBeenKey = true
            // Not while SwiftUI updates its views.
            Task { becameKey?() }
        }

        @objc private func windowWillClose() {
            guard !hasClosed else { return }
            hasClosed = true
            closed?()
        }
    }
}
