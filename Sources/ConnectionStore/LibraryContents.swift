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
    public var syncPresets: [SyncPreset]

    public init(
        connections: [ConnectionSpec] = [], groups: [ConnectionGroup] = [], favourites: [FavouriteFolder] = [],
        syncPresets: [SyncPreset] = []
    ) {
        self.connections = connections
        self.groups = groups
        self.favourites = favourites
        self.syncPresets = syncPresets
    }

    /// Sorted by `sortIndex`, ties by array position.
    public func connections(in groupID: UUID?) -> [ConnectionSpec] {
        connections.positions(by: \.sortIndex) { $0.groupID == groupID }.map { connections[$0] }
    }

    /// Sorted by `sortIndex`, ties by array position.
    public var sortedGroups: [ConnectionGroup] {
        groups.positions(by: \.sortIndex) { _ in true }.map { groups[$0] }
    }

    /// Sorted by `sortIndex`, ties by array position.
    public var sortedFavourites: [FavouriteFolder] {
        favourites.positions(by: \.sortIndex) { _ in true }.map { favourites[$0] }
    }

    /// Sorted by `sortIndex`, ties by array position.
    public var sortedSyncPresets: [SyncPreset] {
        syncPresets.positions(by: \.sortIndex) { _ in true }.map { syncPresets[$0] }
    }

    /// The one place that repairs references and order. A connection of an unknown group becomes the last ungrouped
    /// one, a favourite on an unknown connection is dropped, and everything is renumbered. A sync preset on an unknown
    /// connection stays: the sync window says so.
    package mutating func normalise() {
        let groupIDs = Set(groups.map(\.id))
        let orphans = connections.positions(by: \.sortIndex) { $0.groupID.map { !groupIDs.contains($0) } ?? false }
        // Before the orphans are appended, so that they come last whatever the indices in the file are.
        connections.renumber(\.sortIndex) { $0.groupID == nil }
        var next = connections.count { $0.groupID == nil }
        for position in orphans {
            connections[position].sortIndex = next
            connections[position].groupID = nil
            next += 1
        }
        for id in groupIDs {
            connections.renumber(\.sortIndex) { $0.groupID == id }
        }

        let connectionIDs = Set(connections.map(\.id))
        favourites.removeAll { favourite in
            favourite.location.fileSystem.connectionID.map { !connectionIDs.contains($0) } ?? false
        }
        groups.renumber(\.sortIndex)
        favourites.renumber(\.sortIndex)
        syncPresets.renumber(\.sortIndex)
    }
}

extension Array {
    /// Positions of the matching elements in the order of their index, ties by position.
    func positions(by index: KeyPath<Element, Int>, where matches: (Element) -> Bool) -> [Int] {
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
