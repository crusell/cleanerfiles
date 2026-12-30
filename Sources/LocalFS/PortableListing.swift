import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Lists with `readdir` and `fstatat`. An entry that vanishes meanwhile is left out, and one that cannot be asked about
/// has a name and a kind only.
func listPortably(
    _ directory: VFSPath, willBlock: (VFSPath) -> Void, isStopped: () -> Bool, deliver: ([Entry]) -> Void
) throws {
    let descriptor = try openDirectory(directory, willBlock: willBlock)
    guard let stream = fdopendir(descriptor) else {
        let code = errno
        close(descriptor)
        throw posixError(code, directory)
    }
    defer { closedir(stream) }

    try deliverEntries(of: directory, isStopped: isStopped, deliver: deliver) {
        while true {
            errno = 0
            guard let record = readdir(stream) else {
                let code = errno
                if code != 0 { throw posixError(code, directory) }
                return nil
            }
            let name = recordName(record)
            if name == Data(".".utf8) || name == Data("..".utf8) { continue }
            let known = ItemAttributes(name: name, kind: Entry.Kind(directoryRecord: record.pointee.d_type))
            if let item = try attributes(of: name, in: descriptor, directory, orKnown: known) { return item }
        }
    }
}

/// The record can be shorter than `dirent`, so the name is read where it is.
func recordName(_ record: UnsafeMutablePointer<dirent>) -> Data {
    let start = (UnsafeRawPointer(record) + MemoryLayout<dirent>.offset(of: \.d_name)!)
        .assumingMemoryBound(to: CChar.self)
    return Data(bytes: start, count: strlen(start))
}

/// Both listers open a directory in this way.
func openDirectory(_ directory: VFSPath, willBlock: (VFSPath) -> Void) throws -> Int32 {
    willBlock(directory)
    return try posixCall(directory) { open($0, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC) }
}

/// Makes entries of the items until `next` returns nil, and delivers them in batches: the first is small so that the
/// first rows appear at once.
func deliverEntries(
    of directory: VFSPath, isStopped: () -> Bool, deliver: ([Entry]) -> Void, next: () throws -> ItemAttributes?
) throws {
    var maker = EntryMaker(directory: directory, volume: try VolumeFacts(path: directory))
    var batch: [Entry] = []
    var limit = 200
    while !isStopped(), let item = try next() {
        guard let entry = try maker.listedEntry(item) else { continue }
        batch.append(entry)
        if batch.count == limit {
            deliver(batch)
            batch = []
            limit = 1000
        }
    }
    if !batch.isEmpty { deliver(batch) }
}

extension Entry.Kind {
    fileprivate init(directoryRecord type: UInt8) {
        self =
            switch Int(type) {
            case Int(DT_REG): .file
            case Int(DT_DIR): .directory
            case Int(DT_LNK): .symlink
            default: .other
            }
    }
}

/// Asks for one item of an open directory. Nil when it has vanished. When the item cannot be asked about, such as the
/// mount point of a server that is gone, the answer is `known`, so that the rest of the directory can still be shown.
func attributes(
    of name: Data, in descriptor: Int32, _ directory: VFSPath, orKnown known: ItemAttributes
) throws -> ItemAttributes? {
    var status = stat()
    let code = (name + [0]).withUnsafeBytes {
        fstatat(descriptor, $0.baseAddress!.assumingMemoryBound(to: CChar.self), &status, AT_SYMLINK_NOFOLLOW) == 0
            ? 0 : errno
    }
    if code == ENOENT { return nil }
    guard code == 0 else { return known }
    let item = ItemAttributes(name: name, status: status)
    #if canImport(Darwin)
        if item.kind == .directory {
            let path = try directory.appending(FileName(raw: name))
            var info = [UInt8](repeating: 0, count: 32)
            let count = withFilePath(path) {
                getxattr($0, XATTR_FINDERINFO_NAME, &info, info.count, 0, XATTR_NOFOLLOW)
            }
            var directoryItem = item
            directoryItem.hasBundleBit = count == info.count && hasBundleBit(info)
            return directoryItem
        }
    #endif
    return item
}

/// Uses the volume of the parent directory for an item that is not followed, as a listing does. The name is the one
/// that is stored.
func entry(at path: VFSPath, followSymlinks: Bool) throws -> Entry {
    var status = stat()
    try posixCall(path) { followSymlinks ? stat($0, &status) : lstat($0, &status) }
    let volume = try VolumeFacts(path: followSymlinks ? path : path.parent ?? .root)
    var maker = EntryMaker(directory: path.parent, volume: volume)
    #if canImport(Darwin)
        // The volume of a followed item can be another one than that of its name.
        let name = storedName(path, ignoresCase: followSymlinks ? nil : !volume.caseSensitive) ?? Data("/".utf8)
    #else
        let name = path.components.last?.raw ?? Data("/".utf8)
    #endif
    let item = ItemAttributes(name: name, status: status)
    #if canImport(Darwin)
        let isAPackage = item.kind == .directory && isPackage(followSymlinks ? resolved(path) : path)
    #else
        let isAPackage = false
    #endif
    return try maker.entry(item, isPackage: isAPackage)
}
