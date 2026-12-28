import Foundation
import VFS

/// The `.cfmconnections` file: the format of connections.json (ui.md section 7). It holds no secrets, because
/// the models have no field for one.
public enum ConnectionExport {
    public static let fileExtension = "cfmconnections"

    /// The given connections, in the given order, and the groups they use. No favourites, pins or acknowledgements.
    public static func data(connections: [ConnectionSpec], groups: [ConnectionGroup]) throws -> Data {
        let used = Set(connections.compactMap(\.groupID))
        return try encodeStoreData(
            ConnectionsFile(connections: connections, groups: groups.filter { used.contains($0.id) }))
    }
}
