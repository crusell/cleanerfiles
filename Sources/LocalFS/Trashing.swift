#if canImport(Darwin)
    import Darwin
    import Foundation
    import VFS

    extension LocalFS {
        /// Moves the item, a symlink itself and never its target, to the Trash of its volume, and returns where it is
        /// then, or nil when the system does not say. A locked item stays. A volume without a Trash gives
        /// `unsupported`; nothing is ever deleted instead.
        public func trash(_ path: VFSPath) async throws -> VFSPath? {
            guard path != .root else { throw VFSError.permissionDenied(.root) }
            return try await queue.run {
                var trashed: VFSPath?
                try coordinated(.delete(path)) { granted in
                    trashed = try trashItem(openItem(granted.paths[0]))
                }
                return trashed
            }
        }

        /// The call of Foundation takes no descriptor. Where the volume allows it, the URL names the opened directory by
        /// its numbers, and so stays in it. Never the item by its numbers, because a hard link has several names.
        /// Elsewhere (exFAT) the URL is a path, which is checked before and after.
        private func trashItem(_ item: borrowing OpenItem) throws -> VFSPath? {
            let status = try item.status()
            if try VolumeFacts(descriptor: item.directory, path: item.path).readOnly { throw VFSError.readOnly }
            if isLocked(status) { throw VFSError.permissionDenied(item.path) }

            // Not the root, which `trash` refuses.
            guard let name = item.path.components.last else { throw VFSError.permissionDenied(.root) }
            if try isNamedByNumbers(item.directory, item.path) {
                var directory = Darwin.stat()  // `stat` alone is the method of `LocalFS`
                try check(fstat(item.directory, &directory), item.path)
                let numbers = [".vol", "\(directory.st_dev)", "\(directory.st_ino)"]
                let components = numbers.map { FileName(raw: Data($0.utf8)) } + [name]
                return try moveToTrash(VFSPath(components: components), item)
            }

            let path = try item.currentPath()
            guard leads(path, to: item, allowingSymlink: true) else { throw VFSError.notFound(item.path) }
            let trashed = try moveToTrash(path, item)
            // The item is still there, so a part of the path was replaced and something else was moved.
            if let now = try? item.status(), now.st_dev == status.st_dev, now.st_ino == status.st_ino {
                throw VFSError.notFound(item.path)
            }
            return trashed
        }

        /// `path` leads to the item.
        private func moveToTrash(_ path: VFSPath, _ item: borrowing OpenItem) throws -> VFSPath? {
            guard let url = fileURL(path) else { throw VFSError.nameInvalid(item.path.components.last?.display ?? "") }
            var trashed: NSURL?
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
            } catch {
                throw trashError(error as NSError, item)
            }
            return try trashed.map { try vfsPath($0 as URL) }
        }

        private func trashError(_ error: NSError, _ item: borrowing OpenItem) -> VFSError {
            let unsupported = VFSError.unsupported(operation: "trash")
            if error.domain == NSCocoaErrorDomain, error.code == NSFeatureUnsupportedError { return unsupported }
            let mapped = vfsError(error, item.path, "trash")
            switch mapped {
            case .other: break
            // When the item itself may be moved, it was the folder of the Trash that could not be made.
            case .permissionDenied where mayBeDeleted(item): break
            default: return mapped
            }
            return findsTrashDirectory(item.path) ? mapped : unsupported
        }

        private func mayBeDeleted(_ item: borrowing OpenItem) -> Bool {
            (try? item.call { faccessat($0, $1, _DELETE_OK, AT_SYMLINK_NOFOLLOW) }) != nil
        }
    }
#endif
