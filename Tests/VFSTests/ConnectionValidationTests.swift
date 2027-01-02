import Foundation
import TestSupport
import Testing
import VFS

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_ConnectionValidation {
    /// One value in one field, and whether it may be stored.
    struct Vector: Sendable, CustomTestStringConvertible {
        let field: ConnectionField
        let value: String
        let accepted: Bool
        var proto = ConnectionProtocol.sftp

        var testDescription: String {
            "\(proto) \(field) \(value.debugDescription) \(accepted ? "accepted" : "rejected")"
        }

        var spec: ConnectionSpec {
            var spec = ConnectionSpec(name: "n", protocol: proto, host: "example.com")
            var ssh = SSHOptions()
            var smb = SMBOptions()
            var ftp = FTPOptions()
            switch field {
            case .name: spec.name = value
            case .host: spec.host = value
            case .user: spec.user = value
            case .initialPath: spec.initialPath = value
            case .localFolder: spec.localFolder = value
            case .privateKeyPath: ssh.privateKeyPath = value
            case .agentSocketPath: ssh.agentSocketPath = value
            case .jumpHost: ssh.jumpHost = value
            case .share: smb.share = value
            case .serverTimeZone: ftp.serverTimeZone = value
            case .port, .maxTransferSessions, .options, .authentication: Issue.record("not a text field")
            case .endpoint, .region, .bucket, .url: Issue.record("covered by Unit_VFS_HTTPOptions")
            }
            switch proto {
            case .sftp:
                var options = SFTPOptions()
                options.ssh = ssh
                spec.options = .sftp(options)
            case .scp: spec.options = .scp(ssh)
            case .smb: spec.options = .smb(smb)
            case .ftp: spec.options = .ftp(ftp)
            default: break
            }
            return spec
        }
    }

    /// A field with the values it accepts and those it rejects.
    private static func vectors(
        _ field: ConnectionField, _ proto: ConnectionProtocol = .sftp, accepted: [String], rejected: [String]
    ) -> [Vector] {
        accepted.map { Vector(field: field, value: $0, accepted: true, proto: proto) }
            + rejected.map { Vector(field: field, value: $0, accepted: false, proto: proto) }
    }

    /// testing.md section 15, row Unit_SSH_Arguments: leading '-', spaces, % tokens, single quote, double quote,
    /// newline and ProxyCommand=, for every text field of the row. The accepted paths are legal file names and
    /// harmless as one argument element.
    static let hostile: [Vector] = {
        var all: [Vector] = []
        for proto in [ConnectionProtocol.sftp, .scp] {
            all += vectors(
                .host, proto, accepted: [],
                rejected: [
                    "-oProxyCommand=touch /tmp/x", "-host", "my host", "%h.example.com", "ho'st", "ho\"st", "host\nx",
                    "ProxyCommand=x",
                ])
            all += vectors(
                .user, proto, accepted: [],
                rejected: [
                    "-oProxyCommand=touch /tmp/x", "-user", "my user", "%r", "us'er", "us\"er", "user\nx",
                    "ProxyCommand=x",
                ])
            all += vectors(
                .jumpHost, proto, accepted: [],
                rejected: [
                    "-oProxyCommand=x", "-jump", "my jump", "%h", "ju'mp", "ju\"mp", "jump\nx", "ProxyCommand=x",
                    "-u@jump", "my user@jump", "%r@jump", "u'r@jump", "u\"r@jump", "u\nr@jump", "ProxyCommand=x@jump",
                    "ops@-jump",
                ])
            for field in [ConnectionField.privateKeyPath, .agentSocketPath] {
                all += vectors(
                    field, proto,
                    accepted: [
                        "/k/-key", "/k/my key", "/k/o'key", "/k/ProxyCommand=x", "/k/%d/key", "/k/\"key", "/k/$HOME",
                    ],
                    rejected: [
                        "-oProxyCommand=x", "-key", "/k/${HOME}/key", "~/${HOME}", "/k/key\nx", "ProxyCommand=x",
                    ])
            }
            all += vectors(
                .initialPath, proto,
                accepted: ["/-dir", "/my dir", "/100%h", "/o'dir", "/a\"dir", "/ProxyCommand=x"],
                rejected: ["-oProxyCommand=x", "-dir", "/d/dir\nx", "ProxyCommand=x"])
        }
        // ssh starts the jump hop through the user's shell, with the user names from the generated file.
        let shell = [
            "`id`", "$(id)", "$HOME", "a;b", "a&b", "a|b", "a<b", "a>b", "(a", "a)", "{a", "a}", "#a", "a\\",
        ]
        for proto in [ConnectionProtocol.sftp, .scp] {
            all += vectors(.user, proto, accepted: [], rejected: shell)
            all += vectors(.jumpHost, proto, accepted: [], rejected: shell.map { "\($0)@bastion" })
        }
        return all
    }()

    static let others: [Vector] = {
        var all = vectors(
            .name, accepted: ["Web server", "Ünï 'x' \"y\" 100%", "-x"],
            rejected: ["", "  ", "\u{a0}", "a\nb", "a\u{7f}"])
        all += vectors(
            .host,
            accepted: ["192.0.2.1", "::1", "2001:db8::1", "::ffff:192.0.2.1", "my_alias-1", "web", "a.example.com"],
            rejected: [
                "", "[::1]", "fe80::1%en0", "1:2", "::1\u{0}x", "höst", "a/b", "u@h", "h:22", "-\u{301}h", "a\r\nb",
            ])
        all += vectors(.host, .s3, accepted: [""], rejected: ["-h"])
        all += vectors(.host, .webdav, accepted: [""], rejected: ["-h"])
        all += vectors(.host, .smb, accepted: ["nas.local", "::1"], rejected: ["", "-h", "nas/share", "u@nas"])
        all += vectors(
            .user, .smb, accepted: ["John Smith", "DOMAIN\\John Smith", "me@example.com"],
            rejected: ["", " ", "-a b", " a", "a ", "a\tb", "a\u{2003}b", "a%b"])
        all += vectors(
            .share, .smb, accepted: ["", "cfmtest", "cfm share", "100% Büro", "C$", "..."],
            rejected: ["a/b", "/", ".", "..", "a\nb", "a\u{0}", "\u{7f}"])
        all += vectors(.host, .ftp, accepted: ["h"], rejected: [""])
        all += vectors(
            .serverTimeZone, .ftp, accepted: ["UTC", "Europe/Stockholm", "GMT+0100"],
            rejected: ["", "Mars/Olympus", "UTC "])
        all += vectors(
            .user, accepted: ["deploy", "DOMAIN\\me", "me@example.com"], rejected: ["", "a\u{2003}b", "a\tb"])
        all += vectors(
            .user, .ftp, accepted: ["o'brien", "a\"b", "a=b", "a$b;c", "a\\"],
            rejected: ["-a", "a b", "a%b", "a\nb", ""])
        all += vectors(
            .jumpHost,
            accepted: [
                "", "bastion", "ops@bastion", "bastion:22", "ops@bastion:65535", "[2001:db8::1]", "ops@[::1]:2222",
                "me@example.com@bastion", "a+b_c.d@none-such",
            ],
            rejected: [
                "none", "NONE", "a*@host", "a!@host", "a~b@host", "DOMAIN\\me@host",
                "user:pw@host", "user:pw@host:22", "a,b", "a,b@host", "::1", "2001:db8::1", "[bastion]", "[::1",
                "[::1]22", "[::1]:", "@host", "ops@", "host:", "host:0", "host:65536", "host:+22", "host:ssh",
                "host:22:22", "ssh://host",
            ])
        all += vectors(
            .privateKeyPath, accepted: ["~/.ssh/id_ed25519", "/keys/id"],
            rejected: ["", "id_ed25519", "~other/key", "/k\u{0}"])
        all += vectors(
            .agentSocketPath,
            accepted: ["", "~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock", "/tmp/agent.sock"],
            rejected: ["agent.sock", "~other/agent.sock"])
        all += vectors(
            .initialPath, accepted: ["/", "/srv/www/", "/srv//www"],
            rejected: ["", "srv", "~/www", "/srv/../secret-name", "/srv/./x", "/a\u{0}b"])
        all += vectors(
            .localFolder, accepted: ["~", "~/My Sites", "/Volumes/Data"],
            rejected: ["", "Sites", "~other", "/a\nb"])
        return all
    }()

    @Test("Hostile values of testing.md section 15", arguments: hostile)
    func hostileValue(vector: Vector) {
        check(vector)
    }

    @Test("Other accepted and rejected values", arguments: others)
    func otherValue(vector: Vector) {
        check(vector)
    }

    private func check(_ vector: Vector) {
        guard !vector.accepted else {
            #expect(vector.spec.invalidFields() == [])
            #expect(throws: Never.self) { try vector.spec.validate() }
            return
        }
        #expect(vector.spec.invalidFields() == [vector.field])
        let error = #expect(throws: VFSError.self) { try vector.spec.validate() }
        #expect(error == .nameInvalid(vector.field.rawValue))
        if let error, !vector.value.isEmpty {
            #expect(!String(describing: error).contains(vector.value))
        }
    }

    @Test("Port 0 is rejected, nil and 1 to 65535 are accepted")
    func port() {
        var spec = ConnectionSpec(protocol: .sftp, host: "h")
        #expect(spec.invalidFields() == [])
        for port in [UInt16(1), 22, 65535] {
            spec.port = port
            #expect(spec.invalidFields() == [])
        }
        spec.port = 0
        #expect(throws: VFSError.nameInvalid("port")) { try spec.validate() }
    }

    @Test("1 to 8 transfer sessions", arguments: [(0, false), (1, true), (8, true), (9, false), (-1, false)])
    func sessions(count: Int, accepted: Bool) {
        var spec = ConnectionSpec(protocol: .sftp, host: "h")
        spec.maxTransferSessions = count
        #expect(spec.invalidFields() == (accepted ? [] : [.maxTransferSessions]))
    }

    @Test("SCP has no Ask Each Time")
    func askEachTime() {
        var ssh = SSHOptions()
        ssh.authentication = .askEachTime
        var scp = ConnectionSpec(protocol: .scp, host: "h")
        scp.options = .scp(ssh)
        #expect(throws: VFSError.nameInvalid("authentication")) { try scp.validate() }

        var options = SFTPOptions()
        options.ssh = ssh
        var sftp = ConnectionSpec(protocol: .sftp, host: "h")
        sftp.options = .sftp(options)
        #expect(sftp.invalidFields() == [])
    }

    @Test("Options must fit the protocol", arguments: ConnectionProtocol.allCases, ConnectionProtocol.allCases)
    func optionsFit(proto: ConnectionProtocol, other: ConnectionProtocol) {
        var spec = ConnectionSpec(protocol: proto, host: "h")
        spec.options = .defaults(for: other)
        let fits = ConnectionOptions.defaults(for: proto) == ConnectionOptions.defaults(for: other)
        #expect(spec.invalidFields() == (fits ? [] : [.options]))
    }

    @Test("SSH options on an FTP connection are invalid", arguments: [ConnectionProtocol.ftp, .ftpsImplicit])
    func sshOptionsOnFTP(proto: ConnectionProtocol) {
        var spec = ConnectionSpec(protocol: proto, host: "h")
        spec.options = .sftp(SFTPOptions())
        #expect(spec.invalidFields() == [.options])
        spec.options = .s3(S3Options())
        #expect(spec.invalidFields() == [.options])
    }

    @Test("An FTP connection without a user is valid")
    func ftpWithoutUser() {
        #expect(ConnectionSpec(protocol: .ftp, host: "h").invalidFields() == [])
    }

    @Test("A key without a path is not rejected here")
    func keyWithoutPath() {
        var ssh = SSHOptions()
        ssh.authentication = .key
        var spec = ConnectionSpec(protocol: .scp, host: "h")
        spec.options = .scp(ssh)
        #expect(spec.invalidFields() == [])
    }

    @Test("Several invalid fields are listed in field order and the first one is thrown")
    func severalFields() {
        var spec = ConnectionSpec(name: "", protocol: .sftp, host: "-h")
        spec.localFolder = "x"
        spec.port = 0
        #expect(spec.invalidFields() == [.name, .host, .port, .localFolder])
        #expect(throws: VFSError.nameInvalid("name")) { try spec.validate() }
    }
}
