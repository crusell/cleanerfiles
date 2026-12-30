import EngineProtocol
import SSHTransport
import Synchronization
import TransferEngine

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
    let backends: BackendRegistry
    let jobs: JobHost
    private let latestHello = Mutex<Hello?>(nil)
    private let latestKnownHosts = Mutex<KnownHostsStore?>(nil)

    init(backends: BackendRegistry = BackendRegistry(), clock: EngineClock = .system) {
        self.backends = backends
        jobs = JobHost(backends: backends, clock: clock)
    }

    /// The values of the last `hello`, with the settings of a later `updateSettings`. nil before the first `hello`.
    /// The engine takes these values from nowhere else, in particular not from its own environment.
    var hello: Hello? { latestHello.withLock { $0 } }

    /// The app-owned known-hosts file in the support folder of `hello`. nil before the first `hello`. One actor for all
    /// sessions, because it makes all edits of the file (security.md section 6.3).
    var knownHosts: KnownHostsStore? { latestKnownHosts.withLock { $0 } }

    func makeSession(transport: any EngineTransport) -> EngineSession {
        EngineSession(engine: self, transport: transport)
    }

    func store(_ hello: Hello) {
        latestHello.withLock { $0 = hello }
        let path = "\(hello.supportDirectory)/known_hosts"
        latestKnownHosts.withLock { if $0?.path != path { $0 = KnownHostsStore(path: path) } }
    }

    func store(_ settings: EngineSettings) {
        latestHello.withLock { $0?.settings = settings }
        jobs.update(settings)
    }
}
