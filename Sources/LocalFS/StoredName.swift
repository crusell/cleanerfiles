#if canImport(Darwin)
    import Darwin
    import Foundation
    import VFS

    /// The name of an item as the volume stores it, which can differ from the one asked for where case does not count. The
    /// name as given when the volume does not tell, or when only its Unicode form differs.
    func storedName(_ path: VFSPath) -> Data? {
        guard let asked = path.components.last, let parent = path.parent else { return nil }
        guard withFilePath(parent, { pathconf($0, _PC_CASE_SENSITIVE) }) != 1, let name = nameAttribute(path),
            !isSameName(name, asked, caseSensitive: true)
        else { return asked.raw }
        var status = stat()
        guard withFilePath(path, { lstat($0, &status) }) == 0 else { return asked.raw }
        let hasOtherLinks = status.st_mode & S_IFMT != S_IFDIR && status.st_nlink > 1
        // On exFAT the Unicode form of the attribute is not that of a listing.
        let isPlain = name.raw.allSatisfy { $0 < 0x80 }
        if isPlain, !hasOtherLinks, isSameName(name, asked, caseSensitive: false) { return name.raw }
        // The attribute can name another link of the file, and for a mount point it is the name of the volume.
        return nameInDirectory(parent, like: asked)?.raw ?? asked.raw
    }

    private func nameAttribute(_ path: VFSPath) -> FileName? {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_NAME)
        // The length, the reference and a name of at most 255 UTF-16 units.
        return withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 4) { buffer in
            let result = withFilePath(path) {
                getattrlist($0, &request, buffer.baseAddress!, buffer.count, UInt32(FSOPT_NOFOLLOW))
            }
            guard result == 0 else { return nil }
            let position = MemoryLayout<UInt32>.size
            let reference = buffer.load(fromByteOffset: position, as: attrreference_t.self)
            let start = position + Int(reference.attr_dataoffset)
            // The length counts the zero byte at the end.
            let end = start + Int(reference.attr_length) - 1
            guard start >= position, start < end, end <= buffer.count else { return nil }
            return FileName(raw: Data(buffer[start..<end]))
        }
    }

    private func nameInDirectory(_ directory: VFSPath, like asked: FileName) -> FileName? {
        guard let stream = withFilePath(directory, { opendir($0) }) else { return nil }
        defer { closedir(stream) }
        var found: FileName?
        while let record = readdir(stream) {
            let start = (UnsafeRawPointer(record) + MemoryLayout<dirent>.offset(of: \.d_name)!)
                .assumingMemoryBound(to: CChar.self)
            let name = FileName(raw: Data(bytes: start, count: strlen(start)))
            if name == asked { return name }
            if found == nil, isSameName(name, asked, caseSensitive: false) { found = name }
        }
        return found
    }
#endif
