import AppCore
import AppKit
import PaneUI
import SwiftUI
import VFS

/// The state views of a pane (design-spec.md section 9.2). Those of a connection, and every banner, are M3-T20.
struct PaneChrome: PaneChromeProvider {
    func banner(for state: PaneState, in folder: PaneFolder) -> NSViewController? { nil }

    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        guard let content = PaneStateView.Content(state, in: folder) else { return nil }
        let controller = NSHostingController(rootView: PaneStateView(content: content, folder: folder))
        // The slot sets the size.
        controller.sizingOptions = []
        return controller
    }
}

struct PaneStateView: View {
    enum Content: Equatable {
        case loading, emptyFolder
        case noResults(filter: String)
        case accessNeeded(folder: String)
        case error(folder: String, VFSError)

        /// nil for a state that shows the file list.
        @MainActor init?(_ state: PaneState, in folder: PaneFolder) {
            switch state {
            case .loading: self = .loading
            case .emptyFolder: self = .emptyFolder
            case .noResults: self = .noResults(filter: folder.tab.filter ?? "")
            case .accessNeeded: self = .accessNeeded(folder: folder.title)
            case .error(let error): self = .error(folder: folder.title, error)
            case .content, .loadingMore, .refreshing, .notConnected, .connecting, .reconnecting, .waitingForService,
                .offline, .disconnected:
                return nil
            }
        }
    }

    /// Where macOS lets the user give an app access to every folder.
    private static let privacySettings =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    let content: Content
    let folder: PaneFolder

    var body: some View {
        view
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder private var view: some View {
        switch content {
        case .loading: SkeletonRows()
        case .emptyFolder:
            ContentUnavailableView(String(localized: "state.empty.title", bundle: .module), systemImage: "folder")
        case .noResults(let filter):
            ContentUnavailableView(
                String(localized: "state.noResults.title \(filter)", bundle: .module), systemImage: "magnifyingglass")
        case .accessNeeded(let name):
            ContentUnavailableView {
                Label(String(localized: "state.access.title \(name)", bundle: .module), systemImage: "lock")
            } description: {
                Text("state.access.text", bundle: .module)
            } actions: {
                Button(String(localized: "state.access.openSettings", bundle: .module)) {
                    NSWorkspace.shared.open(Self.privacySettings)
                }
            }
        case .error(let name, let error):
            ContentUnavailableView {
                Label(
                    String(localized: "state.error.title \(name)", bundle: .module),
                    systemImage: "exclamationmark.triangle")
            } description: {
                switch error {
                case .notFound: Text("state.error.notFound", bundle: .module)
                case .permissionDenied: Text("state.error.permissionDenied", bundle: .module)
                default: Text("state.error.other", bundle: .module)
                }
            } actions: {
                // The state of the command is that of the active pane, which can be the other one.
                Button(String(localized: "state.error.goBack", bundle: .module)) { perform(.back) }
                    .disabled(folder.tab.history.back.isEmpty)
                Button(String(localized: "state.error.tryAgain", bundle: .module)) { perform(.reload) }
            }
        }
    }

    /// A command acts on the active pane, and a click on a button does not make this one active.
    private func perform(_ command: Command) {
        folder.window.activePane = folder.side
        folder.window.perform(command)
    }
}

/// Grey bars where the rows will be.
private struct SkeletonRows: View {
    private static let widths: [CGFloat] = [180, 130, 220, 160, 200, 110, 190, 150]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Self.widths, id: \.self) { width in
                RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: width, height: 12)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The status bar says that the folder is being read.
        .accessibilityHidden(true)
    }
}
