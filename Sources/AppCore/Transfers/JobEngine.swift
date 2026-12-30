import EngineClient
import EngineProtocol

/// What the app needs of `EngineClient` for jobs. Tests replace it.
public struct JobEngine: Sendable {
    package var send: @Sendable (Request) async throws -> Reply
    package var status: @Sendable () -> EngineStatus
    package var renewSession: @Sendable () -> Void
    package var allowRelaunch: @Sendable () -> Void

    package init(
        send: @escaping @Sendable (Request) async throws -> Reply, status: @escaping @Sendable () -> EngineStatus,
        renewSession: @escaping @Sendable () -> Void, allowRelaunch: @escaping @Sendable () -> Void
    ) {
        self.send = send
        self.status = status
        self.renewSession = renewSession
        self.allowRelaunch = allowRelaunch
    }

    public init(_ client: EngineClient) {
        self.init(
            send: { try await client.send($0) }, status: { client.status }, renewSession: { client.renewSession() },
            allowRelaunch: { client.allowRelaunch() })
    }
}
