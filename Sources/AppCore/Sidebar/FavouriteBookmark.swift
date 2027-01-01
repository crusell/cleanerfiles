import Darwin
import Foundation
import LocalFS
import VFS

/// Where the folder of a favourite or a restored tab is, with the bookmark to store for it (local-files.md section 10).
package struct FoundFolder: Equatable, Sendable {
    package let path: VFSPath
    package let bookmark: Data?

    /// The calls can block for as long as a server does not answer, so they hold no thread of the shared pool.
    private static let queue = DispatchQueue(label: "org.crusell.cleanerfiles.favourites", attributes: .concurrent)

    /// nil when neither the bookmark nor the path leads to a folder. Never mounts a volume and never shows a dialog.
    static func find(_ path: VFSPath, bookmark: Data?) async -> FoundFolder? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: found(path, bookmark)) }
        }
    }

    /// The path comes first, as it does for macOS itself, so that a symbolic link that now leads elsewhere is followed.
    private static func found(_ path: VFSPath, _ bookmark: Data?) -> FoundFolder? {
        var isStale = false
        let place = bookmark.flatMap { bookmark in
            try? URL(
                resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                bookmarkDataIsStale: &isStale)
        }.flatMap(VFSPath.init)
        let marked = place.flatMap(FolderIdentity.init)

        guard let folder = FolderIdentity(path) else {
            guard let place, marked != nil, !place.isInTrash || path.isInTrash else { return nil }
            return FoundFolder(path: place, bookmark: newBookmark(place))
        }
        guard let place, marked == folder else { return FoundFolder(path: path, bookmark: newBookmark(path)) }
        // A new spelling with the same letters leaves the old path valid. A symbolic link keeps its own path.
        let isRespelled = place != path && place.typed.caseInsensitiveCompare(path.typed) == .orderedSame
        return FoundFolder(
            path: isRespelled ? place : path, bookmark: isStale || isRespelled ? newBookmark(place) : bookmark)
    }

    /// Of the folder that a symbolic link leads to, not of the link.
    private static func newBookmark(_ path: VFSPath) -> Data? {
        try? fileURL(path)?.resolvingSymlinksInPath().bookmarkData(options: [])
    }
}

/// Two paths of one folder have the same.
struct FolderIdentity: Equatable {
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
    /// The raw bytes of the names, also when they are not UTF-8. nil without an absolute path of a file. Finder can name a
    /// file by its number; its path is then looked up.
    public init?(_ url: URL) {
        guard let url = (url as NSURL).filePathURL, url.path(percentEncoded: false).hasPrefix("/") else { return nil }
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
