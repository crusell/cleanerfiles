import EngineProtocol
import Synchronization

/// How a session sends to its app. The XPC peer implements it; tests use a double.
protocol EngineTransport: Sendable {
    func send(_ message: EngineMessage)
}

/// The state all sessions share.
final class Engine: Sendable {
    let backends: BackendRegistry
    private let latestHello = Mutex<Hello?>(nil)

    init(backends: BackendRegistry = BackendRegistry()) {
        self.backends = backends
    }

    /// The values of the last `hello`, with the settings of a later `updateSettings`. nil before the first `hello`.
    /// The engine takes these values from nowhere else, in particular not from its own environment.
    var hello: Hello? { latestHello.withLock { $0 } }

    func makeSession(transport: any EngineTransport) -> EngineSession {
        EngineSession(engine: self, transport: transport)
    }

    func store(_ hello: Hello) {
        latestHello.withLock { $0 = hello }
    }

    func store(_ settings: EngineSettings) {
        latestHello.withLock { $0?.settings = settings }
    }
}
