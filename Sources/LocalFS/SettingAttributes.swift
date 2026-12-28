import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

extension LocalFS {
    /// Applies the non-nil fields to the item itself, also when it is a symlink. A field that cannot be set is refused
    /// before anything changes, and so is any other change of a locked item that the call does not unlock.
    ///
    /// A failure after these checks also throws, and the item may then be changed in part: nothing is rolled back.
    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await withItem(changes.modified == nil ? .writeMetadata(path) : .write(path, replacing: false)) { item in
            let before = try checkedStatus(of: item, for: changes)
            try apply(changes, to: item, before: before)
        }
    }
}

/// The status of the item before the changes. Throws when they cannot be made, before anything changes.
private func checkedStatus(of item: borrowing OpenItem, for changes: AttributeChanges) throws -> stat {
    let path = item.path
    let volume = try item.withVolume { try VolumeFacts(descriptor: $0, path: path) }
    #if canImport(Darwin)
        let hasExtras = true
        // The system refuses tags on a symlink, and the call that writes them would follow it to its target.
        let canTag = try changes.tags == nil || item.status().st_mode & S_IFMT != S_IFLNK
        // FAT and exFAT report success for locking a directory and keep no lock.
        let canLock =
            try changes.locked != true || volume.posixPermissions || item.status().st_mode & S_IFMT != S_IFDIR
    #else
        let hasExtras = false
        let canTag = false
        let canLock = false
    #endif
    // In the order of the fields of `AttributeChanges`, so that the first one is named.
    let refused = [
        ("created", changes.created != nil && !hasExtras),
        ("permissions", changes.permissions != nil && !volume.posixPermissions),
        ("owner", changes.owner != nil),
        ("group", changes.group != nil),
        ("locked", changes.locked != nil && !canLock),
        ("tags", changes.tags != nil && !canTag),
    ]
    if let (field, _) = refused.first(where: { $0.1 }) { throw VFSError.unsupported(operation: field) }

    let status = try item.status()
    if volume.readOnly { throw VFSError.readOnly }
    #if canImport(Darwin)
        let changesMore =
            changes.modified != nil || changes.created != nil || changes.permissions != nil || changes.tags != nil
        // A locked item is never unlocked without being asked (`local-files.md` section 16).
        if isLocked(status), changes.locked != false, changesMore {
            throw VFSError.permissionDenied(item.path)
        }
    #endif
    return status
}

private func apply(_ changes: AttributeChanges, to item: borrowing OpenItem, before: stat) throws {
    #if canImport(Darwin)
        if changes.locked == false { try setLocked(false, item) }
        // Tags can be written only while the owner may write, so before a change that ends this and after any other.
        let tagsFirst = changes.permissions.map { mode_t($0) & S_IWUSR == 0 } ?? false
        if tagsFirst, let tags = changes.tags { try setTags(tags, item) }
    #endif
    if let permissions = changes.permissions {
        try item.call { fchmodat($0, $1, mode_t(permissions & 0o7777), AT_SYMLINK_NOFOLLOW) }
    }
    #if canImport(Darwin)
        if !tagsFirst, let tags = changes.tags { try setTags(tags, item) }
    #endif
    if let modified = changes.modified {
        let times = times(settingModified: modified)
        try item.call { utimensat($0, $1, times, AT_SYMLINK_NOFOLLOW) }
    }
    #if canImport(Darwin)
        if let created = changes.created {
            try setAttribute(ATTR_CMN_CRTIME, of: item, to: timespecOf(created))
        } else if changes.modified != nil {
            // APFS moves the creation date back to an earlier modification date.
            // Nobody asked for this field, so a volume that cannot store it does not make the call fail.
            let now = try item.status().st_birthtimespec
            let old = before.st_birthtimespec
            if (now.tv_sec, now.tv_nsec) != (old.tv_sec, old.tv_nsec) {
                try? setAttribute(ATTR_CMN_CRTIME, of: item, to: old)
            }
        }
        // Last, because nothing can be changed once the item is locked.
        if changes.locked == true { try setLocked(true, item) }
    #endif
}

