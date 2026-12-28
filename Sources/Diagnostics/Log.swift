/// The logging facade. Every module logs through it, never through `os.Logger` or `print`.
///
/// The unified log takes at most three host, user and path values per line; further ones show as `<redacted>`.
public struct Log: Sendable {
    /// One per module of architecture.md section 3. The raw value is the module name.
    public enum Category: String, Codable, Sendable {
        case vfs = "VFS"
        case diagnostics = "Diagnostics"
        case localFS = "LocalFS"
        case sshTransport = "SSHTransport"
        case sftpBackend = "SFTPBackend"
        case scpBackend = "SCPBackend"
        case ftpBackend = "FTPBackend"
        case httpTransport = "HTTPTransport"
        case s3Backend = "S3Backend"
        case webDAVBackend = "WebDAVBackend"
        case archiveBackend = "ArchiveBackend"
        case transferEngine = "TransferEngine"
        case syncEngine = "SyncEngine"
        case engineProtocol = "EngineProtocol"
        case engineService = "EngineService"
        case engineClient = "EngineClient"
        case connectionStore = "ConnectionStore"
        case credentials = "Credentials"
        case appCore = "AppCore"
        case paneUI = "PaneUI"
        case terminalUI = "TerminalUI"
        case appUI = "AppUI"
        case testSupport = "TestSupport"
    }

    public enum Level: String, Codable, Sendable {
        case debug, info, warning, error
    }

    package struct Line: Sendable {
        package let level: Level
        package let category: Category
        /// The values are already escaped.
        package let segments: [LogMessage.Segment]
    }

    private let category: Category
    private let sink: @Sendable (Line) -> Void

    public init(_ category: Category) {
        self.init(category, sink: Log.platformSink(for: category))
    }

    package init(_ category: Category, sink: @escaping @Sendable (Line) -> Void) {
        self.category = category
        self.sink = sink
    }

    public func debug(_ message: LogMessage) { log(.debug, message) }
    public func info(_ message: LogMessage) { log(.info, message) }
    public func warning(_ message: LogMessage) { log(.warning, message) }
    public func error(_ message: LogMessage) { log(.error, message) }

    private func log(_ level: Level, _ message: LogMessage) {
        let segments = message.segments.map { segment in
            switch segment {
            case .literal: segment
            case .value(let value): LogMessage.Segment.value(value.cleaned)
            }
        }
        sink(Line(level: level, category: category, segments: segments))
    }
}
