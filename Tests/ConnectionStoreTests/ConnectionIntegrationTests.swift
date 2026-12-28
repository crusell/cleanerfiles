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

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreIntegration {
    @Test("An export of everything has the content of connections.json")
    func exportEqualsStore() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try ConnectionLibrary(directory: folder.url)
        let prod = ConnectionGroup(name: "Prod")
        let test = ConnectionGroup(name: "Test")
        try await library.save(prod)
        try await library.save(test)
        for spec in [connection("a", group: prod.id), connection("b", group: test.id), connection("c")] {
            try await library.save(spec)
        }

        let exported = try decodeStoreData(ConnectionsFile.self, from: try await library.exportData())
        let stored = try StoreFile<ConnectionsFile>(url: folder.url.appendingPathComponent("connections.json")).load()
        #expect(exported.connections.count == 3)
        #expect(Set(exported.connections) == Set(stored?.connections ?? []))
        #expect(exported.groups == stored?.groups)

        let first = try #require(exported.connections.first { $0.name == "a" })
        let some = try decodeStoreData(ConnectionsFile.self, from: try await library.exportData(for: [first.id]))
        #expect(some.connections == [first])
        #expect(some.groups.map(\.name) == ["Prod"])
    }

    @Test("An export and import keep the order that the user arranged")
    func exportKeepsOrder() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        let first = ConnectionGroup(name: "first")
        let second = ConnectionGroup(name: "second")
        try await library.save(first)
        try await library.save(second)
        let specs = [
            connection("a", group: first.id), connection("b", group: first.id), connection("c", group: second.id),
            connection("d"), connection("e"),
        ]
        for spec in specs {
            try await library.save(spec)
        }
        try await library.moveConnection(specs[1].id, toGroup: first.id, at: 0)
        try await library.moveConnection(specs[4].id, toGroup: nil, at: 0)
        try await library.moveGroup(second.id, to: 0)

        let other = Folder()
        defer { other.remove() }
        let copy = try other.open()
        try await copy.add(ConnectionImport(exportedData: try await library.exportData()))
        let contents = await copy.contents
        let groups = contents.groups.sorted { $0.sortIndex < $1.sortIndex }
        #expect(groups.map(\.name) == ["second", "first"])
        #expect(contents.connections(in: nil).map(\.name) == ["e", "d"])
        #expect(groups.map { contents.connections(in: $0.id).map(\.name) } == [["c"], ["b", "a"]])
    }

    @Test("An import is validated again when it is added")
    func addValidates() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
        var imported = ConnectionImport(sshAliases: ["good", "other"])
        imported.connections[1].host = "-oProxyCommand=x"

        await #expect(throws: VFSError.nameInvalid("host")) { try await library.add(imported) }
        #expect(await library.contents == LibraryContents())
        #expect(!FileManager.default.fileExists(atPath: folder.url.path))
    }

    @Test("Every change leaves the order without gaps")
    func gapless() async throws {
        let folder = Folder()
        defer { folder.remove() }
        let library = try folder.open()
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
