import ConnectionStore
import Foundation
import TestSupport
import Testing
import VFS

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreExchange {
    static let prod = ConnectionGroup(name: "Prod", sortIndex: 3)

    /// Every non-secret field away from its default.
    static func fullConnection() -> ConnectionSpec {
        var spec = ConnectionSpec(name: "Server", protocol: .sftp, host: "example.com")
        spec.port = 2222
        spec.user = "deploy"
        spec.initialPath = "/var/www"
        spec.reconnectAutomatically = false
        spec.maxTransferSessions = 2
        var options = SFTPOptions()
        options.ssh.authentication = .key
        options.ssh.privateKeyPath = "~/.ssh/id_ed25519"
        options.ssh.useUserConfig = false
        options.ssh.agentSocketPath = "~/agent.sock"
        options.ssh.jumpHost = "me@bastion:2200"
        options.fallBackToSCP = false
        options.fsyncAfterUpload = true
        spec.options = .sftp(options)
        spec.groupID = prod.id
        spec.sortIndex = 7
        spec.isFavourite = true
        spec.localFolder = "~/Sites"
        spec.syncWithICloud = true
        return spec
    }

    static func file(connections: [String], groups: [String] = [], version: Int = 1) -> Data {
        let content = """
            "connections": [\(connections.joined(separator: ","))], "groups": [\(groups.joined(separator: ","))]
            """
        return Data("{\"schemaVersion\": \(version), \"content\": {\(content)}}".utf8)
    }

    /// `ConnectionID` codes its own way, so take it from the encoder.
    static func idJSON() throws -> String {
        String(decoding: try JSONEncoder().encode(ConnectionID()), as: UTF8.self)
    }

    static func record(name: String, protocol: String = "sftp", host: String = "h", extra: String = "") throws
        -> String
    {
        """
        {"id": \(try idJSON()), "name": "\(name)", "protocol": "\(`protocol`)", "host": "\(host)"\(extra)}
        """
    }

    @Test("A bad record is skipped and reported; the others are imported")
    func lenient() throws {
        let data = Self.file(connections: [
            try Self.record(name: "good"),
            try Self.record(name: "gopher", protocol: "gopher"),
            try Self.record(name: "port", extra: ", \"port\": \"22\""),
            "42",
            try Self.record(name: "evil", host: "-oProxyCommand=x"),
        ])
        let imported = try ConnectionImport(exportedData: data)
        #expect(imported.connections.map(\.name) == ["good"])
        #expect(imported.skipped.map(\.index) == [1, 2, 3, 4])
        #expect(imported.skipped.map(\.name) == ["gopher", "port", nil, "evil"])
        #expect(imported.skipped.map(\.reason) == [.unknownProtocol, .malformed, .malformed, .invalid(.host)])
    }

    @Test("Export then import keeps every field but id, sortIndex and syncWithICloud, and the group by name")
    func roundTrip() throws {
        let original = Self.fullConnection()
        let unused = ConnectionGroup(name: "Unused")
        let data = try ConnectionExport.data(connections: [original], groups: [unused, Self.prod])
        #expect(!String(decoding: data, as: UTF8.self).contains("Unused"))

        let imported = try ConnectionImport(exportedData: data)
        #expect(imported.skipped.isEmpty)
        #expect(imported.groups == [Self.prod])
        var contents = LibraryContents()
        contents.add(imported)

        let added = try #require(contents.connections.first)
        let group = try #require(contents.groups.first)
        #expect(group.name == "Prod")
        #expect(group.id != Self.prod.id)
        #expect(group.sortIndex == 0)
        #expect(added.id != original.id)
        #expect(added.sortIndex == 0)
        #expect(!added.syncWithICloud)
        var expected = original.withID(added.id)
        expected.groupID = group.id
        expected.sortIndex = 0
        expected.syncWithICloud = false
        #expect(added == expected)
    }

    @Test("Importing the same file twice adds, with new ids and a suffix, and reuses the group")
    func twice() throws {
        let data = try ConnectionExport.data(connections: [Self.fullConnection()], groups: [Self.prod])
        var contents = LibraryContents()
        contents.add(try ConnectionImport(exportedData: data))
        contents.add(try ConnectionImport(exportedData: data))
        #expect(contents.connections.map(\.name) == ["Server", "Server 2"])
        #expect(Set(contents.connections.map(\.id)).count == 2)
        #expect(contents.connections.map(\.sortIndex) == [0, 1])
        #expect(contents.groups.map(\.name) == ["Prod"])
    }

    @Test("The suffix is the lowest free one, also within one import")
    func suffix() throws {
        var contents = LibraryContents(connections: [ConnectionSpec(name: "a 3", protocol: .sftp, host: "h")])
        contents.add(ConnectionImport(sshAliases: ["a", "a", "a"]))
        #expect(contents.connections.map(\.name) == ["a 3", "a", "a 2", "a 4"])
    }

    @Test("A group only removed connections used is not created")
    func unusedGroup() throws {
        let data = try ConnectionExport.data(connections: [Self.fullConnection()], groups: [Self.prod])
        var imported = try ConnectionImport(exportedData: data)
        imported.connections = []
        var contents = LibraryContents()
        contents.add(imported)
        #expect(contents == LibraryContents())
    }

    @Test("A malformed group is dropped and its connections are ungrouped; unknown keys are ignored")
    func malformedGroup() throws {
        let group = UUID().uuidString
        let data = Self.file(
            connections: [
                try Self.record(
                    name: "a", extra: ", \"groupID\": \"\(group)\", \"password\": \"x\", \"syncWithICloud\": true")
            ],
            groups: ["{\"id\": \"\(group)\", \"name\": 1, \"sortIndex\": 0}", "null"])
        let imported = try ConnectionImport(exportedData: data)
        #expect(imported.groups.isEmpty)
        #expect(imported.connections.map(\.syncWithICloud) == [false])
        var contents = LibraryContents()
        contents.add(imported)
        #expect(contents.groups.isEmpty)
        #expect(contents.connections.map(\.groupID) == [nil])
    }

    @Test("A file over 1 MiB is refused")
    func tooLarge() throws {
        var data = Self.file(connections: [])
        data.append(Data(repeating: UInt8(ascii: " "), count: ConnectionImport.maximumSize - data.count))
        #expect(data.count == 1_048_576)
        #expect(try ConnectionImport(exportedData: data).connections.isEmpty)
        data.append(UInt8(ascii: " "))
        #expect(throws: ConnectionImportError.tooLarge) { try ConnectionImport(exportedData: data) }
    }

    @Test("A newer schema version is refused")
    func newerVersion() {
        let data = Self.file(connections: [], version: 2)
        #expect(throws: ConnectionImportError.newerVersion) { try ConnectionImport(exportedData: data) }
    }

    @Test("A group with an invalid name is dropped and its connections are ungrouped", arguments: ["", " ", "a\\nb"])
    func invalidGroupName(name: String) throws {
        let group = UUID().uuidString
        let data = Self.file(
            connections: [try Self.record(name: "a", extra: ", \"groupID\": \"\(group)\"")],
            groups: ["{\"id\": \"\(group)\", \"name\": \"\(name)\", \"sortIndex\": 0}"])
        let imported = try ConnectionImport(exportedData: data)
        #expect(imported.groups.isEmpty)
        var contents = LibraryContents()
        contents.add(imported)
        #expect(contents.groups.isEmpty)
        #expect(contents.connections.map(\.groupID) == [nil])
    }

    @Test(
        "Data without the envelope or without a list of connections is not an export",
        arguments: [
            "", "[]", "{\"connections\": []}", "not JSON", "{\"schemaVersion\": 1, \"content\": 42}",
            "{\"schemaVersion\": 1, \"content\": []}", "{\"schemaVersion\": 1, \"content\": {\"groups\": []}}",
            "{\"schemaVersion\": 1, \"content\": {\"connections\": 1}}",
        ])
    func notAnExport(text: String) {
        #expect(throws: ConnectionImportError.notAnExport) { try ConnectionImport(exportedData: Data(text.utf8)) }
    }

    @Test("Aliases become SFTP connections with defaults; a bad alias is skipped")
    func aliases() {
        let imported = ConnectionImport(sshAliases: ["web", "-oProxyCommand=x", "db"])
        #expect(imported.connections.map(\.host) == ["web", "db"])
        for connection in imported.connections {
            let expected = ConnectionSpec(id: connection.id, protocol: .sftp, host: connection.host)
            #expect(connection == expected)
            #expect(connection.invalidFields().isEmpty)
        }
        #expect(Set(imported.connections.map(\.id)).count == 2)
        #expect(imported.groups.isEmpty)
        #expect(imported.skipped.map(\.index) == [1])
        #expect(imported.skipped.map(\.name) == ["-oProxyCommand=x"])
        #expect(imported.skipped.map(\.reason) == [.invalid(.host)])
        #expect(ConnectionExport.fileExtension == "cfmconnections")
    }
}
