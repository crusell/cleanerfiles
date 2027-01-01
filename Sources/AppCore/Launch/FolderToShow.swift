import Foundation
import VFS

extension FolderServices {
    /// The first folder among the items, or else the folder that the first of them is in. A package is a file here, as in
    /// the panes. Items that are not there, or that have no absolute path, are left out.
    func folder(toShow items: [URL]) async -> VFSPath? {
        guard let files = fileSystem(.local) else { return nil }
        var enclosing: VFSPath?
        for url in items where url.isFileURL && url.path(percentEncoded: false).hasPrefix("/") {
            guard let path = VFSPath(url), let entry = try? await files.stat(path, followSymlinks: true) else {
                continue
            }
            if entry.isFolder { return path }
            enclosing = enclosing ?? path.parent
        }
        return enclosing
    }
}
