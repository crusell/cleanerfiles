import Foundation

public enum ConnectionField: String, CaseIterable, Sendable {
    case name, host, port, user, initialPath, maxTransferSessions, options, localFolder
    case authentication, privateKeyPath, agentSocketPath, jumpHost, share
    case serverTimeZone
    case endpoint, region, bucket, url
}

extension ConnectionSpec {
    /// Every field whose value may not be stored or reach a backend (security.md section 4.5), in enum order.
    public func invalidFields() -> [ConnectionField] {
        ConnectionField.allCases.filter { !isValid($0) }
    }

    /// Throws `VFSError.nameInvalid` for the first invalid field. It carries the name of the field, never the
    /// value, which may be a pasted secret.
    public func validate() throws(VFSError) {
        if let field = invalidFields().first {
            throw VFSError.nameInvalid(field.rawValue)
        }
    }

    private func isValid(_ field: ConnectionField) -> Bool {
        switch field {
        case .name:
            name.isDisplayName
        case .host:
            // S3 and WebDAV carry a URL instead.
            host.isEmpty ? `protocol` == .s3 || `protocol` == .webdav : host.isHostName || host.isIPv6Literal
        case .port:
            port != 0
        case .user:
            user.map { user in
                // Names of Windows accounts can have spaces inside.
                let user =
                    `protocol` == .smb && user.first != " " && user.last != " " ? user.filter { $0 != " " } : user
                return user.isUser(ssh: `protocol`.runsOverSSH)
            } ?? true
        case .initialPath:
            initialPath.map(\.isRemotePath) ?? true
        case .maxTransferSessions:
            Self.transferSessionRange.contains(maxTransferSessions)
        case .options:
            switch (`protocol`, options) {
            case (.sftp, .sftp), (.scp, .scp), (.smb, .smb): true
            case (.ftp, .ftp), (.ftpsExplicit, .ftp), (.ftpsImplicit, .ftp): true
            case (.s3, .s3), (.webdav, .webdav): true
            default: false
            }
        case .localFolder:
            localFolder.map { $0 == "~" || $0.isAbsoluteOrHomePath } ?? true
        case .authentication:
            options.ssh.map { `protocol`.allows($0.authentication) } ?? true
        case .privateKeyPath:
            options.ssh?.privateKeyPath.map(\.isSSHFilePath) ?? true
        case .agentSocketPath:
            options.ssh.map { $0.agentSocketPath.isEmpty || $0.agentSocketPath.isSSHFilePath } ?? true
        case .jumpHost:
            options.ssh.map { $0.jumpHost.isEmpty || $0.jumpHost.isJumpHost } ?? true
        case .share:
            if case .smb(let smb) = options { smb.share.isEmpty || smb.share.isShareName } else { true }
        case .serverTimeZone:
            options.ftp.map { TimeZone(identifier: $0.serverTimeZone) != nil } ?? true
        case .endpoint:
            // Empty until entered, which the editor asks for. The path of an endpoint would be taken for the bucket.
            options.s3.map { $0.effectiveEndpoint.isEmpty || $0.effectiveEndpoint.isHTTPAddress(allowsPath: false) }
                ?? true
        case .region:
            // Empty until entered where the provider has no default (Backblaze B2).
            options.s3.map { $0.region.utf8.allSatisfy(\.isRegionByte) } ?? true
        case .bucket:
            options.s3.map { !$0.bucket.contains("/") && !$0.bucket.hasControlCharacter } ?? true
        case .url:
            options.webdav.map { $0.url.isEmpty || $0.url.isHTTPAddress(allowsPath: true) } ?? true
        }
    }
}

extension UInt8 {
    /// Lower-case letters, digits and hyphens, as in the names of AWS regions.
    fileprivate var isRegionByte: Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(self) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(self)
            || self == UInt8(ascii: "-")
    }
}

/// The checks look at Unicode scalars or bytes, never at `Character`: a combining mark after a "-" would hide it.
extension String {
    /// An `http` or `https` URL with a host, and without a user, a query or a fragment.
    fileprivate func isHTTPAddress(allowsPath: Bool) -> Bool {
        guard !hasControlCharacter, let parts = URLComponents(string: self), let scheme = parts.scheme?.lowercased(),
            ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty, parts.user == nil,
            parts.password == nil, parts.query == nil, parts.fragment == nil
        else { return false }
        return allowsPath || ["", "/"].contains(parts.path)
    }

