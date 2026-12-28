import ConnectionStore
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

/// A library on a temporary Store folder whose writes can be made to fail between write and rename.
private struct Folder {
    private final class Hook: Sendable {
        private struct Crash: Error {}
        private let armed = Mutex(false)

        func arm() {
            armed.withLock { $0 = true }
        }

        func run() throws {
            if armed.withLock({ $0 }) {
                throw Crash()
            }
        }
    }

    let url = FileManager.default.temporaryDirectory.appendingPathComponent("cfm-secrets-\(UUID().uuidString)")
    private let hook = Hook()

    func open() throws -> ConnectionLibrary {
        let hook = hook
        return try ConnectionLibrary(directory: url, home: "/Users/test", beforeRename: { try hook.run() })
    }

    func failWrites() {
        hook.arm()
    }

    /// Every file below the folder, hidden ones too.
    func files() throws -> [String: Data] {
        var files: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: url.path) {
            var isDirectory: ObjCBool = false
            let file = url.appendingPathComponent(path)
            _ = FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory)
            if !isDirectory.boolValue {
                files[path] = try Data(contentsOf: file)
            }
        }
        return files
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

private func json(_ value: some Encodable) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
}

private func object(_ value: some Encodable) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
}

/// The dotted paths of every stored property, descending only into types of the module that declares the outermost one.
private func properties(of value: Any, module: Substring? = nil, prefix: String = "") -> [String] {
    let mirror = Mirror(reflecting: value)
    if mirror.displayStyle == .optional {
        return mirror.children.first.map { properties(of: $0.value, module: module, prefix: prefix) } ?? []
    }
    let own = String(reflecting: type(of: value)).prefix { $0 != "." }
    guard own == module ?? own else { return [] }
    return mirror.children.flatMap { child in
        let path = prefix + (child.label ?? "?")
        return [path] + properties(of: child.value, module: own, prefix: path + ".")
    }
}

private func populated(_ protocol: ConnectionProtocol) -> ConnectionSpec {
    var spec = ConnectionSpec(name: "Server", protocol: `protocol`, host: "example.com")
    spec.port = 22
    spec.user = "deploy"
    spec.initialPath = "/var/www"
    spec.groupID = UUID()
    spec.localFolder = "~/Sites"
    var ssh = SSHOptions()
    ssh.privateKeyPath = "~/.ssh/id_ed25519"
    ssh.agentSocketPath = "~/agent.sock"
    ssh.jumpHost = "me@bastion"
    switch `protocol` {
    case .sftp:
        var sftp = SFTPOptions()
        sftp.ssh = ssh
        spec.options = .sftp(sftp)
    case .scp: spec.options = .scp(ssh)
    default: break
    }
    return spec
}

private let recordKeys = [
    "groupID", "host", "id", "initialPath", "isFavourite", "localFolder", "maxTransferSessions", "name", "options",
    "port", "protocol", "reconnectAutomatically", "sortIndex", "syncWithICloud", "user",
]

private let recordProperties = [
    "groupID", "host", "id", "initialPath", "isFavourite", "localFolder", "maxTransferSessions", "name", "options",
    "port", "protocol", "reconnectAutomatically", "sortIndex", "syncWithICloud", "user",
]

private let sshKeys = [
    "ssh.agentSocketPath", "ssh.authentication", "ssh.jumpHost", "ssh.privateKeyPath", "ssh.useUserConfig",
]

private let sshProperties = ["agentSocketPath", "authentication", "jumpHost", "privateKeyPath", "useUserConfig"]

private func secretFields(_ marker: String) -> String {
    ["password", "passphrase", "secretKey", "oneTimeCode", "privateKey"]
        .map { "\"\($0)\": \"\(marker)\"" }
        .joined(separator: ", ")
}

/// The connection editor's draft is a `ConnectionSpec` (ui.md section 7). Its UI model comes later, so it is
/// modelled here as JSON that carries secrets beside the fields of the specification.
private func draft(_ marker: String, extra: String = "") throws -> String {
    """
    {"id": \(try json(ConnectionID())), "name": "draft", "protocol": "sftp", "host": "example.com", \
    \(secretFields(marker)), "options": {"ssh.authentication": "password", \(secretFields(marker))}\(extra)}
    """
}

