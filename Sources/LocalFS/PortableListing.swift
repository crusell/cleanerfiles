import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Lists with `readdir` and `fstatat`. An entry that vanishes meanwhile is left out; any other failure ends the listing.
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
            // The record can be shorter than `dirent`, so the name is read where it is.
            let start = (UnsafeRawPointer(record) + MemoryLayout<dirent>.offset(of: \.d_name)!)
                .assumingMemoryBound(to: CChar.self)
            let name = Data(bytes: start, count: strlen(start))
            if name == Data(".".utf8) || name == Data("..".utf8) { continue }
            if let item = try attributes(of: name, in: descriptor, directory) { return item }
        }
    }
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

/// Asks for one item of an open directory. Nil when it has vanished.
func attributes(of name: Data, in descriptor: Int32, _ directory: VFSPath) throws -> ItemAttributes? {
    var status = stat()
    let code = (name + [0]).withUnsafeBytes {
        fstatat(descriptor, $0.baseAddress!.assumingMemoryBound(to: CChar.self), &status, AT_SYMLINK_NOFOLLOW) == 0
            ? 0 : errno
    }
    if code == ENOENT { return nil }
    guard code == 0 else { throw posixError(code, try directory.appending(FileName(raw: name))) }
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

/// Uses the volume of the parent directory for an item that is not followed, as a listing does.
func entry(at path: VFSPath, followSymlinks: Bool) throws -> Entry {
    var status = stat()
    try posixCall(path) { followSymlinks ? stat($0, &status) : lstat($0, &status) }
    let volume = try VolumeFacts(path: followSymlinks ? path : path.parent ?? .root)
    var maker = EntryMaker(directory: path.parent, volume: volume)
    let name = path.components.last?.raw ?? Data("/".utf8)
    let item = ItemAttributes(name: name, status: status)
    #if canImport(Darwin)
        let isAPackage = item.kind == .directory && isPackage(followSymlinks ? resolved(path) : path)
    #else
        let isAPackage = false
    #endif
    return try maker.entry(item, isPackage: isAPackage)
}
