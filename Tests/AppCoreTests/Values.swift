import AppCore
import Foundation
import Testing
import VFS

func name(_ text: String) -> FileName {
    FileName(raw: Data(text.utf8))
}

func location(_ components: String..., in fileSystem: FileSystemID = .local) throws -> Location {
    Location(fileSystem: fileSystem, path: try VFSPath(components: components.map(name)))
}

extension ListingRows {
    /// The entries in display order.
    var shown: [Entry] { order.map { entries[Int($0)] } }
    var names: [String] { shown.map(\.name.display) }
}

/// The first update that matches, with the names that it shows.
@discardableResult
@MainActor func shownNames(
    _ changes: AsyncStream<ListingUpdate>, where isMet: (ListingUpdate) -> Bool
) async throws -> [String] {
    var match: ListingUpdate?
    for await update in changes where isMet(update) {
        match = update
        break
    }
    return try #require(match, "The stream has ended").rows.names
}
