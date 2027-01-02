import Darwin
import EngineProtocol
import Foundation
import SSHTransport
import Synchronization
import TransferEngine
import VFS

/// How a session sends to its app. The XPC peer implements it; tests use a double.
protocol EngineTransport: Sendable {
    func send(_ message: EngineMessage)

    /// `reply` is called exactly once, from any thread, also when sending fails or the app has gone. It can run inside
    /// this call. `Answer` is the type that `Message` names for the request.
    func ask<Answer: Codable & Sendable>(
        _ id: RequestID, _ request: EngineRequest, reply: @escaping @Sendable (Result<Answer, any Error>) -> Void)
}

/// The state all sessions share.
final class Engine: Sendable {
    /// What the last `hello` brought. Apart from `Engine`, so that the pools can read it without holding that.
    private final class Greeting: Sendable {
        let hello = Mutex<Hello?>(nil)
        let knownHosts = Mutex<KnownHostsStore?>(nil)
        let cache = Mutex<FileCache?>(nil)
    }

    let clock: EngineClock
    let backends: BackendRegistry
    let pools: ConnectionPools
    let archives: ArchivePool
    let jobs: JobHost
    let plans = SyncPlanStore()
    private let greeting = Greeting()

    /// `runtimeDirectory` is the one of `RuntimeDirectory`. Without it no backend can start `ssh`.
    init(
        backends: BackendRegistry = BackendRegistry(), clock: EngineClock = .system, runtimeDirectory: String? = nil
    ) {
        self.clock = clock
        self.backends = backends
        pools = ConnectionPools(
            clock: clock, localFileSystem: { try backends.fileSystem(.local) },
            makeLink: { [greeting] spec, certificatePin in
                let ssh = runtimeDirectory.flatMap { Self.sshSettings(greeting, runtimeDirectory: $0) }
                var context = BackendContext(certificatePin: certificatePin, ssh: ssh)
                if let hello = greeting.hello.withLock({ $0 }) {
                    // Zero would send without a pause.
                    context.keepAlive = .seconds(max(1, hello.settings.keepAliveSeconds))
                }
                return try backends.makeLink(for: spec, context)
            })
        archives = ArchivePool(
            clock: clock,
            indexDirectory: { [greeting] in
                greeting.hello.withLock { $0?.cacheDirectory }.map {
                    URL(filePath: $0, directoryHint: .isDirectory).appending(path: "ArchiveIndex")
                }
            }, isConnected: { [pools] in pools.status(of: $0).isConnected })
        jobs = JobHost(
            sessions: EngineSessions(pools: pools, archives: archives), clock: clock,
            cache: { [greeting] in greeting.cache.withLock { $0 } },
            activeFileSystemsChanged: { [pools, archives] in
                pools.jobFileSystemsChanged()
                archives.update()
            })
        // `jobs` holds the pools, and `archives` holds `pools`.
        pools.observe(
            statusChanged: { [weak jobs, weak archives] in
                archives?.update()
                jobs?.sessionsChanged()
            },
            jobFileSystems: { [weak jobs] in jobs?.fileSystemsOfActiveJobs() ?? [] })
        archives.observe(
            ArchivePool.Surroundings(
                stat: { [weak self] container in
                    guard let self else { throw VFSError.cancelled }
                    return try await fileSystem(container.fileSystem).stat(container.path, followSymlinks: true)
                },
                fetch: { [weak self] container in
                    guard let self else { throw VFSError.cancelled }
                    return try await fetchToCache(container, for: .archive, discardingChanges: false, as: JobID())
                },
                jobFileSystems: { [weak jobs] in jobs?.fileSystemsOfActiveJobs() ?? [] },
                statusChanged: { [weak jobs] in jobs?.sessionsChanged() }))
    }

    /// The values of the last `hello`, with the settings of a later `updateSettings`. nil before the first `hello`.
    /// The engine takes these values from nowhere else, in particular not from its own environment.
    var hello: Hello? { greeting.hello.withLock { $0 } }

    /// The app-owned known-hosts file in the support folder of `hello`. nil before the first `hello`. One actor for all
    /// sessions, because it makes all edits of the file (security.md section 6.3).
    var knownHosts: KnownHostsStore? { greeting.knownHosts.withLock { $0 } }

    /// In the cache folder of `hello`. nil before the first `hello`. One for all sessions, because it knows who is at work
    /// on a file.
    var cache: FileCache? { greeting.cache.withLock { $0 } }

    func makeSession(transport: any EngineTransport) -> EngineSession {
        EngineSession(engine: self, transport: transport)
    }

    func store(_ hello: Hello) {
        greeting.hello.withLock { $0 = hello }
        let path = "\(hello.supportDirectory)/known_hosts"
        greeting.knownHosts.withLock { if $0?.path != path { $0 = KnownHostsStore(path: path) } }
        greeting.cache.withLock { cache in
            guard cache?.directory != hello.cacheDirectory else { return }
            let new = FileCache(directory: hello.cacheDirectory, clock: clock)
            cache = new
            Task { await new.cleanUp() }
        }
    }

    func store(_ settings: EngineSettings) {
        greeting.hello.withLock { $0?.settings = settings }
        pools.update(settings)
        jobs.update(settings)
    }

    /// The file system for a request. Throws `connectionLost` for a connection that is not open, also when a restart of
    /// the engine closed it. One that was disconnected as idle connects again. An archive is opened, and gives each name
    /// once.
    func fileSystem(_ id: FileSystemID) async throws -> any FileSystem {
        if case .connection(let connection) = id, !backends.has(id) { return try await pools.fileSystem(connection) }
        if case .archive(let container) = id, !backends.has(id) {
            return try await archives.transferSession(container)
        }
        return try backends.fileSystem(id)
    }

