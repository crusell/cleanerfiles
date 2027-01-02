import ConnectionStore
import Credentials
import EngineClient
import EngineProtocol
import Foundation
import VFS

/// The engine of the app with its models.
@MainActor public final class AppEngine {
    public let transfers: TransferQueueModel
    public let jobs: JobEngine
    /// Connects, and answers what the engine asks.
    public let coordinator: PromptCoordinator
    /// The queue of the coordinator.
    public let prompts: PromptQueue
    public let conflicts: ConflictModel
    public let previews: QuickLookCache
    private let router: EngineEventRouter
    private let updates: AsyncStream<EngineUpdate>
    /// nil for a test that reaches no folder of a connection.
    private nonisolated let fileSystems: (@Sendable (ConnectionID) -> any FileSystem)?
    private var reading: Task<Void, Never>?

    /// Launches nothing until `start`. `listings` gives the listing of every folder that is open now, with its file
    /// system, and `directoriesChanged` gets the folders that a job has changed.
    public convenience init(
        listings: @escaping () -> [(fileSystem: FileSystemID, listing: ListingModel)],
        directoriesChanged: @escaping ([Location]) -> Void
    ) {
        let coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: ConnectionStates(), credentials: CredentialStore())
        let client = EngineClient(hello: .ofApp, handler: coordinator)
        self.init(
            jobs: JobEngine(client), updates: client.updates, coordinator: coordinator, listings: listings,
            directoriesChanged: directoriesChanged, fileSystems: Self.fileSystems(of: client))
    }

    /// For tests. The coordinator is the one that answers the engine behind `jobs`.
    package init(
        jobs: JobEngine, updates: AsyncStream<EngineUpdate>, coordinator: PromptCoordinator,
        listings: @escaping () -> [(fileSystem: FileSystemID, listing: ListingModel)],
        directoriesChanged: @escaping ([Location]) -> Void,
        fileSystems: (@Sendable (ConnectionID) -> any FileSystem)? = nil
    ) {
        self.fileSystems = fileSystems
        self.jobs = jobs
        self.updates = updates
        transfers = TransferQueueModel(engine: jobs)
        transfers.onDirectoriesChanged = directoriesChanged
        self.coordinator = coordinator
        coordinator.send = jobs.send
        coordinator.allowRelaunch = jobs.allowRelaunch
        prompts = coordinator.prompts
        conflicts = ConflictModel(transfers: transfers, prompts: prompts)
        previews = QuickLookCache(engine: jobs, connections: coordinator.connections)
        router = EngineEventRouter(connections: coordinator.connections, listings: listings)
        router.jobs = transfers
        router.certificatePins = coordinator
        router.previews = previews
    }

    deinit { reading?.cancel() }

    /// The folders of a connection, which the engine reads.
    public nonisolated func fileSystem(of connection: ConnectionID) -> any FileSystem {
        guard let fileSystems else { preconditionFailure("This engine has no client") }
        return fileSystems(connection)
    }

    package nonisolated static func fileSystems(
        of client: EngineClient
    ) -> @Sendable (ConnectionID) -> any FileSystem {
        { RemoteFileSystem(id: .connection($0), client: client) }
    }

    /// Reads the updates of the client for the life of the app and asks for the queue, which launches the engine.
    public func start() {
        guard reading == nil else { return }
        reading = Task { [updates, router, transfers] in
            for await update in updates {
                router.receive(update)
                if case .status(let status) = update { transfers.engineChanged(to: status) }
            }
        }
        Task { [transfers] in await transfers.load() }
    }

    /// Once per launch: notes the version of the stored items and deletes those of connections that no longer exist
    /// (security.md section 5.4). `savedConnections` must throw when they could not be read. The Keychain is asked on the
    /// actor of the store.
    public func prepareCredentials(
        defaults: UserDefaults, savedConnections: @escaping @Sendable () async throws -> Set<UUID>
    ) async {
        defaults.set(1, forKey: "credentialsSchemaVersion")
        // The store logs its errors, and nothing is deleted then.
        try? await coordinator.credentials.sweepOrphans(savedConnections: savedConnections)
    }
}

extension Hello {
    /// The paths have no slash at the end. Computing them creates nothing.
    fileprivate static var ofApp: Hello {
        let support = ConnectionLibrary.defaultDirectory.deletingLastPathComponent()
        // The folder in Caches has the same name (architecture.md section 1.1).
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: support.lastPathComponent)
        return Hello(
            sshAuthSock: ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], supportDirectory: support.path,
            cacheDirectory: cache.path, settings: EngineSettings())
    }
}
