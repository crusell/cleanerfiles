import VFS

/// The file system of one S3 or WebDAV connection, which its sessions share, and the end of its `URLSession`.
public struct HTTPConnection: Sendable {
    public let fileSystem: any FileSystem
    /// Ends every request that runs. Can be called more than once.
    public let close: @Sendable () -> Void
    /// Says when the server no longer accepts the login, so that the connection ends as after a refused login. For a
    /// request that is refused alone, for one path, it says nothing.
    public let refusal: LoginRefusal

    public init(
        fileSystem: any FileSystem, refusal: LoginRefusal = LoginRefusal(), close: @escaping @Sendable () -> Void
    ) {
        self.fileSystem = fileSystem
        self.refusal = refusal
        self.close = close
    }
}
