import Foundation
import VFS

extension ConnectionLibrary {
    /// Saves what the user chose to import. Every added connection is validated; one bad record adds nothing.
    /// An import can be added once; a second time its connections would share their identities.
    public func add(_ imported: ConnectionImport) throws {
        let ids = Set(imported.connections.map(\.id))
        guard ids.count == imported.connections.count, ids.isDisjoint(with: contents.connections.map(\.id)) else {
            throw VFSError.unsupported(operation: "addImport")
        }
        try update { $0.add(imported) }
    }

    /// The content of an export file. nil means all connections. They are in the order on screen, the ungrouped ones
    /// first, because an import takes the order from the file.
    public func exportData(for ids: Set<ConnectionID>? = nil) throws -> Data {
        let groups = contents.groups.sorted { $0.sortIndex < $1.sortIndex }
        let ordered = contents.connections(in: nil) + groups.flatMap { contents.connections(in: $0.id) }
        return try ConnectionExport.data(connections: ordered.filter { ids?.contains($0.id) ?? true }, groups: groups)
    }
}
