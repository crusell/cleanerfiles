import Testing
import VFS

/// One connected file system that the conformance suite runs against (`testing.md` section 4.2).
public struct ConformanceSubject: Sendable, CustomTestStringConvertible {
    /// Connects to something that must fail, and throws what the backend made of it.
    public struct ConnectErrors: Sendable {
        public var unresolvableHost, closedPort: @Sendable () async throws -> Void

        public init(
            unresolvableHost: @escaping @Sendable () async throws -> Void,
            closedPort: @escaping @Sendable () async throws -> Void
        ) {
            self.unresolvableHost = unresolvableHost
            self.closedPort = closedPort
        }
    }

    public var name: String
    public var id: FileSystemID
    /// An existing directory, writable unless the file system is read-only.
    public var scratch: VFSPath
    /// An existing directory that holds exactly `SeedTree.nodes(symlinks:)`, with symlinks as the capability says.
    public var seed: VFSPath
    /// A remote backend has the same capabilities for every path.
    public var isRemote: Bool { id != .local }
    /// Entries that the test user may not read, list or remove. They are outside `seed`.
    /// `nil` for a backend without permissions.
    public var deniedFile: VFSPath?
    public var deniedDirectory: VFSPath?
    /// The part size of a backend that continues interrupted writes in whole parts.
    public var partSize: Int?
    /// Text that the backend's name encoding cannot represent.
    public var unrepresentableName: String?
    /// The server's documented normalisation of names.
    public var normalise: @Sendable (FileName) -> FileName
    /// Names of C32 that the server cannot hold, so that the backend refuses them.
    public var refusedNames: Set<FileName>
    /// The server shows links, so `symlinks` is true, but it makes none: `createSymlink` is `unsupported`.
    public var refusesToMakeLinks: Bool
    /// The text that the server gives for the target of a link in `seed`, from the text that the link was made with.
    public var seedLinkTarget: @Sendable (String) -> String
    /// Folders exist only through what is in them, as in S3: no write misses its parent, and none can be renamed.
    public var hasImpliedFolders: Bool
    /// Files that the volume itself adds beside others, such as "._name" on exFAT. The checks leave them out of listings.
    public var isCompanion: @Sendable (Entry) -> Bool
    /// `nil` when there is nothing to connect to.
    public var connectErrors: ConnectErrors?
    /// A file system over the same storage that prepares and removes the checks' files, for one that cannot write;
    /// nil means the file system under test does it.
    public var writer: (@Sendable () async throws -> any FileSystem)?
    public var connect: @Sendable () async throws -> any FileSystem

    public init(
        name: String, id: FileSystemID, scratch: VFSPath, seed: VFSPath, deniedFile: VFSPath? = nil,
        deniedDirectory: VFSPath? = nil, partSize: Int? = nil, unrepresentableName: String? = nil,
        normalise: @escaping @Sendable (FileName) -> FileName = { $0 }, refusedNames: Set<FileName> = [],
        refusesToMakeLinks: Bool = false, seedLinkTarget: @escaping @Sendable (String) -> String = { $0 },
        hasImpliedFolders: Bool = false,
        isCompanion: @escaping @Sendable (Entry) -> Bool = { _ in false }, connectErrors: ConnectErrors? = nil,
        writer: (@Sendable () async throws -> any FileSystem)? = nil,
        connect: @escaping @Sendable () async throws -> any FileSystem
    ) {
        self.name = name
        self.id = id
        self.scratch = scratch
        self.seed = seed
        self.deniedFile = deniedFile
        self.deniedDirectory = deniedDirectory
        self.partSize = partSize
        self.unrepresentableName = unrepresentableName
        self.normalise = normalise
        self.refusedNames = refusedNames
        self.refusesToMakeLinks = refusesToMakeLinks
        self.seedLinkTarget = seedLinkTarget
        self.hasImpliedFolders = hasImpliedFolders
        self.isCompanion = isCompanion
        self.connectErrors = connectErrors
        self.writer = writer
        self.connect = connect
    }

    public var testDescription: String { name }
}
