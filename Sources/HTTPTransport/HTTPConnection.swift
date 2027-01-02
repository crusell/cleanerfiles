import VFS

/// The file system of one S3 or WebDAV connection, which its sessions share, and the end of its `URLSession`.
public struct HTTPConnection: Sendable {
    public let fileSystem: any FileSystem
    /// Ends every request that runs. Can be called more than once.
    public let close: @Sendable () -> Void

    public init(fileSystem: any FileSystem, close: @escaping @Sendable () -> Void) {
        self.fileSystem = fileSystem
        self.close = close
    }
}
