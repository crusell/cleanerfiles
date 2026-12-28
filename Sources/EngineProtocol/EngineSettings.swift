/// The application-wide settings that the engine applies. The app owns them, sends them with `hello` and sends all
/// of them again with `updateSettings` when one changes.
public struct EngineSettings: Codable, Sendable, Equatable {
    public enum CompletedTransfers: String, Codable, Sendable {
        case keep, removeOnQuit, removeAfterOneHour
    }

    // transfers.md sections 4.1, 4.4, 14.2, 14.3 and 15
    public var runningItems = 4
    public var speedLimit: UInt64?  // bytes per second
    public var resumesInterruptedTransfers = true
    public var completedTransfers = CompletedTransfers.keep
    public var cacheSizeLimit: UInt64 = 2 << 30
    /// The preview and edit cache is always quarantined (security.md section 15).
    public var quarantinesDownloads = true

    // protocols.md section 2.1
    public var keepAliveSeconds = 30
    public var reconnectAttempts = 6
    public var idleDisconnectSeconds: Int? = 1800  // nil means never

    public init() {}
}
