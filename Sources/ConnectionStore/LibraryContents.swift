import Foundation
import VFS

/// A user-defined group in the Connections window.
public struct ConnectionGroup: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var sortIndex: Int

    public init(id: UUID = UUID(), name: String, sortIndex: Int = 0) {
        self.id = id
        self.name = name
        self.sortIndex = sortIndex
    }
}

/// A favourite folder of the sidebar. A favourite server is `ConnectionSpec.isFavourite`, not a record here.
public struct FavouriteFolder: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var location: Location
    /// Plain bookmark data, only for a local folder; made and resolved by AppCore.
    public var bookmark: Data?
    public var sortIndex: Int

    public init(id: UUID = UUID(), name: String, location: Location, bookmark: Data? = nil, sortIndex: Int = 0) {
        self.id = id
        self.name = name
        self.location = location
        self.bookmark = bookmark
        self.sortIndex = sortIndex
    }
}

/// The content of connections.json and of an export file.
package struct ConnectionsFile: Codable, Equatable, Sendable {
    package var connections: [ConnectionSpec]
    package var groups: [ConnectionGroup]

    package init(connections: [ConnectionSpec], groups: [ConnectionGroup]) {
        self.connections = connections
        self.groups = groups
    }
}

public struct LibraryContents: Equatable, Sendable {
    public var connections: [ConnectionSpec]
    public var groups: [ConnectionGroup]
    public var favourites: [FavouriteFolder]

    public init(
        connections: [ConnectionSpec] = [], groups: [ConnectionGroup] = [], favourites: [FavouriteFolder] = []
    ) {
        self.connections = connections
        self.groups = groups
        self.favourites = favourites
    }

    /// Sorted by `sortIndex`, ties by array position.
    public func connections(in groupID: UUID?) -> [ConnectionSpec] {
        connections.positions(by: \.sortIndex) { $0.groupID == groupID }.map { connections[$0] }
    }

    /// The highest index plus one, or 0.
    package func nextSortIndex(inGroup groupID: UUID?) -> Int {
        connections.lazy.filter { $0.groupID == groupID }.map(\.sortIndex).max().map { $0 + 1 } ?? 0
    }

    /// Numbers the connections of one group 0...n-1 in their current order.
    package mutating func renumber(group groupID: UUID?) {
        connections.renumber(\.sortIndex) { $0.groupID == groupID }
    }

    package var nextGroupSortIndex: Int {
        groups.map(\.sortIndex).max().map { $0 + 1 } ?? 0
    }

    package var nextFavouriteSortIndex: Int {
        favourites.map(\.sortIndex).max().map { $0 + 1 } ?? 0
    }

    /// The one place that repairs references and order. A connection of an unknown group becomes the last ungrouped
    /// one, a favourite on an unknown connection is dropped, and everything is renumbered.
    package mutating func normalise() {
        let groupIDs = Set(groups.map(\.id))
        let orphans = connections.positions(by: \.sortIndex) { $0.groupID.map { !groupIDs.contains($0) } ?? false }
        // Before the orphans are appended, so that a huge index from a file cannot overflow.
        renumber(group: nil)
        for position in orphans {
            connections[position].sortIndex = nextSortIndex(inGroup: nil)
            connections[position].groupID = nil
        }
        for id in groupIDs {
            renumber(group: id)
        }

        let connectionIDs = Set(connections.map(\.id))
        favourites.removeAll { favourite in
            favourite.location.fileSystem.connectionID.map { !connectionIDs.contains($0) } ?? false
        }
        groups.renumber(\.sortIndex)
        favourites.renumber(\.sortIndex)
    }
}

extension FileSystemID {
    /// The connection this file system is on, also through nested archives.
    fileprivate var connectionID: ConnectionID? {
        switch self {
        case .local: nil
        case .connection(let id): id
        case .archive(let container): container.fileSystem.connectionID
        }
    }
}

extension Array {
    /// Positions of the matching elements in the order of their index, ties by position.
    fileprivate func positions(by index: KeyPath<Element, Int>, where matches: (Element) -> Bool) -> [Int] {
        indices.filter { matches(self[$0]) }
            .sorted { (self[$0][keyPath: index], $0) < (self[$1][keyPath: index], $1) }
    }

    fileprivate mutating func renumber(
        _ index: WritableKeyPath<Element, Int>, where matches: (Element) -> Bool = { _ in true }
    ) {
        for (number, position) in positions(by: index, where: matches).enumerated() {
            self[position][keyPath: index] = number
        }
    }
}
