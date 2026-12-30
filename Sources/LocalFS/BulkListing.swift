#if canImport(Darwin)
    import Darwin
    import Foundation
    import VFS

    /// Lists with `getattrlistbulk`, which gives the attributes of many entries per call. Returns false, with nothing
    /// delivered, when the volume does not support it. The entries and batches are those of `listPortably`.
    func listInBulk(
        _ directory: VFSPath, willBlock: (VFSPath) -> Void, isStopped: () -> Bool, deliver: ([Entry]) -> Void
    ) throws -> Bool {
        let descriptor = try openDirectory(directory, willBlock: willBlock)
        defer { close(descriptor) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 17, alignment: 8)
        defer { buffer.deallocate() }

        /// Nil when the call is not supported, and empty at the end.
        func read() throws -> ArraySlice<BulkRecord>? {
            var request = BulkRecords.request
            let count = getattrlistbulk(descriptor, &request, buffer.baseAddress!, buffer.count, 0)
            guard count >= 0 else {
                let code = errno
                // Without permission to search the directory, its names can still be read.
                if code == ENOTSUP || code == EINVAL || code == EACCES { return nil }
                throw posixError(code, directory)
            }
            return try BulkRecords.parse(UnsafeRawBufferPointer(buffer), count: Int(count))[...]
        }

        guard var records = try read() else { return false }
        try deliverEntries(of: directory, isStopped: isStopped, deliver: deliver) {
            while let record = records.popFirst() {
                if records.isEmpty {
                    guard let next = try read() else { throw posixError(EINVAL, directory) }
                    records = next
                }
                if let item = try record.attributes
                    ?? attributes(of: record.name, in: descriptor, directory, orKnown: record.known)
                {
                    return item
                }
            }
            return nil
        }
        return true
    }

    /// One entry as `getattrlistbulk` describes it. What the file system did not return is nil.
    struct BulkRecord {
        let name: Data
        var error: UInt32 = 0
        var kind: Entry.Kind?
        var created, modified: (seconds: Int64, nanoseconds: Int32)?
        var hasBundleBit: Bool?
        var owner, group, mode, flags: UInt32?
        var isMountPoint = false
        var size: UInt64?

        /// Nil when an entry needs more than the record has. For a mount point or a firmlink, such as `/Users`, it has
        /// the attributes of the folder underneath.
        var attributes: ItemAttributes? {
            guard error == 0, !isMountPoint, kind != nil, created != nil, modified != nil, owner != nil, group != nil,
                mode != nil, let flags, flags & UInt32(SF_FIRMLINK) == 0, size != nil || kind != .file,
                hasBundleBit != nil || kind != .directory
            else { return nil }
            return known
        }

        /// What the record has, complete or not.
        var known: ItemAttributes {
            ItemAttributes(
                name: name, kind: kind ?? .other, size: size, modified: modified, created: created,
                mode: mode.map { UInt16(truncatingIfNeeded: $0) }, owner: owner, group: group, flags: flags ?? 0,
                hasBundleBit: hasBundleBit ?? false)
        }
    }

    /// The buffer of `getattrlistbulk`. A record is its length, the set of returned attributes, the error, the other
    /// returned attributes by rising bit, and the name, to which the name attribute refers.
    struct BulkRecords {
        private static let common =
            UInt32(ATTR_CMN_RETURNED_ATTRS)
            | UInt32(
                ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME | ATTR_CMN_MODTIME
                    | ATTR_CMN_FNDRINFO | ATTR_CMN_OWNERID | ATTR_CMN_GRPID | ATTR_CMN_ACCESSMASK | ATTR_CMN_FLAGS)
        private static let directory = UInt32(ATTR_DIR_MOUNTSTATUS)
        private static let file = UInt32(ATTR_FILE_DATALENGTH)

        static var request: attrlist {
            var request = attrlist()
            request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            request.commonattr = common
            request.dirattr = directory
            request.fileattr = file
            return request
        }

        /// Throws for a record that does not fit in itself or in the buffer, and never reads outside either.
        static func parse(_ buffer: UnsafeRawBufferPointer, count: Int) throws -> [BulkRecord] {
            var records: [BulkRecord] = []
            records.reserveCapacity(count)
            var rest = buffer[...]
            for _ in 0..<count {
                var start = RecordFields(bytes: rest)
                guard let length = Int(exactly: try start.next(UInt32.self)), length <= rest.count else {
                    throw malformed
                }
                records.append(try record(rest.prefix(length)))
                rest = rest.dropFirst(length)
            }
            return records
        }

        private static func record(_ bytes: Slice<UnsafeRawBufferPointer>) throws -> BulkRecord {
            var fields = RecordFields(bytes: bytes)
            _ = try fields.next(UInt32.self)  // the length
            let returned = try fields.next(attribute_set_t.self)
            // The place of what follows an attribute that was not requested is unknown.
            guard returned.commonattr & ~common == 0, returned.dirattr & ~directory == 0,
                returned.fileattr & ~file == 0, returned.volattr == 0, returned.forkattr == 0
            else { throw malformed }
            func has(_ attribute: Int32) -> Bool { returned.commonattr & UInt32(attribute) != 0 }

            let error = has(ATTR_CMN_ERROR) ? try fields.next(UInt32.self) : 0
            guard has(ATTR_CMN_NAME) else { throw malformed }
            var record = BulkRecord(name: try fields.nextName(), error: error)
            if has(ATTR_CMN_OBJTYPE) {
                record.kind =
                    switch try fields.next(UInt32.self) {
                    case VREG.rawValue: .file
                    case VDIR.rawValue: .directory
                    case VLNK.rawValue: .symlink
                    default: .other
                    }
            }
            if has(ATTR_CMN_CRTIME) { record.created = try fields.nextTime() }
            if has(ATTR_CMN_MODTIME) { record.modified = try fields.nextTime() }
            if has(ATTR_CMN_FNDRINFO) { record.hasBundleBit = hasBundleBit(try fields.next(32)) }
            if has(ATTR_CMN_OWNERID) { record.owner = try fields.next(UInt32.self) }
            if has(ATTR_CMN_GRPID) { record.group = try fields.next(UInt32.self) }
            if has(ATTR_CMN_ACCESSMASK) { record.mode = try fields.next(UInt32.self) }
            if has(ATTR_CMN_FLAGS) { record.flags = try fields.next(UInt32.self) }
            if returned.dirattr != 0 {
                record.isMountPoint = try fields.next(UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0
            }
            if returned.fileattr != 0 {
                record.size = UInt64(exactly: try fields.next(Int64.self))
            }
            return record
        }

        fileprivate static let malformed = VFSError.other(
            domain: "getattrlistbulk", code: 0, message: "malformed record")
    }

    /// Reads one record from front to back.
    struct RecordFields {
        var bytes: Slice<UnsafeRawBufferPointer>

        mutating func next(_ count: Int) throws -> Slice<UnsafeRawBufferPointer> {
            guard count <= bytes.count else { throw BulkRecords.malformed }
            defer { bytes = bytes.dropFirst(count) }
            return bytes.prefix(count)
        }

        /// The fields have an alignment of 4 only.
        mutating func next<T: BitwiseCopyable>(_ type: T.Type) throws -> T {
            UnsafeRawBufferPointer(rebasing: try next(MemoryLayout<T>.size)).loadUnaligned(as: type)
        }

        mutating func nextTime() throws -> (seconds: Int64, nanoseconds: Int32) {
            (try next(Int64.self), Int32(truncatingIfNeeded: try next(Int64.self)))
        }

        /// The offset counts from the reference itself, and the length includes the NUL.
        mutating func nextName() throws -> Data {
            let field = bytes
            let offset = Int(try next(Int32.self))
            let length = Int(try next(UInt32.self))
            guard offset >= 0, offset <= field.count, length <= field.count - offset else {
                throw BulkRecords.malformed
            }
            let name = field.dropFirst(offset).prefix(length)
            guard let end = name.firstIndex(of: 0), end > name.startIndex else { throw BulkRecords.malformed }
            return Data(name[..<end])
        }
    }
#endif
