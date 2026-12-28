import AppCore
import Foundation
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
