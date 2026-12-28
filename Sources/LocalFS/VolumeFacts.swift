import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// What `LocalFS` needs to know about the volume that holds a path.
struct VolumeFacts: Sendable {
    let caseSensitive, posixPermissions, symlinks, readOnly, isLocal: Bool
    let precision: Timestamp.Precision

    /// A writable local volume has a Trash also when its folder does not exist yet: the system makes it on first use.
    /// A network volume has one only when the folder is found.
    func hasTrash(findsTrashDirectory: @autoclosure () -> Bool) -> Bool {
        !readOnly && (isLocal || findsTrashDirectory())
    }
}

extension VolumeFacts {
    /// Follows symlinks.
    init(path: VFSPath) throws {
        #if canImport(Darwin)
            var info = statfs()
            try posixCall(path) { statfs($0, &info) }
            self.init(info, caseSensitive: withFilePath(path) { pathconf($0, _PC_CASE_SENSITIVE) } == 1)
        #else
            var info = statvfs()
            try posixCall(path) { statvfs($0, &info) }
            self.init(info)
        #endif
    }

    /// The volume of an open item. The path is for errors.
    init(descriptor: Int32, path: VFSPath) throws {
        #if canImport(Darwin)
            var info = statfs()
            guard fstatfs(descriptor, &info) == 0 else { throw posixError(errno, path) }
            self.init(info, caseSensitive: fpathconf(descriptor, _PC_CASE_SENSITIVE) == 1)
        #else
            var info = statvfs()
            guard fstatvfs(descriptor, &info) == 0 else { throw posixError(errno, path) }
            self.init(info)
        #endif
    }

    #if canImport(Darwin)
        private init(_ info: statfs, caseSensitive: Bool) {
            let format = withUnsafeBytes(of: info.f_fstypename) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let isFAT = ["msdos", "exfat"].contains(format)
            let flags = Int32(bitPattern: info.f_flags)
            self.init(
                caseSensitive: caseSensitive, posixPermissions: !isFAT, symlinks: !isFAT,
                readOnly: flags & MNT_RDONLY != 0, isLocal: flags & MNT_LOCAL != 0,
                precision: isFAT || format == "hfs" ? .second : .nanosecond)
        }
    #else
        private init(_ info: statvfs) {
            self.init(
                caseSensitive: true, posixPermissions: true, symlinks: true,
                readOnly: info.f_flag & 1 != 0,  // ST_RDONLY
                isLocal: true, precision: .nanosecond)
        }
    #endif
}

#if canImport(Darwin)
    func findsTrashDirectory(_ path: VFSPath) -> Bool {
        let trash = try? FileManager.default.url(
            for: .trashDirectory, in: .userDomainMask, appropriateFor: fileURL(path), create: false)
        return trash != nil
    }
#endif
