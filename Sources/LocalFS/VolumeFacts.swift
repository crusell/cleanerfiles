import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// What `LocalFS` needs to know about the volume that holds a path.
struct VolumeFacts: Sendable {
    let caseSensitive, posixPermissions, symlinks, readOnly, trash: Bool
    let precision: Timestamp.Precision

    /// A writable local volume has a Trash also when its folder does not exist yet: the system makes it on first use.
    /// A network volume has one only when the folder is found.
    static func hasTrash(readOnly: Bool, isLocal: Bool, findsTrashDirectory: @autoclosure () -> Bool) -> Bool {
        !readOnly && (isLocal || findsTrashDirectory())
    }
}

extension VolumeFacts {
    /// Follows symlinks. `lookUpTrash` false spares a network volume the round trips; `trash` is then false for it.
    init(path: VFSPath, lookUpTrash: Bool = true) throws {
        #if canImport(Darwin)
            var info = statfs()
            try posixCall(path) { statfs($0, &info) }
            let format = withUnsafeBytes(of: info.f_fstypename) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let isFAT = ["msdos", "exfat"].contains(format)
            let flags = Int32(bitPattern: info.f_flags)
            let readOnly = flags & MNT_RDONLY != 0
            self.init(
                caseSensitive: withFilePath(path) { pathconf($0, _PC_CASE_SENSITIVE) } == 1,
                posixPermissions: !isFAT, symlinks: !isFAT, readOnly: readOnly,
                trash: Self.hasTrash(
                    readOnly: readOnly, isLocal: flags & MNT_LOCAL != 0,
                    findsTrashDirectory: lookUpTrash && findsTrashDirectory(path)),
                precision: isFAT || format == "hfs" ? .second : .nanosecond)
        #else
            var info = statvfs()
            try posixCall(path) { statvfs($0, &info) }
            self.init(
                caseSensitive: true, posixPermissions: true, symlinks: true,
                readOnly: info.f_flag & 1 != 0,  // ST_RDONLY
                trash: false, precision: .nanosecond)
        #endif
    }
}

#if canImport(Darwin)
    private func findsTrashDirectory(_ path: VFSPath) -> Bool {
        let trash = try? FileManager.default.url(
            for: .trashDirectory, in: .userDomainMask, appropriateFor: fileURL(path), create: false)
        return trash != nil
    }
#endif
