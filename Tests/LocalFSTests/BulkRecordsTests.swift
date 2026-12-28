#if canImport(Darwin)
    import Darwin
    import Foundation
    import Testing
    import VFS

    @testable import LocalFS

    @Suite(.tags(.unit, .local))
    struct Unit_Local_BulkRecords {
        @Test func everyAttributeIsRead() throws {
            var folder = Sample(name: "folder")
            folder.type = VDIR.rawValue
            folder.finderInfo?[8] = 0x20
            folder.size = nil
            let records = try parse(Sample(name: "a.txt").bytes + folder.bytes, count: 2)
            #expect(records.map(\.name) == [Data("a.txt".utf8), Data("folder".utf8)])

            let file = try #require(records[0].attributes)
            #expect(file.name == Data("a.txt".utf8))
            #expect(file.kind == .file)
            #expect(file.size == 5_000_000_000)
            #expect(file.created?.seconds == 50)
            #expect(file.created?.nanoseconds == 456)
            #expect(file.modified?.seconds == 100)
            #expect(file.modified?.nanoseconds == 123)
            #expect(file.owner == 501)
            #expect(file.group == 20)
            #expect(file.mode == 0o644)
            #expect(file.flags == UInt32(UF_HIDDEN))
            #expect(!file.hasBundleBit)

            let directory = try #require(records[1].attributes)
            #expect(directory.kind == .directory)
            #expect(directory.size == nil)
            #expect(directory.hasBundleBit)
        }

        @Test(
            arguments: [
                (VREG, .file), (VDIR, .directory), (VLNK, .symlink), (VFIFO, .other), (VCHR, .other),
            ] as [(vtype, Entry.Kind)])
        func theObjectTypeGivesTheKind(_ type: vtype, _ kind: Entry.Kind) throws {
            var sample = Sample(name: "a")
            sample.type = type.rawValue
            #expect(try parse(sample.bytes).first?.attributes?.kind == kind)
        }

        @Test func aNameThatIsNotUTF8KeepsItsBytes() throws {
            let raw = Data([0x61, 0xFF, 0x62])
            #expect(try parse(Sample(name: raw).bytes).map(\.name) == [raw])
        }

        /// What follows a missing attribute moves up, and the item has to be asked for with `fstatat`.
        @Test(
            arguments: [
                \Sample.type, \.owner, \.group, \.mode, \.flags,
            ] as [WritableKeyPath<Sample, UInt32?> & Sendable])
        func aMissingAttributeIsNotInvented(_ attribute: WritableKeyPath<Sample, UInt32?> & Sendable) throws {
            var sample = Sample(name: "a")
            sample[keyPath: attribute] = nil
            let record = try #require(try parse(sample.bytes).first)
            #expect(record.name == Data("a".utf8))
            #expect(record.size == 5_000_000_000)
            #expect(record.attributes == nil)
        }

        @Test func aMissingTimeOrSizeIsNotInvented() throws {
            var samples = [Sample](repeating: Sample(name: "a"), count: 3)
            samples[0].created = nil
            samples[1].modified = nil
            samples[2].size = nil
            for sample in samples {
                #expect(try parse(sample.bytes).first?.attributes == nil)
            }
        }

        /// The attributes are those of the folder underneath, not those that `stat` gives.
        @Test func aMountPointOrFirmlinkIsAskedForAgain() throws {
            var sample = Sample(name: "a")
            sample.type = VDIR.rawValue
            sample.size = nil
            sample.mountStatus = 0
            #expect(try parse(sample.bytes).first?.attributes != nil)
            sample.mountStatus = UInt32(DIR_MNTSTATUS_MNTPOINT)
            let mountPoint = try #require(try parse(sample.bytes).first)
            #expect(mountPoint.attributes == nil)
            #expect(mountPoint.known.kind == .directory)  // shown when the volume does not answer
            #expect(mountPoint.known.mode != nil)
            sample.mountStatus = 0
            sample.flags = UInt32(SF_FIRMLINK)
            #expect(try parse(sample.bytes).first?.attributes == nil)
        }

        /// Only a directory can be a package.
        @Test func onlyADirectoryNeedsItsFinderInfo() throws {
            var sample = Sample(name: "a")
            sample.finderInfo = nil
            #expect(try parse(sample.bytes).first?.attributes != nil)
            sample.type = VDIR.rawValue
            #expect(try parse(sample.bytes).first?.attributes == nil)
        }

        @Test func aRecordWithAnErrorHasOnlyItsName() throws {
            var sample = Sample(name: "a", isEmpty: true)
            sample.error = UInt32(EIO)
            let records = try parse(sample.bytes + Sample(name: "b").bytes, count: 2)
            #expect(records.map(\.name) == [Data("a".utf8), Data("b".utf8)])
            #expect(records[0].error == UInt32(EIO))
            #expect(records[0].attributes == nil)
            #expect(records[1].attributes != nil)

            var complete = Sample(name: "a")
            complete.error = UInt32(EIO)
            #expect(try parse(complete.bytes).first?.attributes == nil)
            complete.error = 0
            #expect(try parse(complete.bytes).first?.attributes != nil)
        }

        @Test func everyTruncationThrows() throws {
            let bytes = Sample(name: "name").bytes
            for count in 0..<bytes.count {
                #expect(throws: VFSError.self) { try parse(bytes.prefix(count)) }
            }
            #expect(throws: VFSError.self) { try parse(bytes, count: 2) }
            #expect(try parse(Data(), count: 0).isEmpty)
        }

        /// The record says that it ends inside its own attributes.
        @Test func aLengthThatIsTooShortThrows() throws {
            var bytes = Sample(name: "name").bytes
            for length in 0..<UInt32(124) {
                bytes.set(length, at: 0)
                #expect(throws: VFSError.self) { try parse(bytes) }
            }
        }

        @Test(arguments: [-1000, -1, 1000, Int32.max, .min])
        func aNameOutsideItsRecordThrows(_ offset: Int32) throws {
            var bytes = Sample(name: "name").bytes
            bytes.set(offset, at: Sample.nameReference)
            #expect(throws: VFSError.self) { try parse(bytes) }
        }

        @Test(arguments: [0, 1000, UInt32.max])
        func aNameLengthThatCannotBeThrows(_ length: UInt32) throws {
            // The second record gives room for a name that is too long for the first.
            var bytes = Sample(name: "name").bytes + Sample(name: String(repeating: "x", count: 1000)).bytes
            bytes.set(length, at: Sample.nameReference + 4)
            #expect(throws: VFSError.self) { try parse(bytes, count: 2) }
        }

        @Test func aNameWithoutItsEndOrWithoutBytesThrows() throws {
            var bytes = Sample(name: "name").bytes
            bytes.set(UInt32(4), at: Sample.nameReference + 4)
            #expect(throws: VFSError.self) { try parse(bytes) }
            #expect(throws: VFSError.self) { try parse(Sample(name: "").bytes) }
        }

        /// The place of everything after an unknown attribute is unknown too.
        @Test func anAttributeThatWasNotRequestedThrows() throws {
            for set in 0..<5 {
                var bytes = Sample(name: "name").bytes
                let position = 4 + 4 * set
                bytes.set(bytes.value(at: position) | UInt32(ATTR_CMN_DEVID), at: position)
                #expect(throws: VFSError.self) { try parse(bytes) }
            }
        }

        @Test func aRecordWithoutANameThrows() throws {
            var bytes = Sample(name: "name").bytes
            bytes.set(bytes.value(at: 4) & ~UInt32(ATTR_CMN_NAME), at: 4)
            #expect(throws: VFSError.self) { try parse(bytes) }
        }

        @Test func aNegativeSizeIsUnknown() throws {
            var sample = Sample(name: "a")
            sample.size = -1
            #expect(try parse(sample.bytes).first?.known.size == nil)
        }

        /// Any result will do, as long as the guard page of `parse` is not touched.
        @Test func damagedRecordsNeverLeadOutsideTheBuffer() throws {
            let bytes = Sample(name: "one").bytes + Sample(name: "two").bytes
            for position in bytes.indices {
                for value: UInt8 in [0, 1, 0x7F, 0x80, 0xFF] {
                    var damaged = bytes
                    damaged[position] = value
                    _ = try? parse(damaged, count: 2)
                }
            }
        }
    }

    /// Parses bytes that end where a page begins that cannot be read, so that reading past them crashes.
    private func parse(_ bytes: Data, count: Int = 1) throws -> [BulkRecord] {
        let page = Int(getpagesize())
        let memory = try #require(mmap(nil, 2 * page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0))
        try #require(memory != MAP_FAILED && bytes.count <= page)
        defer { munmap(memory, 2 * page) }
        try #require(mprotect(memory + page, page, PROT_NONE) == 0)
        let buffer = UnsafeMutableRawBufferPointer(start: memory + page - bytes.count, count: bytes.count)
        buffer.copyBytes(from: bytes)
        return try BulkRecords.parse(UnsafeRawBufferPointer(buffer), count: count)
    }

    /// One record as the kernel packs it: length, returned attributes, error, the others by rising bit, the name.
    struct Sample {
        static let nameReference = 24  // in a record without an error

        var name: Data
        var error: UInt32?
        var type, owner, group, mode, flags, mountStatus: UInt32?
        var created, modified: (Int64, Int64)?
        var finderInfo: Data?
        var size: Int64?

        init(name: String) { self.init(name: Data(name.utf8)) }

        init(name: String, isEmpty: Bool) {
            self.init(name: Data(name.utf8), isEmpty: isEmpty)
        }

        init(name: Data, isEmpty: Bool = false) {
            self.name = name
            guard !isEmpty else { return }
            type = VREG.rawValue
            created = (50, 456)
            modified = (100, 123)
            finderInfo = Data(count: 32)
            owner = 501
            group = 20
            mode = 0o644
            flags = UInt32(UF_HIDDEN)
            size = 5_000_000_000
        }

        var bytes: Data {
            var common = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_NAME)
            var directory: UInt32 = 0
            var file: UInt32 = 0
            var fields = Data()
            func add(_ value: some Any, _ attribute: Int32) {
                common |= UInt32(attribute)
                withUnsafeBytes(of: value) { fields.append(contentsOf: $0) }
            }
            if let error { add(error, ATTR_CMN_ERROR) }
            let reference = fields.count
            add((Int32(0), UInt32(name.count + 1)), ATTR_CMN_NAME)
            if let type { add(type, ATTR_CMN_OBJTYPE) }
            if let created { add(created, ATTR_CMN_CRTIME) }
            if let modified { add(modified, ATTR_CMN_MODTIME) }
            if let finderInfo {
                common |= UInt32(ATTR_CMN_FNDRINFO)
                fields += finderInfo
            }
            if let owner { add(owner, ATTR_CMN_OWNERID) }
            if let group { add(group, ATTR_CMN_GRPID) }
            if let mode { add(mode, ATTR_CMN_ACCESSMASK) }
            if let flags { add(flags, ATTR_CMN_FLAGS) }
            if let mountStatus {
                directory = UInt32(ATTR_DIR_MOUNTSTATUS)
                withUnsafeBytes(of: mountStatus) { fields.append(contentsOf: $0) }
            }
            if let size {
                file = UInt32(ATTR_FILE_DATALENGTH)
                withUnsafeBytes(of: size) { fields.append(contentsOf: $0) }
            }
            fields.set(Int32(fields.count - reference), at: reference)
            fields += name + [0]

            var record = Data(count: 24)
            record.set(common, at: 4)
            record.set(directory, at: 12)
            record.set(file, at: 16)
            record += fields
            record += Data(count: (8 - record.count % 8) % 8)
            record.set(UInt32(record.count), at: 0)
            return record
        }
    }

    extension Data {
        fileprivate mutating func set(_ value: some FixedWidthInteger, at position: Int) {
            Swift.withUnsafeBytes(of: value) { replaceSubrange(position..<position + $0.count, with: $0) }
        }

        fileprivate func value(at position: Int) -> UInt32 {
            withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position, as: UInt32.self) }
        }
    }
#endif
