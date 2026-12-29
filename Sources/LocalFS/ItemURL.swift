// The way from an opened item to a path or a URL, for the calls of Foundation, none of which is relative to a
// directory.
#if canImport(Darwin)
    import Darwin
    import Foundation
    import VFS

    extension OpenItem {
        /// Where the directory is now, also when it has been moved since it was opened, and the item's name in it.
        borrowing func currentPath() throws -> VFSPath {
            let current = try vfsPath(currentFilePath(directory, path))
            guard let name = path.components.last else { return current }
            return try current.appending(name)
        }
    }

    /// Where the item of the descriptor is now, without symlinks, in the bytes of the volume. `path` is for errors.
    func currentFilePath(_ descriptor: Int32, _ path: VFSPath) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let result = buffer.withUnsafeMutableBytes { fcntl(descriptor, F_GETPATH, $0.baseAddress!) }
        try check(result, path)
        return Array(buffer.prefix { $0 != 0 })
    }

    /// Whether the volume of the descriptor lets an item be named by its numbers, as `/.vol/<device>/<inode>`. `path`
    /// is for errors.
    func isNamedByNumbers(_ descriptor: Int32, _ path: VFSPath) throws -> Bool {
        var volume = statfs()
        try check(fstatfs(descriptor, &volume), path)
        return Int32(bitPattern: volume.f_flags) & MNT_DOVOLFS != 0
    }

    /// Whether the path still leads to the item of that name in the opened directory, and that is no symlink unless
    /// `allowingSymlink`. Device and inode are read anew, because exFAT gives an empty file another number whenever it
    /// changes.
    func leads(_ path: VFSPath, to item: borrowing OpenItem, allowingSymlink: Bool = false) -> Bool {
        guard let status = try? item.status(), allowingSymlink || status.st_mode & S_IFMT != S_IFLNK else {
            return false
        }
        return leads(path, to: status)
    }

    /// The same for an opened file.
    func leads(_ path: VFSPath, to descriptor: Int32) -> Bool {
        var status = stat()
        return fstat(descriptor, &status) == 0 && leads(path, to: status)
    }

    private func leads(_ path: VFSPath, to status: stat) -> Bool {
        var found = stat()
        guard withFilePath(path, { lstat($0, &found) }) == 0 else { return false }
        return isSameItem(found, status)
    }

    /// `path` is for errors.
    func setResourceValues(_ values: URLResourceValues, of url: URL, _ path: VFSPath) throws {
        var url = url
        do {
            try url.setResourceValues(values)
        } catch {
            throw vfsError(error as NSError, path)
        }
    }
#endif
