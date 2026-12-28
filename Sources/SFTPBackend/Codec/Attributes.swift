import VFS

/// A name and its value: an extension in `INIT` and `VERSION`, or an extended attribute.
struct SFTPExtensionPair: Equatable, Sendable {
    var name: [UInt8]
    var value: [UInt8]
}

/// The `ATTRS` structure. What is nil is absent on the wire.
struct SFTPAttributes: Equatable, Sendable {
    struct Owner: Equatable, Sendable {
        var uid: UInt32
        var gid: UInt32
    }

    /// Seconds since 1970.
    struct Times: Equatable, Sendable {
        var accessed: UInt32
        var modified: UInt32
    }

    var size: UInt64?
    var owner: Owner?
    var permissions: UInt32?
    var times: Times?
    /// An empty list is not the same as nil: it has its flag and a count of 0.
    var extended: [SFTPExtensionPair]?
}

private enum Flag {
    static let size: UInt32 = 1
    static let owner: UInt32 = 2
    static let permissions: UInt32 = 4
    static let times: UInt32 = 8
    static let extended: UInt32 = 0x8000_0000
    static let known = size | owner | permissions | times | extended
}

extension SFTPPacketReader {
    mutating func attributes() throws -> SFTPAttributes {
        let flags = try uint32()
        // An unknown flag may stand for a field, so what follows could not be read.
        guard flags & ~Flag.known == 0 else {
            throw VFSError.protocolViolation(detail: "unknown flag in SFTP attributes")
        }
        var attributes = SFTPAttributes()
        if flags & Flag.size != 0 { attributes.size = try uint64() }
        if flags & Flag.owner != 0 { attributes.owner = .init(uid: try uint32(), gid: try uint32()) }
        if flags & Flag.permissions != 0 { attributes.permissions = try uint32() }
        if flags & Flag.times != 0 { attributes.times = .init(accessed: try uint32(), modified: try uint32()) }
        if flags & Flag.extended != 0 {
            // The smallest pair is two empty strings.
            let count = try count(ofEntriesOfAtLeast: 8)
            // Not `map`, which reserves room for all of them before the first is read.
            var pairs: [SFTPExtensionPair] = []
            for _ in 0..<count { pairs.append(try pair()) }
            attributes.extended = pairs
        }
        return attributes
    }

    /// The pairs up to the end of the packet.
    mutating func extensions() throws -> [SFTPExtensionPair] {
        var pairs: [SFTPExtensionPair] = []
        while remaining > 0 { pairs.append(try pair()) }
        return pairs
    }

    private mutating func pair() throws -> SFTPExtensionPair {
        SFTPExtensionPair(name: try string(), value: try string())
    }
}

extension SFTPPacketWriter {
    mutating func attributes(_ attributes: SFTPAttributes) {
        var flags: UInt32 = 0
        if attributes.size != nil { flags |= Flag.size }
        if attributes.owner != nil { flags |= Flag.owner }
        if attributes.permissions != nil { flags |= Flag.permissions }
        if attributes.times != nil { flags |= Flag.times }
        if attributes.extended != nil { flags |= Flag.extended }
        uint32(flags)
        if let size = attributes.size { uint64(size) }
        if let owner = attributes.owner {
            uint32(owner.uid)
            uint32(owner.gid)
        }
        if let permissions = attributes.permissions { uint32(permissions) }
        if let times = attributes.times {
            uint32(times.accessed)
            uint32(times.modified)
        }
        if let extended = attributes.extended {
            uint32(UInt32(extended.count))
            extensions(extended)
        }
    }

    mutating func extensions(_ pairs: [SFTPExtensionPair]) {
        for pair in pairs {
            string(pair.name)
            string(pair.value)
        }
    }
}