    fileprivate var hasControlCharacter: Bool {
        unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// The rule for the name of a connection or a group.
    package var isDisplayName: Bool {
        !unicodeScalars.allSatisfy(\.properties.isWhitespace) && !hasControlCharacter
    }

    private func contains(anyOf scalars: String.UnicodeScalarView) -> Bool {
        unicodeScalars.contains(where: scalars.contains)
    }

    /// A DNS name, an IPv4 literal or an alias of `~/.ssh/config`.
    fileprivate var isHostName: Bool {
        self[...].isWord(allowing: "._-")
    }

    /// Without brackets. A zone ("%en0") is not accepted, whatever the system's `inet_pton` thinks of it.
    fileprivate var isIPv6Literal: Bool {
        var address = in6_addr()
        return !contains(anyOf: "%\0".unicodeScalars) && inet_pton(AF_INET6, self, &address) == 1
    }

    /// ssh starts the jump hop through the user's shell and does not check a user name from the generated
    /// configuration file, so shell characters are refused here.
    fileprivate func isUser(ssh: Bool) -> Bool {
        !isEmpty && utf8.first != UInt8(ascii: "-") && !hasControlCharacter
            && !unicodeScalars.contains(where: \.properties.isWhitespace)
            && !contains(anyOf: (ssh ? "%'\"=`$;&|<>(){}#" : "%").unicodeScalars)
            && !(ssh && utf8.last == UInt8(ascii: "\\"))
    }

    /// `[user@]host[:port]`, one hop. ssh, too, splits at the last "@". The user is an allow-list because ssh puts
    /// it into a shell command.
    fileprivate var isJumpHost: Bool {
        // To ssh, `-J none` means no jump host at all.
        guard lowercased() != "none" else { return false }
        var address = self[...]
        if let at = utf8.lastIndex(of: UInt8(ascii: "@")) {
            guard self[..<at].isWord(allowing: "._+@-") else { return false }
            address = self[utf8.index(after: at)...]
        }
        let port: Substring.UTF8View
        if address.utf8.first == UInt8(ascii: "[") {
            guard let end = address.utf8.firstIndex(of: UInt8(ascii: "]")),
                String(address[address.utf8.index(after: address.startIndex)..<end]).isIPv6Literal
            else { return false }
            port = address.utf8[address.utf8.index(after: end)...]
        } else {
            let end = address.utf8.firstIndex(of: UInt8(ascii: ":")) ?? address.endIndex
            guard String(address[..<end]).isHostName else { return false }
            port = address.utf8[end...]
        }
        guard let colon = port.first else { return true }
        let digits = port.dropFirst()
        return colon == UInt8(ascii: ":")
            && digits.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
            && UInt16(Substring(digits)).map { $0 > 0 } ?? false
    }

    fileprivate var isAbsoluteOrHomePath: Bool {
        (utf8.starts(with: "/".utf8) || utf8.starts(with: "~/".utf8)) && !hasControlCharacter
    }

    /// A path in `~` form or an absolute one. `SSHTransport` escapes what ssh expands or unquotes in it.
    fileprivate var isSSHFilePath: Bool {
        utf8.starts(with: "~/".utf8) ? String(dropFirst()).isAbsoluteSSHPath : isAbsoluteSSHPath
    }

    /// Absolute, on one line, and without `${`, which ssh replaces with an environment variable and cannot escape.
    package var isAbsoluteSSHPath: Bool {
        utf8.first == UInt8(ascii: "/") && !hasControlCharacter
            && !zip(utf8, utf8.dropFirst()).contains { $0 == UInt8(ascii: "$") && $1 == UInt8(ascii: "{") }
    }

    /// One component of the path in an `smb://` address.
    fileprivate var isShareName: Bool {
        !utf8.contains(UInt8(ascii: "/")) && !hasControlCharacter && self != "." && self != ".."
    }

    /// Never an ssh option, so spaces, quotes and "%" are accepted.
    fileprivate var isRemotePath: Bool {
        let components = utf8.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) }
        // The error of VFSPath carries the value and must not escape.
        return utf8.first == UInt8(ascii: "/") && !hasControlCharacter && (try? VFSPath(components: components)) != nil
    }
}

extension Substring {
    /// ASCII letters, digits and the `allowing` scalars; not empty, and not something ssh takes for an option.
    package func isWord(allowing others: String) -> Bool {
        !isEmpty && utf8.first != UInt8(ascii: "-")
            && unicodeScalars.allSatisfy { scalar in
                switch scalar {
                case "a"..."z", "A"..."Z", "0"..."9": true
                default: others.unicodeScalars.contains(scalar)
                }
            }
    }
}
