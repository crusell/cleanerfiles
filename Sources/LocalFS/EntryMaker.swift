import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// What the kernel says about one item, however it was asked. What it does not say is nil.
struct ItemAttributes: Sendable {
    var name: Data
    var kind: Entry.Kind
    var size: UInt64?
    var modified, created: (seconds: Int64, nanoseconds: Int32)?
    var mode: UInt16?
    var owner, group: UInt32?
    var flags: UInt32 = 0  // BSD flags, 0 on Linux
    var hasBundleBit = false
}

extension ItemAttributes {
    init(name: Data, status: stat) {
        let kind: Entry.Kind =
            switch status.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .directory
            case S_IFLNK: .symlink
            default: .other
            }
        #if canImport(Darwin)
            let modified = status.st_mtimespec
            let created: timespec? = status.st_birthtimespec
            let flags = status.st_flags
        #else
            let modified = status.st_mtim
            let created: timespec? = nil
            let flags: UInt32 = 0
        #endif
        // The numbers are those of the volume, which can be damaged or a server's.
        self.init(
            name: name, kind: kind, size: UInt64(exactly: status.st_size),
            modified: (Int64(modified.tv_sec), Int32(truncatingIfNeeded: modified.tv_nsec)),
            created: created.map { (Int64($0.tv_sec), Int32(truncatingIfNeeded: $0.tv_nsec)) },
            mode: UInt16(truncatingIfNeeded: status.st_mode), owner: status.st_uid, group: status.st_gid, flags: flags)
    }
}

#if canImport(Darwin)
    /// The Finder flags are the big-endian number at byte 8; the bundle bit is 0x2000.
    func hasBundleBit(_ finderInfo: some Collection<UInt8>) -> Bool {
        finderInfo.dropFirst(8).first.map { $0 & 0x20 != 0 } ?? false
    }
#endif

/// Makes the entries of one directory, so that `list` and `stat` agree.
struct EntryMaker {
    private let directory: VFSPath?  // nil for stat of the root
    private let volume: VolumeFacts
    private var owners: [UInt32: String] = [:]
    private var groups: [UInt32: String] = [:]

    init(directory: VFSPath?, volume: VolumeFacts) {
        self.directory = directory
        self.volume = volume
    }

    /// Nil when the item has vanished since its attributes were read. A directory is asked whether it is a package only
    /// when its name or its bundle bit suggests it, because the question costs time.
    mutating func listedEntry(_ item: ItemAttributes) throws -> Entry? {
        #if canImport(Darwin)
            let mayBePackage = item.kind == .directory && (item.hasBundleBit || hasExtension(item.name))
            let isAPackage =
                try mayBePackage && directory.map { isPackage(try $0.appending(FileName(raw: item.name))) } ?? false
        #else
            let isAPackage = false
        #endif
        do {
            return try entry(item, isPackage: isAPackage)
        } catch VFSError.notFound {
            return nil
        }
    }

    /// Throws `notFound` for a symlink that has vanished since its attributes were read.
    mutating func entry(_ item: ItemAttributes, isPackage: Bool = false) throws -> Entry {
        let name = FileName(raw: item.name)
        var isHidden = item.name.first == UInt8(ascii: ".")
        var backendSpecific: [String: String] = isPackage ? Entry.packageAttribute : [:]
        #if canImport(Darwin)
            if item.flags & UInt32(UF_HIDDEN) != 0 { isHidden = true }
            if item.flags & UInt32(UF_IMMUTABLE) != 0 { backendSpecific["isLocked"] = "1" }
            if item.flags & UInt32(SF_DATALESS) != 0 { backendSpecific["isDataless"] = "1" }
        #endif
        return Entry(
            name: name, kind: item.kind, size: item.kind == .file ? item.size : nil,
            modified: item.modified.map(timestamp), created: item.created.map(timestamp),
            permissions: volume.posixPermissions ? permissions(item) : nil,
            symlinkTarget: item.kind == .symlink ? try directory.flatMap { try target($0.appending(name)) } : nil,
            isHidden: isHidden, backendSpecific: backendSpecific)
    }

    private func timestamp(_ time: (seconds: Int64, nanoseconds: Int32)) -> Timestamp {
        Timestamp(
            seconds: time.seconds, nanoseconds: volume.precision == .nanosecond ? time.nanoseconds : 0,
            precision: volume.precision, zoneKnown: true)
    }

    private mutating func permissions(_ item: ItemAttributes) -> POSIXPermissions? {
        guard let mode = item.mode, let owner = item.owner, let group = item.group else { return nil }
        return POSIXPermissions(
            mode: mode & 0o7777, owner: Self.cached(owner, in: &owners, or: userName),
            group: Self.cached(group, in: &groups, or: groupName))
    }

    private static func cached(_ id: UInt32, in names: inout [UInt32: String], or lookUp: (UInt32) -> String?) -> String
    {
        if let name = names[id] { return name }
        let name = lookUp(id) ?? String(id)
        names[id] = name
        return name
    }
}

private func hasExtension(_ name: Data) -> Bool {
    guard let dot = name.lastIndex(of: UInt8(ascii: ".")) else { return false }
    return dot > name.startIndex && dot < name.endIndex - 1
}

/// Nil when the target cannot be read, for example because something else has taken the place of the link. Throws
/// `notFound` when the link has vanished.
private func target(_ link: VFSPath) throws -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
    do {
        let count = try buffer.withUnsafeMutableBytes { buffer in
            try posixCall(link) { readlink($0, buffer.baseAddress!.assumingMemoryBound(to: CChar.self), buffer.count) }
        }
        return String(decoding: buffer.prefix(count), as: UTF8.self)
    } catch VFSError.notFound(let path) {
        throw VFSError.notFound(path)
    } catch {
        return nil
    }
}

private func userName(_ id: UInt32) -> String? {
    lookUp(passwd(), \.pw_name) { getpwuid_r(id, $0, $1, $2, $3) }
}

private func groupName(_ id: UInt32) -> String? {
    lookUp(group(), \.gr_name) { getgrgid_r(id, $0, $1, $2, $3) }
}

/// Calls again with a larger buffer as long as the record, which can list many members, does not fit.
private func lookUp<Record>(
    _ empty: Record, _ name: KeyPath<Record, UnsafeMutablePointer<CChar>?>,
    _ call: (
        UnsafeMutablePointer<Record>, UnsafeMutablePointer<CChar>, Int,
        UnsafeMutablePointer<UnsafeMutablePointer<Record>?>
    ) -> Int32
) -> String? {
    var size = 4096
    while true {
        var record = empty
        var found: UnsafeMutablePointer<Record>?
        var buffer = [CChar](repeating: 0, count: size)
        let (code, result) = buffer.withUnsafeMutableBufferPointer { buffer in
            let code = call(&record, buffer.baseAddress!, buffer.count, &found)
            return (code, found == nil ? nil : record[keyPath: name].map { String(cString: $0) })
        }
        guard code == ERANGE, size < 1 << 24 else { return result }
        size *= 4
    }
}
