import Foundation
import VFS

/// The files of one connection in the engine's runtime directory.
public struct SSHRuntimePaths: Sendable, Equatable {
    public let controlPath: String
    public let configFile: String
    /// The known_hosts file of a connection that trusts a key for one time only. Whoever uses it creates and removes it.
    public let scratchKnownHostsFile: String

    /// The first letter of a control socket's name, by which `SSHStaleMasters` knows one.
    static let controlPrefix = "c"
    /// `ssh` appends a suffix while it creates the control socket, and a socket path is limited to 104 bytes.
    private static let longestControlPath = 86

    public init(runtimeDirectory: String, connection: ConnectionID) throws(VFSError) {
        // ssh hands the path of the -F file to a jump host's ssh through a shell command, unquoted.
        guard runtimeDirectory.hasPrefix("/"), runtimeDirectory[...].isWord(allowing: "/._+-") else {
            throw .nameInvalid(runtimeDirectory)
        }
        let name = connection.uuidString.replacing("-", with: "").lowercased().prefix(15)
        let controlPath = "\(runtimeDirectory)/\(Self.controlPrefix)\(name)"
        guard controlPath.utf8.count <= Self.longestControlPath else { throw .nameInvalid(controlPath) }
        self.controlPath = controlPath
        self.configFile = "\(runtimeDirectory)/f\(name)"
        self.scratchKnownHostsFile = "\(runtimeDirectory)/k\(name)"
    }
}
