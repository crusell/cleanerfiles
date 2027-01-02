import Foundation
import TestSupport
import Testing
import VFS

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_ConnectionSpec {
    static func object(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    /// Not the `Any` of `object`: on Linux its Booleans do not equal those of Swift as `AnyHashable`.
    private enum Value: Decodable, Equatable {
        case flag(Bool)
        case text(String)

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let flag = try? container.decode(Bool.self) {
                self = .flag(flag)
            } else {
                self = .text(try container.decode(String.self))
            }
        }
    }

    static func decode(_ json: String) throws -> ConnectionSpec {
        try JSONDecoder().decode(ConnectionSpec.self, from: Data(json.utf8))
    }

    static func minimal(_ protocolName: String = "sftp", extra: String = "") -> String {
        """
        {"id":"6F1B1B0E-3A55-4D0E-9E0B-0B7C5B1E2A11","name":"n","protocol":"\(protocolName)","host":"h"\(extra)}
        """
    }

    @Test("Defaults equal the tables of protocols.md sections 2.1, 3.7 and 4.7")
    func defaults() {
        let spec = ConnectionSpec(protocol: .sftp, host: "example.com")
        #expect(spec.name == "example.com")
        #expect(spec.port == nil)
        #expect(spec.user == nil)
        #expect(spec.initialPath == nil)
        #expect(spec.reconnectAutomatically == true)
        #expect(spec.maxTransferSessions == 4)
        #expect(spec.groupID == nil)
        #expect(spec.sortIndex == 0)
        #expect(spec.isFavourite == false)
        #expect(spec.localFolder == nil)
        #expect(spec.syncWithICloud == false)

        let ssh = SSHOptions()
        #expect(ssh.authentication == .agent)
        #expect(ssh.privateKeyPath == nil)
        #expect(ssh.useUserConfig == true)
        #expect(ssh.agentSocketPath == "")
        #expect(ssh.jumpHost == "")
        let sftp = SFTPOptions()
        #expect(sftp.ssh == ssh)
        #expect(sftp.fallBackToSCP == true)
        #expect(sftp.fsyncAfterUpload == false)

        #expect(spec.options == .sftp(sftp))
        #expect(ConnectionSpec(protocol: .scp, host: "h").options == .scp(ssh))
        let smb = ConnectionSpec(protocol: .smb, host: "h")
        #expect(smb.options == .smb(SMBOptions()))
        #expect(SMBOptions().share == "")
        #expect(smb.port == nil)
        #expect(ConnectionProtocol.allCases.filter(\.isMountedBySystem) == [.smb])
        for ftp in [ConnectionProtocol.ftp, .ftpsExplicit, .ftpsImplicit] {
            #expect(ConnectionSpec(protocol: ftp, host: "h").options == .ftp(FTPOptions()))
        }
        #expect(ConnectionSpec(protocol: .s3, host: "h").options == .s3(S3Options()))
        #expect(ConnectionSpec(protocol: .webdav, host: "h").options == .webdav(WebDAVOptions()))
    }

    @Test("The FTP options have the names and defaults of protocols.md section 6.9")
    func ftpDefaults() throws {
        let options = try JSONDecoder().decode([String: Value].self, from: JSONEncoder().encode(FTPOptions()))
        #expect(
            options == [
                "ftp.anonymous": .flag(false), "ftp.mode": .text("passive"), "ftp.encoding": .text("utf8"),
                "ftp.serverTimeZone": .text("UTC"), "ftp.listCommand": .text("automatic"),
                "ftp.keepAliveDuringTransfers": .flag(true),
            ])
        #expect(
            FTPOptions.Encoding.allCases.map(\.rawValue) == [
                "utf8", "windows1252", "iso8859_1", "cp437", "windows1251", "shiftJIS", "gbk", "big5", "eucKR",
            ])
        #expect(FTPOptions.Mode.allCases.map(\.rawValue) == ["passive", "active"])
        #expect(FTPOptions.ListCommand.allCases.map(\.rawValue) == ["automatic", "listAll", "list"])
    }

    @Test("Every FTP option survives coding", arguments: [ConnectionProtocol.ftp, .ftpsExplicit, .ftpsImplicit])
    func ftpRoundTrip(proto: ConnectionProtocol) throws {
        var options = FTPOptions()
        options.anonymous = true
        options.mode = .active
        options.encoding = .latin1
        options.serverTimeZone = "Europe/Stockholm"
        options.listCommand = .listAll
        options.keepAliveDuringTransfers = false
        var spec = ConnectionSpec(protocol: proto, host: "h")
        spec.options = .ftp(options)
        #expect(try JSONDecoder().decode(ConnectionSpec.self, from: JSONEncoder().encode(spec)) == spec)
    }

    @Test("An FTP record without options takes the defaults", arguments: ["ftp", "ftpsExplicit", "ftpsImplicit"])
    func ftpWithoutOptions(name: String) throws {
        #expect(try Self.decode(Self.minimal(name)).options == .ftp(FTPOptions()))
        let partial = try Self.decode(Self.minimal(name, extra: #","options":{"ftp.mode":"active"}"#))
        var options = FTPOptions()
        options.mode = .active
        #expect(partial.options == .ftp(options))
    }

    @Test(
        "Of the protocols only plain FTP is unencrypted by itself, and an anonymous login sends no password",
        arguments: ConnectionProtocol.allCases)
    func unencrypted(proto: ConnectionProtocol) {
        var spec = ConnectionSpec(protocol: proto, host: "h")
        #expect(spec.isUnencrypted == (proto == .ftp))
        #expect(spec.sendsPasswordUnencrypted == (proto == .ftp))
        var options = FTPOptions()
        options.anonymous = true
        spec.options = .ftp(options)
        #expect(spec.isUnencrypted == (proto == .ftp))
        #expect(!spec.sendsPasswordUnencrypted)
    }

    @Test("The default ports")
    func defaultPorts() {
        #expect(ConnectionProtocol.allCases.map(\.defaultPort) == [22, 22, 21, 21, 990, nil, nil, 445])
    }

    @Test("A planted secret under an unknown key is ignored and never written back")
    func unknownKeys() throws {
        let extra = #","password":"MARKER","options":{"ssh.passphrase":"MARKER","ssh.jumpHost":"j"}"#
        let spec = try Self.decode(Self.minimal(extra: extra))
        guard case .sftp(let options) = spec.options else {
            Issue.record("wrong options")
            return
        }
        #expect(options.ssh.jumpHost == "j")
        #expect(!String(decoding: try JSONEncoder().encode(spec), as: UTF8.self).contains("MARKER"))
    }

    @Test("Every field survives coding")
    func roundTrip() throws {
        var scp = ConnectionSpec(protocol: .scp, host: "old")
        var ssh = SSHOptions()
        ssh.authentication = .password
        scp.options = .scp(ssh)
        var smb = ConnectionSpec(protocol: .smb, host: "nas")
        var share = SMBOptions()
        share.share = "My Files 100%"
        smb.options = .smb(share)
        #expect((try Self.object(smb)["options"] as? [String: String]) == ["smb.share": "My Files 100%"])
        for spec in [ConnectionSpec.populated(), scp, smb, ConnectionSpec(protocol: .webdav, host: "")] {
            #expect(try JSONDecoder().decode(ConnectionSpec.self, from: JSONEncoder().encode(spec)) == spec)
        }
    }

    @Test("nil values are omitted")
    func omitsNil() throws {
        let record = try Self.object(ConnectionSpec(protocol: .sftp, host: "h"))
        for key in ["port", "user", "initialPath", "groupID", "localFolder"] {
            #expect(record[key] == nil)
        }
        #expect((record["options"] as? [String: Any])?["ssh.privateKeyPath"] == nil)
    }

    @Test("Missing optional keys take their defaults", arguments: ConnectionProtocol.allCases)
    func missingKeys(proto: ConnectionProtocol) throws {
        let id = try #require(UUID(uuidString: "6F1B1B0E-3A55-4D0E-9E0B-0B7C5B1E2A11"))
        let expected = ConnectionSpec(id: id, name: "n", protocol: proto, host: "h")
        #expect(try Self.decode(Self.minimal(proto.rawValue)) == expected)
        #expect(try Self.decode(Self.minimal(proto.rawValue, extra: #","options":{}"#)) == expected)
    }

    @Test("Required keys", arguments: ["id", "name", "protocol", "host"])
    func requiredKeys(key: String) throws {
        var record = try Self.object(ConnectionSpec.populated())
        record[key] = nil
        let data = try JSONSerialization.data(withJSONObject: record)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ConnectionSpec.self, from: data) }
    }

    @Test(
        "A wrong type, an unknown enum value or an impossible port throws",
        arguments: [
            minimal("gopher"),
            minimal(extra: #","port":"22""#),
            minimal(extra: #","port":"-oProxyCommand=x""#),
            minimal(extra: #","port":-1"#),
            minimal(extra: #","port":65536"#),
            minimal(extra: #","isFavourite":"yes""#),
            minimal(extra: #","options":[]"#),
            minimal(extra: #","options":{"ssh.useUserConfig":"yes"}"#),
            minimal(extra: #","options":{"ssh.authentication":"magic"}"#),
        ])
    func malformed(json: String) {
        #expect(throws: DecodingError.self) { try Self.decode(json) }
    }

    @Test("withID changes the identity only")
    func withID() throws {
        let group = UUID()
        let copyID = UUID()
        let copy = ConnectionSpec.populated(groupID: group).withID(copyID)
        #expect(copy == ConnectionSpec.populated(id: copyID, groupID: group))
    }

    @Test(
        "Paths inside the home folder take the ~ form",
        arguments: [
            ("/Users/a/Sites", "~/Sites"), ("/Users/a", "~"), ("/Users/ab/Sites", "/Users/ab/Sites"),
            ("/Volumes/x", "/Volumes/x"), ("~/Sites", "~/Sites"),
        ])
    func homeForm(path: String, expected: String) {
        var options = SFTPOptions()
        options.ssh.privateKeyPath = path
        options.ssh.agentSocketPath = path
        var spec = ConnectionSpec(protocol: .sftp, host: "h")
        spec.localFolder = path
        spec.options = .sftp(options)

        options.ssh.privateKeyPath = expected
        options.ssh.agentSocketPath = expected
        var result = spec
        result.localFolder = expected
        result.options = .sftp(options)
        #expect(spec.abbreviatingHome("/Users/a") == result)
        #expect(spec.abbreviatingHome("/Users/a/") == result)

        spec.options = .scp(options.ssh)
        result.options = .scp(options.ssh)
        #expect(spec.abbreviatingHome("/Users/a") == result)
        #expect(spec.abbreviatingHome("/") == spec)
    }

    @Test("Unset paths stay unset in the ~ form")
    func homeFormUnset() {
        let spec = ConnectionSpec(protocol: .sftp, host: "h")
        #expect(spec.abbreviatingHome("/Users/a") == spec)
    }
}
