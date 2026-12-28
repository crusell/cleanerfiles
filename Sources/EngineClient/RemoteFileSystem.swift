import EngineProtocol
import Foundation
import VFS

/// A file system of the engine, so that the app can hold `any FileSystem` for every pane.
public struct RemoteFileSystem: FileSystem {
    public let id: FileSystemID
    private let client: EngineClient

    public init(id: FileSystemID, client: EngineClient) {
        self.id = id
        self.client = client
    }

    /// What the file system in the engine can do, also through jobs, and not what the functions of this proxy accept.
    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        guard case .capabilities(let capabilities) = try await client.send(.capabilities(location(path))) else {
            throw VFSError.wrongReply
        }
        return capabilities
    }

    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        client.list(location(directory))
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        guard case .entry(let entry) = try await client.send(.stat(location(path), followSymlinks: followSymlinks))
        else { throw VFSError.wrongReply }
        return entry
    }

    public func makeName(_ display: String) async throws -> FileName {
        // An XPC string may end at a zero byte, so the engine could accept a shorter name.
        guard !display.utf8.contains(0) else { throw VFSError.nameInvalid(display) }
        guard case .name(let name) = try await client.send(.makeName(id, display)) else { throw VFSError.wrongReply }
        return name
    }

    // The app never streams bytes, and it makes changes by submitting jobs (architecture.md section 5). So neither
    // these nor the optional operations are sent to the engine.

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        throw VFSError.unsupported(operation: "openRead")
    }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        throw VFSError.unsupported(operation: "openWrite")
    }

    public func createDirectory(_ path: VFSPath) async throws {
        throw VFSError.unsupported(operation: "createDirectory")
    }

    public func remove(_ path: VFSPath) async throws {
        throw VFSError.unsupported(operation: "remove")
    }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        throw VFSError.unsupported(operation: "rename")
    }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        throw VFSError.unsupported(operation: "setAttributes")
    }

    private func location(_ path: VFSPath) -> Location {
        Location(fileSystem: id, path: path)
    }
}
