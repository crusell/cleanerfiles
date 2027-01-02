import ConnectionStore
import VFS

extension LibraryContents {
    /// That of the Connections window: ungrouped connections first, then by group.
    var connectionsInOrder: [ConnectionSpec] {
        connections(in: nil) + sortedGroups.flatMap { connections(in: $0.id) }
    }
}

/// The Servers section: the saved connections that are marked as favourite.
extension SidebarModel {
    static func favouriteServers(in contents: LibraryContents) -> [ConnectionSpec] {
        contents.connectionsInOrder.filter(\.isFavourite)
    }

    var serverItems: [SidebarItem] {
        servers.map { SidebarItem(id: .server($0.id), name: $0.name) }
    }

    func server(_ id: ConnectionID) -> ConnectionSpec? {
        servers.first { $0.id == id }
    }

    /// A server stands for every folder on its connection.
    func serverItem(for fileSystem: FileSystemID) -> SidebarItem.ID? {
        servers.first { .connection($0.id) == fileSystem }.map { .server($0.id) }
    }
}
