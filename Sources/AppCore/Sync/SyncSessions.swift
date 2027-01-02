import EngineProtocol
import VFS

/// The open sync windows. All main windows share one.
@MainActor public final class SyncSessions {
    public let remote: RemoteConnections?
    private let transfers: TransferQueueModel
    private let fileSystem: @Sendable (FileSystemID) -> (any FileSystem)?
    /// The main windows that are open, the front one first.
    private let mainWindows: @MainActor () -> [WindowID]
    private let connections: ConnectionStates
    private var sessions: [SyncSessionID: (model: SyncSessionModel, opener: WindowID)] = [:]

    init(
        transfers: TransferQueueModel, remote: RemoteConnections?,
        fileSystem: @escaping @Sendable (FileSystemID) -> (any FileSystem)?,
        mainWindows: @escaping @MainActor () -> [WindowID]
    ) {
        self.transfers = transfers
        self.remote = remote
        self.fileSystem = fileSystem
        self.mainWindows = mainWindows
        // Without `remote` no folder is on a server.
        connections = remote?.states ?? ConnectionStates()
    }

    /// With the folders of both panes of the window.
    public func begin(left: Location, right: Location, from window: WindowID) -> SyncSessionID {
        add(SyncSetup(left: left, right: right), from: window)
    }

    /// Starts at Compare. nil for an unknown preset.
    public func begin(preset: SyncPresetID, from window: WindowID) -> SyncSessionID? {
        guard let preset = remote?.syncPreset(preset) else { return nil }
        return add(SyncSetup(SyncSpec(preset.spec)), preset: preset.id, from: window)
    }

    public func session(_ id: SyncSessionID) -> SyncSessionModel? { sessions[id]?.model }

    /// The main window that a session belongs to now: the one that opened it, else the frontmost one, else nil.
    public func mainWindow(of id: SyncSessionID) -> WindowID? {
        sessions[id].flatMap { mainWindow(openedBy: $0.opener) }
    }

    /// The window has closed.
    public func close(_ id: SyncSessionID) { sessions.removeValue(forKey: id)?.model.close() }

    private func mainWindow(openedBy opener: WindowID) -> WindowID? {
        let open = mainWindows()
        return open.contains(opener) ? opener : open.first
    }

    private func add(_ setup: SyncSetup, preset: SyncPresetID? = nil, from window: WindowID) -> SyncSessionID {
        let model = SyncSessionModel(
            setup: setup, presetID: preset, startsComparing: preset != nil, transfers: transfers,
            connections: connections,
            connect: { [weak self] in
                guard let self else { throw CancellationError() }
                try await connect($0, openedBy: window)
            },
            capabilities: { [fileSystem] location in
                // A local folder or a server. The session asks only for a server that is connected.
                if case .archive = location.fileSystem { throw VFSError.unsupported(operation: "sync") }
                guard let files = fileSystem(location.fileSystem) else {
                    throw VFSError.unsupported(operation: "sync")
                }
                return try await files.capabilities(at: location.path)
            })
        sessions[model.id] = (model, window)
        return model.id
    }

    /// A question for a password shows in the main window of the session, if there is one.
    private func connect(_ id: ConnectionID, openedBy opener: WindowID) async throws {
        guard let remote else { throw SyncSessionModel.unknownServer }
        // From the library, which may not have reached `saved` yet.
        let stored = await remote.stored(id)?.spec
        guard let spec = stored ?? remote.coordinator.connection(id) else { throw SyncSessionModel.unknownServer }
        try await remote.connect(spec, isSaved: stored != nil, in: mainWindow(openedBy: opener)) {}
    }
}