private func exportFile(_ records: [String]) -> Data {
    Data(
        "{\"schemaVersion\": 1, \"content\": {\"connections\": [\(records.joined(separator: ","))], \"groups\": []}}"
            .utf8)
}

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreSecrets {
    // A new stored field fails one of the next two tests until someone has reviewed that it cannot hold a secret.

    @Test("The encoded keys are exactly the reviewed ones")
    func encodedKeys() throws {
        let sftp = try object(populated(.sftp))
        #expect(sftp.keys.sorted() == recordKeys)
        #expect(
            (sftp["options"] as? [String: Any])?.keys.sorted()
                == ["sftp.fsyncAfterUpload", "ssh.agentSocketPath", "ssh.authentication", "ssh.fallBackToSCP"]
                + ["ssh.jumpHost", "ssh.privateKeyPath", "ssh.useUserConfig"])

        let scp = try object(populated(.scp))
        #expect(scp.keys.sorted() == recordKeys)
        #expect((scp["options"] as? [String: Any])?.keys.sorted() == sshKeys)

        #expect(try object(populated(.ftp)).keys.sorted() == recordKeys.filter { $0 != "options" })

        #expect(try object(ConnectionGroup(name: "Prod")).keys.sorted() == ["id", "name", "sortIndex"])
        let favourite = FavouriteFolder(
            name: "www", location: Location(fileSystem: .local, path: .root), bookmark: Data([1]))
        #expect(try object(favourite).keys.sorted() == ["bookmark", "id", "location", "name", "sortIndex"])
    }

    @Test("The stored properties are exactly the reviewed ones")
    func storedProperties() {
        let sftp =
            ["options.sftp", "options.sftp.fallBackToSCP", "options.sftp.fsyncAfterUpload", "options.sftp.ssh"]
            + sshProperties.map { "options.sftp.ssh.\($0)" }
        #expect(properties(of: populated(.sftp)).sorted() == (recordProperties + sftp).sorted())

        let scp = ["options.scp"] + sshProperties.map { "options.scp.\($0)" }
        #expect(properties(of: populated(.scp)).sorted() == (recordProperties + scp).sorted())

        #expect(properties(of: populated(.ftp)).sorted() == recordProperties)

        #expect(properties(of: ConnectionGroup(name: "Prod")).sorted() == ["id", "name", "sortIndex"])
        let favourite = FavouriteFolder(name: "www", location: Location(fileSystem: .local, path: .root))
        #expect(properties(of: favourite).sorted() == ["bookmark", "id", "location", "name", "sortIndex"])
    }

    // A regression guard: it fails as soon as someone adds a field with one of the names in `secretFields`.
    @Test("A secret in the editor draft or in an imported file reaches no file and no export")
    func plantedMarker() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let marker = "CFM-SECRET-\(UUID().uuidString)"
        let needle = Data(marker.utf8)

        func expectNoMarker() async throws {
            let export = try await library.exportData()
            #expect(export.range(of: needle) == nil)
            for (path, data) in try folder.files() {
                #expect(data.range(of: needle) == nil, "\(path)")
            }
        }

        let spec = try JSONDecoder().decode(ConnectionSpec.self, from: Data(try draft(marker).utf8))
        try await library.save(spec)
        try await library.setCertificatePin(Data(repeating: 7, count: 32), for: spec.id)
        try await library.acknowledgeUnencrypted(spec.id)
        try await library.duplicate(spec.id)
        try await expectNoMarker()

        let imported = try ConnectionImport(exportedData: exportFile([try draft(marker)]))
        #expect(imported.connections.count == 1)
        try await library.add(imported)
        try await expectNoMarker()

        folder.failWrites()
        await #expect(throws: (any Error).self) { try await library.duplicate(spec.id) }
        #expect(try folder.files()[".connections.json.tmp"] != nil)
        try await expectNoMarker()
    }

    @Test("An export holds no pin and no acknowledgement")
    func exportHoldsNoTrust() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let spec = ConnectionSpec(protocol: .ftp, host: "example.com")
        try await library.save(spec)
        let pin = Data((0..<32).map { $0 * 7 })
        try await library.setCertificatePin(pin, for: spec.id)
        try await library.acknowledgeUnencrypted(spec.id)

        let export = String(decoding: try await library.exportData(), as: UTF8.self)
        let hex = pin.map { String(format: "%02x", $0) }.joined()
        #expect(export.contains("example.com"))
        for absent in [pin.base64EncodedString(), hex, hex.uppercased()] + ["certificateSHA256"]
            + ["acknowledgedUnencrypted"]
        {
            #expect(!export.contains(absent), "\(absent)")
        }
    }

    @Test("Host keys, pins and acknowledgements in an imported file are ignored (security.md section 4.6)")
    func importSetsNoTrust() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let trust = """
            "hostKey": "ssh-ed25519 AAAA", "certificateSHA256": "\(Data(repeating: 7, count: 32).base64EncodedString())", \
            "acknowledgedUnencrypted": true
            """
        let record = """
            {"id": \(try json(ConnectionID())), "name": "a", "protocol": "ftp", "host": "h", \(trust)}
            """
        try await library.add(ConnectionImport(exportedData: exportFile([record])))

        let id = try #require(await library.contents.connections.first?.id)
        #expect(await library.certificatePin(for: id) == nil)
        #expect(await library.hasAcknowledgedUnencrypted(id) == false)
        #expect(try folder.files().keys.sorted() == ["connections.json"])
    }

    @Test("A password in the jump host is refused, not written and not quoted by the error")
    func jumpHostPassword() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let marker = "CFM-SECRET-\(UUID().uuidString)"
        var options = SFTPOptions()
        options.ssh.jumpHost = "user:\(marker)@host"
        var spec = ConnectionSpec(protocol: .sftp, host: "example.com")
        spec.options = .sftp(options)

        let error = await #expect(throws: VFSError.self) { try await library.save(spec) }
        #expect(!String(describing: try #require(error)).contains(marker))
        #expect(!FileManager.default.fileExists(atPath: folder.url.path))
    }

    @Test("Sync with iCloud is off by default and set per connection")
    func syncIsOptIn() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()

        let first = ConnectionSpec(name: "first", protocol: .sftp, host: "a")
        let second = ConnectionSpec(name: "second", protocol: .sftp, host: "b")
        #expect(!first.syncWithICloud)
        try await library.save(first)
        try await library.save(second)

        var synced = first
        synced.syncWithICloud = true
        try await library.save(synced)
        try await library.duplicate(first.id)
        try await library.add(ConnectionImport(sshAliases: ["alias"]))
        let file = exportFile([
            """
            {"id": \(try json(ConnectionID())), "name": "file", "protocol": "sftp", "host": "h", "syncWithICloud": true}
            """
        ])
        try await library.add(ConnectionImport(exportedData: file))

        let connections = await library.contents.connections
        #expect(connections.count == 5)
        #expect(connections.filter(\.syncWithICloud).map(\.id) == [first.id])
        // Favourite folders have no switch at all.
        let favourite = FavouriteFolder(name: "www", location: Location(fileSystem: .local, path: .root))
        #expect(!properties(of: favourite).contains { $0.localizedCaseInsensitiveContains("sync") })
    }
}
