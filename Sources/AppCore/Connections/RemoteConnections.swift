import ConnectionStore
import Diagnostics
import EngineProtocol
import Foundation
import Observation
import VFS

/// The saved and ad-hoc connections as the panes and the sidebar use them. All windows share one.
@MainActor @Observable public final class RemoteConnections {
    /// As in the library, in the order of the Connections window. Empty until that has been read.
    public private(set) var saved: [ConnectionSpec] = []
    /// The saved folder syncs, in their order. Empty until the library has been read.
    public private(set) var syncPresets: [SyncPreset] = []
    /// Or it cannot be read.
    public private(set) var hasReadLibrary = false
    public let coordinator: PromptCoordinator
    public var states: ConnectionStates { coordinator.connections }

    @ObservationIgnored let library: Task<ConnectionLibrary?, Never>
    @ObservationIgnored private let log = Log(.appCore)
    @ObservationIgnored private var following: Task<Void, Never>?

    /// Ends what the app itself does with files of the connection. False if the user wants to stay connected.
    @ObservationIgnored var beforeDisconnect: ((ConnectionID) async -> Bool)?

    /// `library` is the task of `SidebarModel`, the only one in the app.
    init(coordinator: PromptCoordinator, library: Task<ConnectionLibrary?, Never>) {
        self.coordinator = coordinator
        self.library = library
        following = Task { [weak self, library] in
            guard let changes = await library.value?.changes() else {
                self?.hasReadLibrary = true
                return
            }
            for await contents in changes {
                self?.saved = contents.connectionsInOrder
                self?.syncPresets = contents.sortedSyncPresets
                self?.hasReadLibrary = true
            }
        }
    }

    deinit { following?.cancel() }

    /// A saved one, or an ad-hoc one that was connected in this run of the app. The saved one wins.
    public func connection(_ id: ConnectionID) -> ConnectionSpec? {
        saved.first { $0.id == id } ?? coordinator.connection(id)
    }

    public func state(of id: ConnectionID) -> ConnectionState? { states.states[id] }

    /// Connecting, connected or reconnecting.
    public func isOpen(_ id: ConnectionID) -> Bool {
        switch state(of: id) {
        case .connecting, .connected, .reconnecting: true
        case .disconnected, nil: false
        }
    }

    // MARK: - Connecting

    /// Connects in the foreground of this window. Once the pin has been read, the state is `connecting` and `onBegin` is
    /// called, in the same turn. Returns when connected. `isSaved` false: no pin, and nothing offers to remember.
    ///
    /// A saved connection is connected as it is stored now, and as an ad-hoc one if it has gone from the library.
    /// Without a window it connects in the background.
    func connect(
        _ spec: ConnectionSpec, isSaved: Bool, in window: WindowID?, onBegin: @MainActor () -> Void
    ) async throws {
        await endStop()
        let stored = isSaved ? await stored(spec.id) : nil
        guard !Task.isCancelled else { throw VFSError.cancelled }
        // Immediate, so that the state is there before `onBegin`.
        let request = Task.immediate { [coordinator] in
            try await coordinator.connect(
                stored?.spec ?? spec, isSaved: stored != nil, certificatePin: stored?.pin,
                origin: window.map { .window($0) } ?? .background)
        }
        onBegin()
        try await withTaskCancellationHandler {
            try await request.value
        } onCancel: {
            request.cancel()
        }
    }

    /// Connect, Reconnect, Retry Now and Try Again: with the spec and pin that are stored now. Shows a question that waits
    /// instead when there is one. Does nothing for an unknown connection.
    public func reconnect(_ id: ConnectionID, in window: WindowID) {
        // No question waits for an engine that has stopped.
        if states.engine != .stopped, coordinator.needsAttention(id) {
            coordinator.review(id, in: window)
            return
        }
        // A failure is in `states`.
        Task { try? await connectAgain(id, in: window) }
    }

    /// Returns when connected.
    func connectAgain(_ id: ConnectionID, in window: WindowID) async throws {
        guard let spec = await stored(id)?.spec ?? coordinator.connection(id) else { throw VFSError.connectionLost }
        try await connect(spec, isSaved: true, in: window) {}
    }

    /// For a restored tab that shows for the first time: only a saved connection with `reconnectAutomatically`, in the
    /// background, and only when it has no session.
    func restore(_ id: ConnectionID) {
        Task {
            guard let stored = await stored(id), stored.spec.reconnectAutomatically, state(of: id) == nil else {
                return
            }
            try? await coordinator.connect(
                stored.spec, isSaved: true, certificatePin: stored.pin, origin: .background)
        }
    }

    /// Nothing happens if `beforeDisconnect` says no.
    public func disconnect(_ id: ConnectionID) {
        Task {
            if let beforeDisconnect, await !beforeDisconnect(id) { return }
            await end(id)
        }
    }

    /// Esc while it connects. What the app does with files of the connection goes on when it is back.
    func cancelConnect(_ id: ConnectionID) { Task { await end(id) } }

    private func end(_ id: ConnectionID) async {
        do {
            try await coordinator.disconnect(id)
        } catch {
            log.error("Cannot disconnect: \(.public(String(reflecting: type(of: error))))")
        }
    }

    /// Stores an ad-hoc connection that the user wants to keep.
    func save(_ spec: ConnectionSpec) async {
        do {
            try await library.value?.save(spec)
        } catch {
            log.error("Cannot store a connection: \(.public(String(reflecting: type(of: error))))")
        }
    }

    /// The saved connection and its pin as they are now.
    func stored(_ id: ConnectionID) async -> (spec: ConnectionSpec, pin: Data?)? {
        guard let library = await library.value,
            let spec = await library.contents.connections.first(where: { $0.id == id })
        else { return nil }
        return (spec, await library.certificatePin(for: id))
    }

    /// The user's own request may launch an engine that has stopped. `EngineClient` then reports `idle`, and the
    /// coordinator connects again, in the background, whatever is open at that moment. So that has to come first.
    private func endStop() async {
        guard states.engine == .stopped else { return }
        coordinator.allowRelaunch()
        for await engine in Observations({ [states] in states.engine }) where engine != .stopped { break }
    }
}
