import ConnectionStore
import Foundation
import TestSupport
import Testing
import VFS

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreContents {
    static func favourite(_ name: String, on fileSystem: FileSystemID, at sortIndex: Int = 0) -> FavouriteFolder {
        FavouriteFolder(name: name, location: Location(fileSystem: fileSystem, path: .root), sortIndex: sortIndex)
    }

    static func archive(in fileSystem: FileSystemID) -> FileSystemID {
        .archive(container: Location(fileSystem: fileSystem, path: .root))
    }

    @Test("Connections of a group are sorted by index, ties by position")
    func order() {
        let group = UUID()
        let contents = LibraryContents(connections: [
            connection("c", group: group, at: 2), connection("a", group: group, at: 1),
            connection("other", at: 0), connection("b", group: group, at: 1),
        ])
        #expect(contents.connections(in: group).map(\.name) == ["a", "b", "c"])
        #expect(contents.connections(in: nil).map(\.name) == ["other"])
        #expect(contents.connections(in: UUID()).isEmpty)
    }

    @Test("Normalising numbers each group on its own and keeps the order")
    func normaliseNumbers() {
        let group = UUID()
        var contents = LibraryContents(
            connections: [
                connection("b", group: group, at: 9), connection("a", group: group, at: 3), connection("other", at: 5),
            ],
            groups: [ConnectionGroup(id: group, name: "g")])
        contents.normalise()
        #expect(contents.connections.map(\.name) == ["b", "a", "other"])
        #expect(contents.connections.map(\.sortIndex) == [1, 0, 0])
    }

    @Test("Connections of an unknown group are appended to the ungrouped ones in their order")
    func normaliseUnknownGroup() {
        let known = UUID()
        let unknown = UUID()
        var contents = LibraryContents(
            connections: [
                connection("lost2", group: unknown, at: 1), connection("lost1", group: unknown, at: 0),
                connection("free", at: .max), connection("kept", group: known, at: 3),
            ],
            groups: [
                ConnectionGroup(name: "second", sortIndex: 8), ConnectionGroup(id: known, name: "first", sortIndex: 2),
            ])
        contents.normalise()
        #expect(contents.connections(in: nil).map(\.name) == ["free", "lost1", "lost2"])
        #expect(contents.connections(in: nil).map(\.sortIndex) == [0, 1, 2])
        #expect(contents.connections(in: known).map(\.sortIndex) == [0])
        #expect(contents.groups.map(\.sortIndex) == [1, 0])
    }

    @Test("Favourites on an unknown connection are dropped, however deeply nested")
    func normaliseFavourites() {
        let known = connection("known")
        let onKnown = FileSystemID.connection(known.id)
        let onUnknown = FileSystemID.connection(UUID())
        var contents = LibraryContents(
            connections: [known],
            favourites: [
                Self.favourite("unknown", on: onUnknown, at: 0),
                Self.favourite("archive on unknown", on: Self.archive(in: onUnknown), at: 1),
                Self.favourite("nested on unknown", on: Self.archive(in: Self.archive(in: onUnknown)), at: 2),
                Self.favourite("nested on known", on: Self.archive(in: Self.archive(in: onKnown)), at: 9),
                Self.favourite("known", on: onKnown, at: 5),
                Self.favourite("local", on: .local, at: 4),
                Self.favourite("local archive", on: Self.archive(in: .local), at: 7),
            ])
        contents.normalise()
        #expect(contents.favourites.map(\.name) == ["nested on known", "known", "local", "local archive"])
        #expect(contents.favourites.map(\.sortIndex) == [3, 1, 0, 2])
    }

    @Test("Normalising twice changes nothing more")
    func normaliseIsIdempotent() {
        let known = UUID()
        var contents = LibraryContents(
            connections: [
                connection("a", group: UUID(), at: 1), connection("b", at: 1), connection("c", at: 1),
                connection("d", group: known, at: -4), connection("e", group: UUID(), at: 0),
            ],
            groups: [ConnectionGroup(id: known, name: "g", sortIndex: 5)],
            favourites: [
                Self.favourite("x", on: .connection(UUID())), Self.favourite("y", on: .local, at: 3),
            ])
        contents.normalise()
        let once = contents
        contents.normalise()
        #expect(contents == once)
    }

    @Test("The file record and a favourite with its bookmark survive coding")
    func coding() throws {
        let file = ConnectionsFile(
            connections: [.populated()], groups: [ConnectionGroup(name: "g", sortIndex: 1)])
        #expect(try JSONDecoder().decode(ConnectionsFile.self, from: JSONEncoder().encode(file)) == file)
        var favourite = Self.favourite("f", on: .local)
        favourite.bookmark = Data([1, 2, 3])
        #expect(try JSONDecoder().decode(FavouriteFolder.self, from: JSONEncoder().encode(favourite)) == favourite)
    }
}
