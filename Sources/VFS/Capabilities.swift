public struct Capabilities: Equatable, Codable, Sendable {
    public var caseSensitive: Bool
    public var resumeRead: Bool  // openRead with offset > 0
    public var resumeWrite: Bool  // WriteOptions.mode == .resume
    public var atomicRename: Bool  // rename replaces the target atomically
    // the object appears only on ByteSink.finish(), so no temporary name is needed (S3)
    public var sinkPublishesAtomically: Bool
    public var bulkRemove: Bool  // removeMany is available
    public var copyWithinFileSystem: Bool
    public var checksums: Set<ChecksumAlgorithm>
    public var setModifiedOnWrite: Bool  // WriteOptions.modified is honoured on finish()
    public var setModified: Bool  // setAttributes can change the modification date afterwards
    public var posixPermissions: Bool
    public var symlinks: Bool
    public var trash: Bool
    public var freeSpace: Bool
    public var maxConcurrentOperations: Int  // per connection; the pool multiplies connections
    public var readOnly: Bool  // can differ by folder, also on a remote file system (FileSystem.capabilities)
    public var limited: Bool  // legacy SCP mode: UI shows a "limited" badge

    /// A file cannot be read and another written at the same time with one session.
    package var doesOneThingAtATime: Bool { maxConcurrentOperations < 2 }

    public init(
        caseSensitive: Bool,
        resumeRead: Bool,
        resumeWrite: Bool,
        atomicRename: Bool,
        sinkPublishesAtomically: Bool,
        bulkRemove: Bool,
        copyWithinFileSystem: Bool,
        checksums: Set<ChecksumAlgorithm>,
        setModifiedOnWrite: Bool,
        setModified: Bool,
        posixPermissions: Bool,
        symlinks: Bool,
        trash: Bool,
        freeSpace: Bool,
        maxConcurrentOperations: Int,
        readOnly: Bool,
        limited: Bool
    ) {
        self.caseSensitive = caseSensitive
        self.resumeRead = resumeRead
        self.resumeWrite = resumeWrite
        self.atomicRename = atomicRename
        self.sinkPublishesAtomically = sinkPublishesAtomically
        self.bulkRemove = bulkRemove
        self.copyWithinFileSystem = copyWithinFileSystem
        self.checksums = checksums
        self.setModifiedOnWrite = setModifiedOnWrite
        self.setModified = setModified
        self.posixPermissions = posixPermissions
        self.symlinks = symlinks
        self.trash = trash
        self.freeSpace = freeSpace
        self.maxConcurrentOperations = maxConcurrentOperations
        self.readOnly = readOnly
        self.limited = limited
    }
}

public enum ChecksumAlgorithm: String, Hashable, Codable, Sendable {
    case crc32, crc32c, md5, sha1, sha256
}
