#if canImport(Darwin)
    import Darwin
    import Foundation
    import VFS

    /// Finds a folder again after it was renamed or moved (local-files.md sections 4 and 10).
    public struct FolderBookmark: Sendable {
        public enum Whereabouts: Equatable, Sendable {
            /// The bookmark still leads to where it led when it was made. Says nothing about symbolic links on the way
            /// to it.
            case unchanged
            /// The new place, with symbolic links resolved.
            case moved(to: VFSPath)
            /// Deleted, no longer a folder, or now in a Trash.
            case gone
        }

        private let data: Data
        /// Where the bookmark led when it was made. It can differ from the path that was passed in.
        private let place: VFSPath

        public init(_ folder: VFSPath) async throws {
            (data, place) = try await BlockingQueue().run {
                var status = stat()
                try posixCall(folder) { stat($0, &status) }
                guard status.st_mode & S_IFMT == S_IFDIR else { throw VFSError.notADirectory(folder) }
                guard let url = fileURL(resolved(folder)) else {
                    throw VFSError.nameInvalid(folder.components.last?.display ?? "")
                }
                let data: Data
                do {
                    data = try url.bookmarkData(options: [])
                } catch {
                    throw vfsError(error as NSError, folder, "bookmark")
                }
                guard let place = bookmarkedFolder(data) else { throw VFSError.notFound(folder) }
                return (data, place)
            }
        }

        /// Never mounts a volume and never shows a dialog.
        public func locate() async -> Whereabouts {
            let found = try? await BlockingQueue().run { [data] in bookmarkedFolder(data) }
            guard let found else { return .gone }
            if found == place { return .unchanged }
            return isMovedToTrash(found, from: place) ? .gone : .moved(to: found)
        }
    }

    /// Where the folder of the bookmark is, with symbolic links resolved. nil when there is none. Blocks.
    private func bookmarkedFolder(_ data: Data) -> VFSPath? {
        var isStale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale),
            let path = try? vfsPath(url)
        else { return nil }
        let place = resolved(path)
        var status = stat()
        guard withFilePath(place, { stat($0, &status) }) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
        return place
    }

    /// Whether a folder that was at `original` and is at `found` now has been moved to a Trash.
    func isMovedToTrash(_ found: VFSPath, from original: VFSPath) -> Bool {
        func isInTrash(_ path: VFSPath) -> Bool {
            path.components.contains { [Data(".Trash".utf8), Data(".Trashes".utf8)].contains($0.raw) }
        }
        return isInTrash(found) && !isInTrash(original)
    }
#endif
