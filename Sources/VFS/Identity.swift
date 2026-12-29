import Foundation

/// The identifier of a saved or ad-hoc connection.
public typealias ConnectionID = UUID

/// Which file system. Stable across launches for saved connections.
public enum FileSystemID: Hashable, Codable, Sendable {
    case local
    case connection(ConnectionID)  // UUID of a saved or ad-hoc connection
    indirect case archive(container: Location)  // an archive file opened as a folder

    /// The connection that this file system needs. An archive needs the one that its file is on, also when that file is
    /// in another archive.
    public var connectionID: ConnectionID? {
        switch self {
        case .local: nil
        case .connection(let id): id
        case .archive(let container): container.fileSystem.connectionID
        }
    }
}

/// A name as the server gave it. Remote names are bytes, not always valid UTF-8.
/// Names compare and hash by `raw` only.
public struct FileName: Hashable, Codable, Sendable {
    public let raw: Data  // exact bytes to send back to the backend
    public let display: String  // decoded for UI; lossy replacement if undecodable

    /// For a backend that decodes `raw` with an encoding of its own.
    public init(raw: Data, display: String) {
        self.raw = raw
        self.display = display
    }

    /// Decodes `raw` as UTF-8, with U+FFFD for undecodable bytes.
    public init(raw: Data) {
        self.init(raw: raw, display: String(decoding: raw, as: UTF8.self))
    }

    public static func == (lhs: FileName, rhs: FileName) -> Bool {
        lhs.raw == rhs.raw
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(raw)
    }
}

/// Absolute, normalised path inside one file system. "/" is the root.
public struct VFSPath: Hashable, Codable, Sendable {
    public let components: [FileName]

    public static let root = VFSPath()

    private init() {
        components = []
    }

    /// Throws `VFSError.nameInvalid` for a component whose raw bytes are empty, `.` or `..`,
    /// or contain `/` or NUL.
    public init(components: [FileName]) throws {
        for name in components where !name.isPathComponent {
            throw VFSError.nameInvalid(name.display)
        }
        self.components = components
    }

    /// Checks as `init(components:)` does, because paths cross a process boundary.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(components: container.decode([FileName].self, forKey: .components))
    }
}

public struct Location: Hashable, Codable, Sendable {
    public let fileSystem: FileSystemID
    public let path: VFSPath

    public init(fileSystem: FileSystemID, path: VFSPath) {
        self.fileSystem = fileSystem
        self.path = path
    }
}

extension FileName {
    /// Whether a path can hold it: false for raw bytes that are empty, `.` or `..`, or contain `/` or NUL.
    package var isPathComponent: Bool {
        !raw.isEmpty && !raw.elementsEqual(".".utf8) && !raw.elementsEqual("..".utf8)
            && !raw.contains { $0 == UInt8(ascii: "/") || $0 == 0 }
    }
}

extension VFSPath {
    /// Throws `VFSError.nameInvalid` as `init(components:)` does.
    public func appending(_ name: FileName) throws -> VFSPath {
        try VFSPath(components: components + [name])
    }

    /// The name's bytes are its UTF-8.
    public func appending(_ name: String) throws -> VFSPath {
        try appending(FileName(raw: Data(name.utf8)))
    }

    /// `nil` for the root.
    public var parent: VFSPath? {
        // A prefix of valid components is valid, so this cannot fail.
        components.isEmpty ? nil : try? VFSPath(components: components.dropLast())
    }
}
