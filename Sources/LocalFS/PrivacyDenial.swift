#if canImport(Darwin)
    import Darwin
    import Foundation
    import VFS

    extension LocalFS {
        /// Whether macOS privacy protection, not the permissions of the item, refuses to open it. For a path that has
        /// just failed with `permissionDenied`, which does not say which error the system gave: the path is opened
        /// once more to find out.
        public func isPrivacyDenial(at path: VFSPath) async -> Bool {
            let failure = try? await queue.run {
                willBlock(path)
                return try OpenFailure(opening: path)
            }
            return failure?.isPrivacyDenial ?? false
        }
    }

    /// The facts that tell a privacy denial from ordinary permissions (`local-files.md` section 11.3).
    struct OpenFailure: Sendable {
        var code: Int32
        var owner, group: UInt32
        var mode: UInt16?  // nil when `stat` was refused as well
        var user: UInt32
        var groups: Set<UInt32>
        var path, home: VFSPath  // resolved
        var isOnExternalVolume: Bool

        var isPrivacyDenial: Bool { code == EPERM && modeAllowsReading && isInProtectedLocation }

        /// Only the first class that fits the user counts, as in the kernel.
        private var modeAllowsReading: Bool {
            guard let mode else { return true }  // permissions refuse `stat` with EACCES, never EPERM
            let mask: UInt16 = owner == user ? 0o400 : groups.contains(group) ? 0o040 : 0o004
            return mode & mask != 0
        }

        /// The Library holds the containers of other apps and the folders that cloud services manage.
        private var isInProtectedLocation: Bool {
            if isOnExternalVolume { return true }
            guard path.components.starts(with: home.components) else { return false }
            let folder = path.components.dropFirst(home.components.count).first
            return ["Desktop", "Documents", "Downloads", "Library"].contains { folder?.raw == Data($0.utf8) }
        }
    }

    extension OpenFailure {
        /// Returns nil when the path can be opened.
        fileprivate init?(opening path: VFSPath) throws {
            let code = withFilePath(path) { path -> Int32 in
                let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
                guard descriptor < 0 else {
                    close(descriptor)
                    return 0
                }
                return errno
            }
            guard code != 0 else { return nil }
            // The protected folder itself answers `stat` without a grant; an item deeper inside may not.
            var status = stat()
            let statCode = withFilePath(path) { stat($0, &status) == 0 ? 0 : errno }
            guard statCode == 0 || statCode == EPERM else { throw posixError(statCode, path) }
            var groups = [gid_t](repeating: 0, count: Int(NGROUPS_MAX))
            let count = getgroups(NGROUPS_MAX, &groups)
            let location = resolved(path)
            let home = try VFSPath(
                components: FileManager.default.homeDirectoryForCurrentUser.path.utf8.split(separator: 0x2F)
                    .map { FileName(raw: Data($0)) })
            self.init(
                code: code, owner: status.st_uid, group: status.st_gid,
                mode: statCode == 0 ? UInt16(status.st_mode) : nil,
                user: geteuid(),
                groups: Set(groups.prefix(Int(max(0, count))) + [getegid()]), path: location, home: resolved(home),
                isOnExternalVolume: volumeIsExternal(location))
        }
    }

    /// A network volume, or one on a disk that is not built in. An item that cannot be asked is on the volume of the
    /// nearest folder above it that can.
    func volumeIsExternal(_ path: VFSPath) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeIsRemovableKey]
        guard let values = try? fileURL(path)?.resourceValues(forKeys: keys) else {
            return path.parent.map(volumeIsExternal) ?? false
        }
        return values.volumeIsLocal == false || values.volumeIsInternal == false || values.volumeIsRemovable == true
    }
#endif