/// The access and modification time for `utimensat` and `futimens`, which leave the access time alone.
func times(settingModified modified: Timestamp) -> [timespec] {
    #if canImport(Darwin)
        let omit = Int(UTIME_OMIT)
    #else
        let omit = (1 << 30) - 2  // UTIME_OMIT, which Glibc does not export to Swift
    #endif
    return [timespec(tv_sec: 0, tv_nsec: omit), timespecOf(modified)]
}

/// The nanoseconds are kept in range, because -1 and -2 mean "now" and "leave it" to the system.
private func timespecOf(_ time: Timestamp) -> timespec {
    timespec(tv_sec: .init(time.seconds), tv_nsec: Int(min(max(time.nanoseconds, 0), 999_999_999)))
}

#if canImport(Darwin)
    /// Changes the user immutable flag and keeps the other flags.
    private func setLocked(_ locked: Bool, _ item: borrowing OpenItem) throws {
        let flags = try item.status().st_flags
        let wanted = locked ? flags | UInt32(UF_IMMUTABLE) : flags & ~UInt32(UF_IMMUTABLE)
        if wanted != flags { try setAttribute(ATTR_CMN_FLAGS, of: item, to: wanted) }
    }

    private func setAttribute(_ attribute: Int32, of item: borrowing OpenItem, to value: some BitwiseCopyable) throws {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(attribute)
        var value = value
        try item.call { directory, name in
            withUnsafeMutableBytes(of: &value) {
                setattrlistat(directory, name, &list, $0.baseAddress!, $0.count, UInt32(FSOPT_NOFOLLOW))
            }
        }
    }

    /// Writes the whole list. Foundation has no call that is relative to a directory, so the item is named by its
    /// numbers where the volume allows that, and otherwise by a path that is checked before and after. A replacement
    /// between the two checks that is undone again goes unnoticed; no call of Foundation closes that gap.
    func setTags(_ tags: [String], _ item: borrowing OpenItem) throws {
        let itemPath = item.path
        let flags = try item.withVolume {
            var volume = statfs()
            try check(fstatfs($0, &volume), itemPath)
            return Int32(bitPattern: volume.f_flags)
        }
        // Of the item that the numbers name, because `/.vol` follows a symlink too.
        let status = try item.status()
        guard status.st_mode & S_IFMT != S_IFLNK else { throw VFSError.unsupported(operation: "tags") }
        if flags & MNT_DOVOLFS != 0 {
            try writeTags(tags, to: URL(filePath: "/.vol/\(status.st_dev)/\(status.st_ino)"), of: item.path)
        } else {
            // Where the directory is now, also when it has been moved since it was opened.
            var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            let result = buffer.withUnsafeMutableBytes { fcntl(item.directory, F_GETPATH, $0.baseAddress!) }
            try check(result, item.path)
            var path = try vfsPath(buffer.prefix { $0 != 0 })
            if let name = item.path.components.last { path = try path.appending(name) }
            guard let url = fileURL(path), leads(path, to: item) else { throw VFSError.notFound(item.path) }
            try writeTags(tags, to: url, of: item.path)
            // A part of the path was replaced while the tags were written, so they may be on another item.
            guard leads(path, to: item) else { throw VFSError.notFound(item.path) }
        }
    }

    /// Whether the path still leads to the item of that name in the opened directory, and that is no symlink. Device
    /// and inode are read anew, because exFAT gives an empty file another number whenever it changes.
    func leads(_ path: VFSPath, to item: borrowing OpenItem) -> Bool {
        guard let status = try? item.status(), status.st_mode & S_IFMT != S_IFLNK else { return false }
        var found = stat()
        guard withFilePath(path, { lstat($0, &found) }) == 0 else { return false }
        return found.st_dev == status.st_dev && found.st_ino == status.st_ino
    }

    private func writeTags(_ tags: [String], to url: URL, of path: VFSPath) throws {
        var url = url
        var values = URLResourceValues()
        values.tagNames = tags
        do {
            try url.setResourceValues(values)
        } catch {
            throw vfsError(error as NSError, path)
        }
    }
#endif
