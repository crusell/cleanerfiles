import ConnectionStore
import Diagnostics
import EngineProtocol
import Foundation
import LocalFS
import Observation
import VFS

/// The saved and ad-hoc connections as the panes and the sidebar use them. All windows share one.
@MainActor @Observable public final class RemoteConnections {
    /// As in the library, in the order of the Connections window. Empty until that has been read.
    public private(set) var saved: [ConnectionSpec] = []
    /// Or it cannot be read.
    public private(set) var hasReadLibrary = false
    public let coordinator: PromptCoordinator
    public var states: ConnectionStates { coordinator.connections }

    @ObservationIgnored private let library: Task<ConnectionLibrary?, Never>
    @ObservationIgnored private let log = Log(.appCore)
    @ObservationIgnored private var following: Task<Void, Never>?

    /// Ends what the app itself does with files of the connection. False if the user wants to stay connected.
    @ObservationIgnored var beforeDisconnect: ((ConnectionID) async -> Bool)?

    /// SMB shares that are being mounted, with the number of mounts of each.
    private var mountsUnderWay: [ConnectionID: Int] = [:]
    /// Where SMB shares are mounted, as far as the app knows: after a mount of its own, or found among the volumes.
    private var mountPoints: [ConnectionID: VFSPath] = [:]
    @ObservationIgnored private var volumes: [VFSPath: MountedVolume] = [:]
    @ObservationIgnored private let shares: (any ShareMounter)?
    @ObservationIgnored private var watchingVolumes: Task<Void, Never>?
    @ObservationIgnored private var scanning: Task<Void, Never>?
    /// Mounts the share of an SMB connection in a window, as its Connect does there.
    @ObservationIgnored var mount: ((ConnectionSpec, WindowID) -> Void)?
    /// Ejects a volume as Eject does, with the check of the queue. The window asks, or the frontmost one when nil.
    @ObservationIgnored var eject: ((_ mountPoint: VFSPath, _ name: String, _ window: WindowID?) -> Void)?

    /// `library` is the task of `SidebarModel`, the only one in the app. `volumes` tells which SMB shares are mounted.
    init(
        coordinator: PromptCoordinator, library: Task<ConnectionLibrary?, Never>, shares: (any ShareMounter)? = nil,
        volumes: (@Sendable () -> AsyncStream<[VFSPath: MountedVolume]>)? = nil
    ) {
        self.coordinator = coordinator
        self.library = library
        self.shares = shares
        following = Task { [weak self, library] in
            guard let changes = await library.value?.changes() else {
                self?.hasReadLibrary = true
                return
            }
            for await contents in changes {
                self?.saved = contents.connectionsInOrder
                self?.hasReadLibrary = true
                self?.findMountedShares()
            }
        }
        if let volumes {
            watchingVolumes = Task { [weak self, volumes] in
                for await mounted in volumes() {
                    guard let self else { return }
                    self.volumes = mounted
                    mountPoints = mountPoints.filter { mounted[$0.value] != nil }
                    findMountedShares()
                }
            }
        }
    }

    deinit {
        following?.cancel()
        watchingVolumes?.cancel()
        scanning?.cancel()
    }

    /// A saved one, or an ad-hoc one that was connected in this run of the app. The saved one wins.
    public func connection(_ id: ConnectionID) -> ConnectionSpec? {
        saved.first { $0.id == id } ?? coordinator.connection(id)
    }

    /// That of the engine, or for SMB: connecting while the share is being mounted, and connected while it is.
    public func state(of id: ConnectionID) -> ConnectionState? {
        if mountsUnderWay[id] != nil { return .connecting }
        if mountPoints[id] != nil { return .connected }
        return states.states[id]
    }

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
    func connect(
        _ spec: ConnectionSpec, isSaved: Bool, in window: WindowID, onBegin: @MainActor () -> Void
    ) async throws {
        await endStop()
        let stored = isSaved ? await stored(spec.id) : nil
        guard !Task.isCancelled else { throw VFSError.cancelled }
        // Immediate, so that the state is there before `onBegin`.
        let request = Task.immediate { [coordinator] in
            try await coordinator.connect(
                stored?.spec ?? spec, isSaved: stored != nil, certificatePin: stored?.pin, origin: .window(window))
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
        Task {
            guard let spec = await stored(id)?.spec ?? coordinator.connection(id) else { return }
            if spec.protocol.isMountedBySystem {
                mount?(spec, window)
                return
            }
            // A failure is in `states`.
            try? await connect(spec, isSaved: true, in: window) {}
        }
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

    /// Nothing happens if `beforeDisconnect` says no. The share of an SMB connection is ejected instead, with the
    /// questions of Eject in `window`.
    public func disconnect(_ id: ConnectionID, from window: WindowID? = nil) {
        if let mountPoint = mountPoints[id] {
            eject?(mountPoint, volumes[mountPoint]?.name ?? mountPoint.name, window)
            return
        }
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

    // MARK: - SMB shares (local-files.md section 12.1)

    /// Mounts the share of an SMB connection, or finds it mounted. macOS can show its windows meanwhile, and the state
    /// is connecting. Ends with `cancelled` when the task is cancelled.
    func mount(_ spec: ConnectionSpec) async throws -> VFSPath {
        guard let shares else { throw VFSError.unsupported(operation: "mount") }
        mountsUnderWay[spec.id, default: 0] += 1
        defer {
            let left = (mountsUnderWay[spec.id] ?? 1) - 1
            mountsUnderWay[spec.id] = left > 0 ? left : nil
        }
        let mountPoint = try await shares.mount(spec)
        mountPoints[spec.id] = mountPoint
        return mountPoint
    }

    /// The SMB connection whose share holds a local folder.
    func share(showing location: Location) -> ConnectionID? {
        guard location.fileSystem == .local else { return nil }
        let components = location.path.components
        return mountPoints.filter { components.starts(with: $0.value.components) }
            .max { $0.value.components.count < $1.value.components.count }?.key
    }

    /// Shares that another app has mounted, or this one in an earlier run. One lookup at a time: a later one replaces
    /// an earlier one, which can wait for a server that does not answer.
    private func findMountedShares() {
        let wanted = saved.filter { $0.protocol.isMountedBySystem && mountPoints[$0.id] == nil }
        scanning?.cancel()
        guard let shares, !wanted.isEmpty, !volumes.isEmpty else { return }
        scanning = Task { [weak self] in
            let found = await shares.mountPoints(of: wanted)
            guard !Task.isCancelled, let self else { return }
            for (id, mountPoint) in found where volumes[mountPoint] != nil { mountPoints[id] = mountPoint }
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
    private func stored(_ id: ConnectionID) async -> (spec: ConnectionSpec, pin: Data?)? {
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
