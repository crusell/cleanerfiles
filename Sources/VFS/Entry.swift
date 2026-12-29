public struct Entry: Equatable, Codable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case file, directory, symlink, other
    }

    public let name: FileName
    public let kind: Kind  // file, directory, symlink, other
    public let size: UInt64?  // nil when unknown (directories, some FTP listings)
    public let modified: Timestamp?  // value + precision (.nanosecond, .second, .minute, .day) + zoneKnown
    public let created: Timestamp?
    public let permissions: POSIXPermissions?  // mode bits, owner and group as names or ids
    public let symlinkTarget: String?
    public let isHidden: Bool
    public let backendSpecific: [String: String]  // e.g. S3 storage class, ETag; display only

    public var id: FileName { name }

    /// In `backendSpecific` of a directory that the system shows as one file.
    public static let packageAttribute = ["isPackage": "1"]
    public var isPackage: Bool { kind == .directory && backendSpecific["isPackage"] == "1" }
    /// Has the user immutable flag. Only the local file system says so.
    public var isLocked: Bool { backendSpecific["isLocked"] == "1" }

    public init(
        name: FileName, kind: Kind, size: UInt64? = nil, modified: Timestamp? = nil, created: Timestamp? = nil,
        permissions: POSIXPermissions? = nil, symlinkTarget: String? = nil, isHidden: Bool,
        backendSpecific: [String: String]
    ) {
        self.name = name
        self.kind = kind
        self.size = size
        self.modified = modified
        self.created = created
        self.permissions = permissions
        self.symlinkTarget = symlinkTarget
        self.isHidden = isHidden
        self.backendSpecific = backendSpecific
    }
}

/// A point in time as precisely as the backend knows it.
public struct Timestamp: Hashable, Codable, Sendable {
    public enum Precision: String, Codable, Sendable {
        case nanosecond, second, minute, day

        /// The step in whole seconds; 1 for nanoseconds.
        package var seconds: Int64 {
            switch self {
            case .nanosecond, .second: 1
            case .minute: 60
            case .day: 86_400
            }
        }
    }

    public let seconds: Int64  // since 1970 UTC
    public let nanoseconds: Int32
    public let precision: Precision
    public let zoneKnown: Bool

    public init(seconds: Int64, nanoseconds: Int32, precision: Precision, zoneKnown: Bool) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
        self.precision = precision
        self.zoneKnown = zoneKnown
    }
}

public struct POSIXPermissions: Hashable, Codable, Sendable {
    public let mode: UInt16
    public let owner: String?  // name or id
    public let group: String?

    public init(mode: UInt16, owner: String? = nil, group: String? = nil) {
        self.mode = mode
        self.owner = owner
        self.group = group
    }
}
