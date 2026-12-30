import ConnectionStore
import EngineClient
import EngineProtocol
import Foundation
import VFS

/// The engine of the app with its models.
@MainActor public final class AppEngine {
    public let transfers: TransferQueueModel
    public let jobs: JobEngine
    public let prompts: PromptQueue
    public let conflicts: ConflictModel
    private let router: EngineEventRouter
    private let updates: AsyncStream<EngineUpdate>
    private var reading: Task<Void, Never>?

    /// Launches nothing until `start`. `listings` gives the listing of every folder that is open now, with its file
    /// system, and `directoriesChanged` gets the folders that a job has changed.
    public convenience init(
        listings: @escaping () -> [(fileSystem: FileSystemID, listing: ListingModel)],
        directoriesChanged: @escaping ([Location]) -> Void
    ) {
        let client = EngineClient(hello: .ofApp, handler: PromptCoordinator())
        self.init(
            jobs: JobEngine(client), updates: client.updates, listings: listings,
            directoriesChanged: directoriesChanged)
    }

    /// For tests.
    package init(
        jobs: JobEngine, updates: AsyncStream<EngineUpdate>,
        listings: @escaping () -> [(fileSystem: FileSystemID, listing: ListingModel)],
        directoriesChanged: @escaping ([Location]) -> Void
    ) {
        self.jobs = jobs
        self.updates = updates
        transfers = TransferQueueModel(engine: jobs)
        transfers.onDirectoriesChanged = directoriesChanged
        prompts = PromptQueue()
        conflicts = ConflictModel(transfers: transfers, prompts: prompts)
        router = EngineEventRouter(connections: ConnectionStates(), listings: listings)
        router.jobs = transfers
    }

    deinit { reading?.cancel() }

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
