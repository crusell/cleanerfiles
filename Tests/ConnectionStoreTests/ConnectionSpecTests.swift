import ConnectionStore
import Foundation
import Testing

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreSpec {
    /// Every field away from its default.
    static func populated(id: UUID = UUID(), groupID: UUID = UUID()) -> ConnectionSpec {
        var options = SFTPOptions()
        options.ssh.authentication = .key
        options.ssh.privateKeyPath = "~/.ssh/id_ed25519"
        options.ssh.useUserConfig = false
        options.ssh.agentSocketPath = "~/agent.sock"
        options.ssh.jumpHost = "ops@bastion:2222"
        options.fallBackToSCP = false
        options.fsyncAfterUpload = true
        var spec = ConnectionSpec(id: id, name: "Web", protocol: .sftp, host: "web.example.com")
        spec.port = 2201
        spec.user = "deploy"
        spec.initialPath = "/srv/www"
        spec.reconnectAutomatically = false
        spec.maxTransferSessions = 2
        spec.options = .sftp(options)
        spec.groupID = groupID
        spec.sortIndex = 7
        spec.isFavourite = true
        spec.localFolder = "~/Sites"
        spec.syncWithICloud = true
        return spec
    }

    static func object(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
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
        for other in [ConnectionProtocol.ftp, .ftpsExplicit, .ftpsImplicit, .s3, .webdav] {
            #expect(ConnectionSpec(protocol: other, host: "h").options == .none)
        }
    }

    @Test("A populated record has exactly the documented keys, none of which can hold a secret")
    func documentedKeys() throws {
        let record = try Self.object(Self.populated())
        #expect(
            Set(record.keys) == [
                "id", "name", "protocol", "host", "port", "user", "initialPath", "reconnectAutomatically",
                "maxTransferSessions", "options", "groupID", "sortIndex", "isFavourite", "localFolder",
                "syncWithICloud",
            ])
        let options = try #require(record["options"] as? [String: Any])
        #expect(
            Set(options.keys) == [
                "ssh.authentication", "ssh.privateKeyPath", "ssh.useUserConfig", "ssh.agentSocketPath", "ssh.jumpHost",
                "ssh.fallBackToSCP", "sftp.fsyncAfterUpload",
            ])
    }

    @Test("The stored properties are the encoded ones, so no unlisted field exists")
    func storedProperties() throws {
        let spec = Self.populated()
        #expect(Set(Mirror(reflecting: spec).children.compactMap(\.label)) == Set(try Self.object(spec).keys))
        #expect(
            Mirror(reflecting: SSHOptions()).children.compactMap(\.label) == [
                "authentication", "privateKeyPath", "useUserConfig", "agentSocketPath", "jumpHost",
            ])
        #expect(
            Mirror(reflecting: SFTPOptions()).children.compactMap(\.label) == [
                "ssh", "fallBackToSCP", "fsyncAfterUpload",
            ])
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
        for spec in [Self.populated(), scp, ConnectionSpec(protocol: .webdav, host: "")] {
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
        var record = try Self.object(Self.populated())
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
        let copy = Self.populated(groupID: group).withID(copyID)
        #expect(copy == Self.populated(id: copyID, groupID: group))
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
