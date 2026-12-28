import ConnectionStore
import Foundation
import TestSupport
import Testing
import VFS

/// The index values of every group, of the groups and of the favourites are 0...n-1.
private func expectGapless(_ library: ConnectionLibrary, sourceLocation: SourceLocation = #_sourceLocation) async {
    let contents = await library.contents
    var lists = [contents.groups.map(\.sortIndex), contents.favourites.map(\.sortIndex)]
    lists += Dictionary(grouping: contents.connections, by: \.groupID).values.map { $0.map(\.sortIndex) }
    for indices in lists {
        #expect(indices.sorted() == Array(indices.indices), sourceLocation: sourceLocation)
    }
}

private func connection(_ name: String, group: UUID? = nil) -> ConnectionSpec {
    var spec = ConnectionSpec(name: name, protocol: .sftp, host: "h")
    spec.groupID = group
    return spec
}

private func temporaryFolder() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("cfm-integration-\(UUID().uuidString)")
}

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreIntegration {
    @Test("An export of everything has the content of connections.json")
    func exportEqualsStore() async throws {
        let url = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: url) }
        let library = try ConnectionLibrary(directory: url)
        let prod = ConnectionGroup(name: "Prod")
        let test = ConnectionGroup(name: "Test")
        try await library.save(prod)
        try await library.save(test)
        for spec in [connection("a", group: prod.id), connection("b", group: test.id), connection("c")] {
            try await library.save(spec)
        }

        let exported = try decodeStoreData(ConnectionsFile.self, from: try await library.exportData())
        let stored = try StoreFile<ConnectionsFile>(url: url.appendingPathComponent("connections.json")).load()
        #expect(exported == stored)
        #expect(exported.connections.count == 3)
        #expect(exported.groups.count == 2)

        let first = try #require(exported.connections.first)
        let some = try decodeStoreData(ConnectionsFile.self, from: try await library.exportData(for: [first.id]))
        #expect(some.connections == [first])
        #expect(some.groups.map(\.name) == ["Prod"])
    }

    @Test("An import is validated again when it is added")
    func addValidates() async throws {
        let url = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: url) }
        let library = try ConnectionLibrary(directory: url)
        var imported = ConnectionImport(sshAliases: ["good", "other"])
        imported.connections[1].host = "-oProxyCommand=x"

        await #expect(throws: VFSError.nameInvalid("host")) { try await library.add(imported) }
        #expect(await library.contents == LibraryContents())
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Every change leaves the order without gaps")
    func gapless() async throws {
        let url = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: url) }
        let library = try ConnectionLibrary(directory: url)
        let prod = ConnectionGroup(name: "Prod")
        let test = ConnectionGroup(name: "Test")
        try await library.save(prod)
        try await library.save(test)
        let specs = [
            connection("a", group: prod.id), connection("b", group: prod.id), connection("c", group: prod.id),
            connection("d", group: test.id), connection("e"),
        ]
        for spec in specs {
            try await library.save(spec)
            await expectGapless(library)
        }
        for name in ["x", "y"] {
            try await library.save(
                FavouriteFolder(name: name, location: Location(fileSystem: .connection(specs[0].id), path: .root)))
        }

        var regrouped = specs[0]
        regrouped.groupID = test.id
        try await library.save(regrouped)
        await expectGapless(library)
        try await library.moveConnection(specs[2].id, toGroup: nil, at: 0)
        await expectGapless(library)
        try await library.duplicate(specs[1].id)
        await expectGapless(library)
        // Also drops the two favourites' connection.
        try await library.deleteConnection(specs[0].id)
        await expectGapless(library)
        try await library.deleteGroup(prod.id)
        await expectGapless(library)
        try await library.add(ConnectionImport(sshAliases: ["f", "g"]))
        await expectGapless(library)
        #expect(await library.contents.connections.count == 7)
    }
}
