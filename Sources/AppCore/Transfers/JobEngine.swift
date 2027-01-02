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
    /// `fetchToCache` for a preview, with the id of the request. Cancelling the task sends `cancelRequest` with it.
    package var fetchPreview: @Sendable (Location, RequestID) async throws -> CachedFile
    /// `EngineClient.fetchForEditing`.
    package var fetchForEditing: @Sendable (_ file: Location, _ discardingChanges: Bool) async throws -> CachedFile

    package init(
        send: @escaping @Sendable (Request) async throws -> Reply, status: @escaping @Sendable () -> EngineStatus,
        renewSession: @escaping @Sendable () -> Void, allowRelaunch: @escaping @Sendable () -> Void,
        measureTree: @escaping @Sendable (Location) -> AsyncThrowingStream<TreeSize, any Error> = { _ in
            AsyncThrowingStream { $0.finish(throwing: VFSError.unsupported(operation: "measureTree")) }
        },
        fetchPreview: @escaping @Sendable (Location, RequestID) async throws -> CachedFile = { _, _ in
            throw VFSError.unsupported(operation: "fetchToCache")
        },
        fetchForEditing: @escaping @Sendable (Location, Bool) async throws -> CachedFile = { _, _ in
            throw VFSError.unsupported(operation: "fetchToCache")
        }
    ) {
        self.send = send
        self.status = status
        self.renewSession = renewSession
        self.allowRelaunch = allowRelaunch
        self.measureTree = measureTree
        self.fetchPreview = fetchPreview
        self.fetchForEditing = fetchForEditing
    }

    public init(_ client: EngineClient) {
        self.init(
            send: { try await client.send($0) }, status: { client.status }, renewSession: { client.renewSession() },
            allowRelaunch: { client.allowRelaunch() }, measureTree: { client.measureTree($0) },
            fetchPreview: { try await client.fetchPreview($0, id: $1) },
            fetchForEditing: { try await client.fetchForEditing($0, discardingChanges: $1) })
    }
}