    /// The file system for a listing or a single entry that the app shows. Of an archive it gives the entries while they
    /// are being found.
    func browseFileSystem(_ id: FileSystemID, looksAtServer: Bool) async throws -> any FileSystem {
        guard case .archive(let container) = id, !backends.has(id) else { return try await fileSystem(id) }
        return try await archives.browseSession(container, looksAtServer: looksAtServer)
    }

    /// The file system for a comparison whose last one has lost its connection. Waits while the connection comes back by
    /// itself, and connects again one that was disconnected as idle. Throws when that is given up, and `connectionLost`
    /// when the user has disconnected.
    func fileSystemAfterLoss(_ id: FileSystemID) async throws -> any FileSystem {
        if case .connection(let connection) = id, !backends.has(id) {
            return try await pools.fileSystemAfterLoss(connection)
        }
        if case .archive(let container) = id, !backends.has(id) {
            if case .connection = container.fileSystem { _ = try await fileSystemAfterLoss(container.fileSystem) }
            return try await archives.transferSession(container)
        }
        return try backends.fileSystem(id)
    }

    /// Runs as the job `id`, unless the cache has the file as it is on the server now.
    func fetchToCache(
        _ location: Location, for purpose: CachePurpose, discardingChanges: Bool, as id: JobID
    ) async throws -> CachedFile {
        guard let cache, let hello else { throw VFSError.unsupported(operation: "fetchToCache") }
        let spec = JobSpec(
            operation: .fetchToCache(source: location, purpose: purpose), conflictPolicy: .overwrite,
            origin: purpose == .edit ? .remoteEdit : .preview, showInQueue: purpose != .preview)
        do {
            return try await cache.fetch(
                location, for: purpose, discardingChanges: discardingChanges, cap: hello.settings.cacheSizeLimit
            ) {
                try await self.fileSystem(location.fileSystem).stat(location.path, followSymlinks: true)
            } download: { [jobs] item in
                try await jobs.download(item, spec, as: id)
            }
        } catch let error as CacheUnavailable {
            jobs.report(.cacheUnavailable(error.error))
            throw error.error
        }
    }

    /// An archive that was opened from the file is closed when its purpose goes.
    func removeFromCache(_ location: Location, for purpose: CachePurpose, discardingChanges: Bool) async throws {
        defer { if purpose == .archive { archives.close(location) } }
        try await cache?.remove(location, for: purpose, discardingChanges: discardingChanges)
    }

    /// The host aliases of the user's `ssh` configuration (protocols.md section 3.4). `@concurrent`, because it reads
    /// files.
    @concurrent
    func sshConfigHosts() async throws -> [String] {
        guard let hello, let account = Self.account else {
            throw VFSError.unsupported(operation: "listSSHConfigHosts")
        }
        return SSHConfigHosts.aliases(homeDirectory: Self.homeDirectory(for: hello, account: account.home))
    }

    /// Refuses new connections and archives. The result closes the connections that stand, and waits for the archives that
    /// were being opened.
    func beginClosingSessions() -> @Sendable () async -> Void {
        let openings = archives.beginShutdown()
        let connections = pools.beginShutdown()
        return {
            // First, so that nothing waits for a server.
            await connections()
            await openings()
        }
    }

    /// For the exit of the engine: the queue ends, and then the connections. Returns at once, and has the rules of
    /// `IdleExit`.
    func beginShutdown() -> Task<Void, Never> {
        let closeSessions = beginClosingSessions()
        let queue = jobs.beginShutdown()
        return Task {
            await queue.value
            await closeSessions()
        }
    }

    // MARK: ssh

    private static func sshSettings(_ greeting: Greeting, runtimeDirectory: String) -> SSHTransportSettings? {
        guard let hello = greeting.hello.withLock({ $0 }), let knownHosts = greeting.knownHosts.withLock({ $0 }),
            let account
        else { return nil }
        // This runs on the queue of the pools.
        let home = homeDirectory(for: hello, account: account.home)
        return SSHTransportSettings(
            runtimeDirectory: runtimeDirectory, knownHosts: knownHosts, homeDirectory: home,
            userName: account.name, authSocket: hello.sshAuthSock, askpassPath: askpassPath)
    }

    /// The home folder whose `.ssh` the engine reads: the one of the account. Checks a file in a debug engine.
    private static func homeDirectory(for hello: Hello, account: String) -> String {
        #if DEBUG
            // For tests: the configuration of `ssh` then names no file of the user.
            var isFolder: ObjCBool = false
            let debugHome = "\(hello.supportDirectory)/debug-home"
            let hasDebugHome = FileManager.default.fileExists(atPath: debugHome, isDirectory: &isFolder)
            return hasDebugHome && isFolder.boolValue ? debugHome : account
        #else
            return account
        #endif
    }

    /// From the password database and not from the environment.
    private static let account: (name: String, home: String)? = {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: 16_384) { buffer in
            var entry = passwd()
            var result: UnsafeMutablePointer<passwd>?
            guard getpwuid_r(getuid(), &entry, buffer.baseAddress, buffer.count, &result) == 0, result != nil
            else { return nil }
            return (String(cString: entry.pw_name), String(cString: entry.pw_dir))
        }
    }()

    /// Beside `Contents/XPCServices/CleanerFilesEngine.xpc` in the app, and never from `PATH` (security.md section 5.6).
    private static let askpassPath = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Helpers/cfm-askpass").path(percentEncoded: false)
}
