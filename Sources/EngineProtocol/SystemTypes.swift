/// The result, or the progress so far, of `measureTree`.
public struct TreeSize: Codable, Sendable, Equatable {
    public var bytes: UInt64
    public var items: Int
    public var unreadableDirectories: Int

    public init(bytes: UInt64, items: Int, unreadableDirectories: Int) {
        self.bytes = bytes
        self.items = items
        self.unreadableDirectories = unreadableDirectories
    }
}

/// The answer to `probeFullDiskAccess` (local-files.md section 11.2).
public enum FullDiskAccess: String, Codable, Sendable, Equatable {
    case granted, notGranted, unknown
}

/// The answer to `openTerminalInfo`: the engine supplies the `ssh` argument list (ADR 0011).
public struct TerminalInfo: Codable, Sendable, Equatable {
    public var arguments: [String]

    public init(arguments: [String]) {
        self.arguments = arguments
    }
}
