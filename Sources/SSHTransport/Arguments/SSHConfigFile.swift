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
    static let systemKnownHostsFile = "/etc/ssh/ssh_known_hosts"

    static func userKnownHostsFile(in homeDirectory: String) -> String { "\(homeDirectory)/.ssh/known_hosts" }

    public let contents: String

    /// The paths must have passed `String.isAbsoluteSSHPath`. With a scratch file, `ssh` adds a new key to it and not
    /// to `knownHostsFile`. `keepAliveInterval` is in whole seconds.
    init(
        knownHostsFile: String, scratchKnownHostsFile: String?, homeDirectory: String, useUserConfig: Bool,
        keepAliveInterval: Duration
    ) {
        // Never `~`: ssh takes it from the password database, not from HOME.
        let knownHosts = [scratchKnownHostsFile, knownHostsFile, Self.userKnownHostsFile(in: homeDirectory)]
            .compactMap { $0.map(SSHQuoting.optionValue) }.joined(separator: " ")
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
            // A question that comes again tells the app that the answer before it was wrong.
            "NumberOfPasswordPrompts 3",
            "ServerAliveInterval \(keepAliveInterval.components.seconds)",
            "ServerAliveCountMax 3",
            "UserKnownHostsFile \(knownHosts)",
            "StrictHostKeyChecking ask",
            "FingerprintHash sha256",
            "UpdateHostKeys no",
            "HashKnownHosts no",
            "ForwardAgent no",
            "ForwardX11 no",
            // With any of these a user's config can make ssh trust a key that the app has never shown: from another
            // file, from a command, from DNS, or without any check.
            "GlobalKnownHostsFile \(Self.systemKnownHostsFile)",
            "KnownHostsCommand none",
            "VerifyHostKeyDNS no",
            "NoHostAuthenticationForLocalhost no",
            // With `yes`, ssh also saves the key for the address of the host, which the app has not shown.
            "CheckHostIP no",
        ]
        // Only Apple's ssh knows this option, and an ssh that does not know one refuses the whole file. Not
        // `IgnoreUnknown`: its first value wins, so it would switch off the user's own.
        #if os(macOS)
            lines.append("NoHostAuthenticationForProxyCommand no")
        #endif
        if useUserConfig {
            lines.append("Include \(SSHQuoting.includeValue(path: "\(homeDirectory)/.ssh/config"))")
        }
        lines.append("Include /etc/ssh/ssh_config")
        contents = lines.map { "\($0)\n" }.joined()
    }

    /// Creates or replaces the file with mode 0600. The replacement is one step, because an `ssh` that starts
    /// meanwhile must not read a file without some of the forced options.
    public func write(to path: String) throws(VFSError) {
        let directory = path.lastIndex(of: "/").map { path[...$0] } ?? ""
        var template = Array("\(directory)wXXXXXXXXXX".utf8CString)
        // mkstemp creates the file with mode 0600.
        let descriptor = mkstemp(&template)
        guard descriptor >= 0 else { throw VFSError.posix(errno) }
        let temporary = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            defer { close(descriptor) }
            try handle.write(contentsOf: Data(contents.utf8))
        } catch {
            unlink(temporary)
            throw VFSError.posix(EIO)
        }
        guard rename(temporary, path) == 0 else {
            let code = errno
            unlink(temporary)
            throw VFSError.posix(code)
        }
    }
}
