import Darwin
import Foundation
import LocalFS
import VFS

/// Where the folder of a favourite is, with the bookmark to store for it (local-files.md section 10).
struct FoundFolder: Equatable, Sendable {
    let path: VFSPath
    let bookmark: Data?

    /// The calls can block for as long as a server does not answer, so they hold no thread of the shared pool.
    private static let queue = DispatchQueue(label: "org.crusell.cleanerfiles.favourites", attributes: .concurrent)

    /// nil when neither the bookmark nor the path leads to a folder. Never mounts a volume and never shows a dialog.
    static func find(_ path: VFSPath, bookmark: Data?) async -> FoundFolder? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: found(path, bookmark)) }
        }
    }

    private static func found(_ path: VFSPath, _ bookmark: Data?) -> FoundFolder? {
        let folder = FolderIdentity(path)
        var isStale = false
        if let bookmark,
            let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                bookmarkDataIsStale: &isStale),
            let place = VFSPath(url), let bookmarked = FolderIdentity(place)
        {
            // Also when the stored path goes through a symbolic link, which it keeps.
            if bookmarked == folder {
                return FoundFolder(path: path, bookmark: isStale ? newBookmark(path) ?? bookmark : bookmark)
            }
            if !place.isInTrash || path.isInTrash { return FoundFolder(path: place, bookmark: newBookmark(place)) }
        }
        return folder == nil ? nil : FoundFolder(path: path, bookmark: newBookmark(path))
    }

    /// Of the folder that a symbolic link leads to, not of the link.
    private static func newBookmark(_ path: VFSPath) -> Data? {
        try? fileURL(path)?.resolvingSymlinksInPath().bookmarkData(options: [])
    }
}

private struct FolderIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    /// nil when there is no folder at `path`. Follows symbolic links.
    init?(_ path: VFSPath) {
        var status = stat()
        guard let url = fileURL(path), url.withUnsafeFileSystemRepresentation({ $0.map { stat($0, &status) } }) == 0,
            status.st_mode & S_IFMT == S_IFDIR
        else { return nil }
        (device, inode) = (status.st_dev, status.st_ino)
    }
}

extension VFSPath {
    fileprivate init?(_ url: URL) {
        let names = url.withUnsafeFileSystemRepresentation { path in
            path.map { Data(bytes: $0, count: strlen($0)).split(separator: UInt8(ascii: "/")) }
        }
        guard let names, let path = try? VFSPath(components: names.map { FileName(raw: Data($0)) }) else { return nil }
        self = path
    }

    fileprivate var isInTrash: Bool {
        components.contains { [Data(".Trash".utf8), Data(".Trashes".utf8)].contains($0.raw) }
    }
}
