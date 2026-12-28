import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// The generated `-F` file. It exists because options on the command line do not reach the `ssh` that a jump host
/// needs. The first value of an option wins, so the forced options come before the user's config.
public struct SSHConfigFile: Sendable {
    public let contents: String

    /// The paths must have passed `SSHValidation.isFilePath`.
    init(knownHostsFile: String, homeDirectory: String, useUserConfig: Bool) {
        // Never `~`: ssh takes it from the password database, not from HOME.
        let userKnownHosts = SSHValidation.optionValue(path: "\(homeDirectory)/.ssh/known_hosts")
        var lines = [
            "ControlMaster no",
            "ControlPath none",
            "ControlPersist no",
            "BatchMode no",
            "ClearAllForwardings yes",
            "PermitLocalCommand no",
            "ForkAfterAuthentication no",
            "LogLevel INFO",
            "ConnectTimeout 20",
            "ServerAliveInterval 30",
            "ServerAliveCountMax 3",
            "UserKnownHostsFile \(SSHValidation.optionValue(path: knownHostsFile)) \(userKnownHosts)",
            "StrictHostKeyChecking ask",
            "FingerprintHash sha256",
            "UpdateHostKeys no",
            "HashKnownHosts no",
            "ForwardAgent no",
            "ForwardX11 no",
        ]
        if useUserConfig {
            lines.append("Include \(SSHValidation.includeValue(path: "\(homeDirectory)/.ssh/config"))")
        }
        lines.append("Include /etc/ssh/ssh_config")
        contents = lines.map { "\($0)\n" }.joined()
    }

    /// Creates or replaces the file with mode 0600. The replacement is one step, because an `ssh` that starts
    /// meanwhile must not read a file without some of the forced options.
    public func write(to path: String) throws {
        let directory = path.lastIndex(of: "/").map { path[...$0] } ?? ""
        var template = Array("\(directory)wXXXXXXXXXX".utf8CString)
        // mkstemp creates the file with mode 0600.
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw Self.error(errno) }
        let temporary = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            defer { close(descriptor) }
            try handle.write(contentsOf: Data(contents.utf8))
        } catch {
            unlink(temporary)
            throw Self.error(EIO)
        }
        guard rename(temporary, path) == 0 else {
            let code = errno
            unlink(temporary)
            throw Self.error(code)
        }
    }

    private static func error(_ code: Int32) -> VFSError {
        .other(domain: "posix", code: Int(code), message: String(cString: strerror(code)))
    }
}
