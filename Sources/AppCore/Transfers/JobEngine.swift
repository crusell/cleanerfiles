import EngineClient
import EngineProtocol
import VFS

/// What the app needs of `EngineClient` for jobs. Tests replace it.
public struct JobEngine: Sendable {
    package var send: @Sendable (Request) async throws -> Reply
    package var status: @Sendable () -> EngineStatus
    package var renewSession: @Sendable () -> Void
    package var allowRelaunch: @Sendable () -> Void
    package var measureTree: @Sendable (Location) -> AsyncThrowingStream<TreeSize, any Error>

    package init(
        send: @escaping @Sendable (Request) async throws -> Reply, status: @escaping @Sendable () -> EngineStatus,
        renewSession: @escaping @Sendable () -> Void, allowRelaunch: @escaping @Sendable () -> Void,
        measureTree: @escaping @Sendable (Location) -> AsyncThrowingStream<TreeSize, any Error> = { _ in
            AsyncThrowingStream { $0.finish(throwing: VFSError.unsupported(operation: "measureTree")) }
        }
    ) {
        self.send = send
        self.status = status
        self.renewSession = renewSession
        self.allowRelaunch = allowRelaunch
        self.measureTree = measureTree
    }

    public init(_ client: EngineClient) {
        self.init(
            send: { try await client.send($0) }, status: { client.status }, renewSession: { client.renewSession() },
            allowRelaunch: { client.allowRelaunch() }, measureTree: { client.measureTree($0) })
    }
}
