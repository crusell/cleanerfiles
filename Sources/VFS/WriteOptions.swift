public struct WriteOptions: Equatable, Codable, Sendable {
    public enum Mode: Equatable, Codable, Sendable {
        case create  // fail if exists
        case truncate
        case resume(at: UInt64)
    }

    public var mode: Mode  // .create (fail if exists), .truncate, .resume(at: UInt64)
    public var expectedSize: UInt64?  // lets S3 choose part size, FTP send ALLO; legacy SCP needs it
    public var modified: Timestamp?  // applied on finish when the backend can
    public var permissions: UInt16?
    /// The local file system marks the file as downloaded, with the quarantine attribute (security.md section 4.4).
    public var isDownload: Bool
    /// An interrupted write of the caller's own, from ByteSink.uploadID: `.resume` goes on with it, `.truncate` gives
    /// it up, also if the opening then fails with `isADirectory`. Other uploads are never touched. A backend whose sinks
    /// have no uploadID ignores it.
    public var uploadID: String?

    public init(
        mode: Mode, expectedSize: UInt64? = nil, modified: Timestamp? = nil, permissions: UInt16? = nil,
        isDownload: Bool = false, uploadID: String? = nil
    ) {
        self.mode = mode
        self.expectedSize = expectedSize
        self.modified = modified
        self.permissions = permissions
        self.isDownload = isDownload
        self.uploadID = uploadID
    }
}

/// Only non-nil fields are applied. A backend throws `VFSError.unsupported` naming the first field it cannot set.
public struct AttributeChanges: Equatable, Codable, Sendable {
    public var modified: Timestamp?
    public var created: Timestamp?  // local only
    public var permissions: UInt16?  // POSIX mode bits
    public var owner: String?  // local only, needs privilege: out of scope in v1 UI
    public var group: String?
    public var locked: Bool?  // local: the user immutable flag
    public var tags: [String]?  // local: Finder tags

    public init(
        modified: Timestamp? = nil, created: Timestamp? = nil, permissions: UInt16? = nil, owner: String? = nil,
        group: String? = nil, locked: Bool? = nil, tags: [String]? = nil
    ) {
        self.modified = modified
        self.created = created
        self.permissions = permissions
        self.owner = owner
        self.group = group
        self.locked = locked
        self.tags = tags
    }
}
