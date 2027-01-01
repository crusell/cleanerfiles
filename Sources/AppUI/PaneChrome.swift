import AppCore
import AppKit
import PaneUI
import SwiftUI
import VFS

/// What the app puts into a pane: its state views (design-spec.md section 9.2) and the banner of its connection.
struct PaneChrome: PaneChromeProvider {
    /// Whose questions the banner asks the user to look at. nil: no banner.
    var coordinator: PromptCoordinator?

    /// Without anything to say it has no height, and it follows the connection by itself.
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? {
        guard let coordinator, let connection = folder.tab.location.fileSystem.connectionID else { return nil }
        if let current = current as? PromptBannerController, current.banner.connection == connection { return current }
        return PromptBannerController(
            PromptBanner(connection: connection, window: folder.window, coordinator: coordinator))
    }

    /// By what the app asked the engine to connect: encryption is never given up silently, so the engine has nothing to
    /// add.
    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool {
        fileSystem.connectionID.flatMap { coordinator?.connection($0) }?.isUnencrypted ?? false
    }

    func contextMenuTitle(for id: String, hasTrash: Bool) -> String {
        Command.title(for: id, hasTrash: hasTrash)
    }

    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        guard let content = PaneStateView.Content(state, in: folder) else { return nil }
        let controller = NSHostingController(rootView: PaneStateView(content: content, folder: folder))
        // The slot sets the size.
        controller.sizingOptions = []
        return controller
    }

    func bottomPanel(in window: MainWindow) -> NSViewController? {
        guard let transfers = window.model.transfers else { return nil }
        let model = TransfersPanelModel(window: window, transfers: transfers)
        let controller = NSHostingController(rootView: BottomPanelView(model: model))
        // The slot sets the size.
        controller.sizingOptions = []
        return controller
    }

    func searchBar(in folder: PaneFolder) -> NSViewController? {
        guard folder.tab.search != nil else { return nil }
        let controller = NSHostingController(rootView: SearchBar(folder: folder))
        // The height is that of the bar, which grows with its note. The pane sets the width.
        controller.sizingOptions = [.intrinsicContentSize]
        controller.view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return controller
    }
}

struct PaneStateView: View {
    enum Content: Equatable {
        case loading, emptyFolder
        case notConnected, connecting
        case noResults(Sought)
        case accessNeeded(folder: String)
        case error(folder: String, VFSError)

        /// What has matched nothing.
        enum Sought: Equatable {
            case filter(String)
            case search(String)
            case tag(String)
        }

        /// nil for a state that shows the file list.
        @MainActor init?(_ state: PaneState, in folder: PaneFolder) {
            switch state {
            case .loading: self = .loading
            case .emptyFolder: self = .emptyFolder
            case .noResults:
                // A filter that is open over results is what has left none of them.
                let filter = folder.tab.filter ?? ""
                switch folder.tab.search?.subject {
                case .name(let text) where !folder.tab.hasOpenFilter || filter.isEmpty:
                    self = .noResults(.search(text))
                case .tag(let tag) where filter.isEmpty: self = .noResults(.tag(tag))
                default: self = .noResults(.filter(filter))
                }
            case .accessNeeded: self = .accessNeeded(folder: folder.title)
            case .error(let error): self = .error(folder: folder.title, error)
            case .notConnected, .disconnected: self = .notConnected
            case .connecting: self = .connecting
            // The banner says why.
            case .offline where folder.isOfflineWithoutRows: self = .notConnected
            case .content, .loadingMore, .refreshing, .reconnecting, .waitingForService, .offline:
                return nil
            }
        }
    }

    /// What a view without results offers to search in more places (design-spec.md section 9.2).
    enum Widening: Equatable {
        case scope
        case search(String)

        /// nil when there is nothing wider: in a folder on a server, and among results.
        @MainActor init?(in folder: PaneFolder) {
            let tab = folder.tab
            guard tab.location.fileSystem == .local else { return nil }
            if let search = tab.search {
                guard search.scope == .thisFolder else { return nil }
                self = .scope
            } else {
                guard let filter = tab.filter, !filter.allSatisfy(\.isWhitespace) else { return nil }
                self = .search(filter)
            }
        }

        @MainActor func perform(on tab: TabModel) {
            switch self {
            case .scope: tab.setSearchScope(.subfolders)
            case .search(let text): tab.search(for: text)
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
        case .notConnected: ConnectionStateView(folder: folder, isConnecting: false, perform: perform)
        case .connecting: ConnectionStateView(folder: folder, isConnecting: true, perform: perform)
        case .emptyFolder:
            ContentUnavailableView(String(localized: "state.empty.title", bundle: .module), systemImage: "folder")
        case .noResults(let sought):
            ContentUnavailableView {
                Label(Self.title(for: sought), systemImage: "magnifyingglass")
            } actions: {
                if let widening = Widening(in: folder) {
                    Button(String(localized: "state.noResults.searchSubfolders", bundle: .module)) {
                        folder.window.activePane = folder.side
                        widening.perform(on: folder.tab)
                    }
                }
            }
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
                case .authenticationFailed: Text("state.error.authentication", bundle: .module)
                case .hostKeyRejected: Text("state.error.hostKey", bundle: .module)
                case .certificateRejected: Text("state.error.certificate", bundle: .module)
                // Of one operation in a folder it says something else.
                case .unsupported where folder.connectionState?.paneState == .error(error):
                    Text("state.error.unsupported", bundle: .module)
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

    private static func title(for sought: Content.Sought) -> String {
        switch sought {
        case .filter(let text), .search(let text):
            String(localized: "state.noResults.title \(text)", bundle: .module)
        case .tag(let tag): String(localized: "state.noResults.tag \(tag)", bundle: .module)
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
