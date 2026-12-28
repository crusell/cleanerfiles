import CryptoKit
import Foundation
import VFS

/// The indexes of archives opened before, one file each: a version number, then a header and one record for each
/// entry, all preceded by their length (`protocols.md` section 9.2).
struct IndexCache: Sendable {
    /// Raise it with every change of the format or of what an index contains.
    private static let version: UInt32 = 1

    let directory: URL
    /// Entries share the text of an owner in the table but not in the file, so a small archive could fill the memory.
    var maximumSize = 512 << 20

    /// What tells one state of an archive from another.
    struct Key: Equatable {
        let path: [UInt8]
        let size: UInt64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let fileNumber: UInt64

        var fileName: String {
            var data: [UInt8] = []
            for number in [
                size, UInt64(bitPattern: modifiedSeconds), UInt64(bitPattern: modifiedNanoseconds), fileNumber,
            ] {
                data.append(number: number)
            }
            data.append(contentsOf: path)
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// nil when there is none, or none that can be used.
    func load(_ key: Key) -> IndexTable? {
        guard let data = try? Data(contentsOf: directory.appending(path: key.fileName), options: .mappedIfSafe) else {
            return nil
        }
        return data.withUnsafeBytes { bytes in
            var file = Reader(bytes)
            guard file.number(UInt32.self) == Self.version, var header = file.record(),
                let count = header.number(UInt32.self), let skipped = header.number(UInt32.self),
                let isZip = header.number(UInt8.self), let zone = header.text()
            else { return nil }
            // Local times were converted with this zone.
            let isSameZone = zone.elementsEqual(TimeZone.current.identifier.utf8)
            var table = IndexTable()
            table.reserve(Int(count))
            table.isZip = isZip == 1
            table.skippedEntries = Int(skipped)
            for _ in 0..<count {
                guard var record = file.record(), let entry = Self.entry(&record, in: table),
                    isSameZone || entry.attributes.facts.isZoneKnown,
                    (try? table.add(entry.name[...], to: entry.parent, entry.attributes)) != nil
                else { return nil }
            }
            return file.isAtEnd ? table : nil
        }
    }

    func save(_ table: IndexTable, for key: Key) throws {
        // An array, because a `Data` that grew in small steps left its memory behind.
        var file: [UInt8] = []
        file.append(number: Self.version)
        // The number of entries is known only at the end.
        let countPlace = file.count + 4
        file.appendRecord { header in
            header.append(number: UInt32(0))
            header.append(number: UInt32(table.skippedEntries))
            header.append(number: UInt8(table.isZip ? 1 : 0))
            header.append(text: Array(TimeZone.current.identifier.utf8)[...])
        }
        var count: UInt32 = 0
        // Replaced entries and what was below them are left out, so the numbers of the nodes change.
        var places = [UInt32?](repeating: nil, count: table.nodes.count)
        places[0] = 0
        for index in table.nodes.indices.dropFirst() {
            let node = table.nodes[index]
            guard !node.isReplaced, let parent = places[Int(node.parent)] else { continue }
            count += 1
            places[index] = count
            Self.append(node, of: table, parent: parent, to: &file)
            guard file.count <= maximumSize else {
                throw VFSError.other(domain: "ArchiveIndex", code: 0, message: "The index is too large to be saved")
            }
        }
        file.replace(number: count, at: countPlace)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try file.withUnsafeMutableBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            try Data(bytesNoCopy: start, count: bytes.count, deallocator: .none)
                .write(to: directory.appending(path: key.fileName), options: .atomic)
        }
    }

    // MARK: - One entry

    /// Which facts are known, and those that are true or false.
    private struct Flags: OptionSet {
        var rawValue: UInt8
        static let ordinal = Flags(rawValue: 1)
        static let size = Flags(rawValue: 2)
        static let modified = Flags(rawValue: 4)
        static let zoneKnown = Flags(rawValue: 8)
        static let mode = Flags(rawValue: 16)
        static let readable = Flags(rawValue: 32)
    }

    private static let kinds: [Entry.Kind] = [.file, .directory, .symlink, .other]

    private static func append(_ node: IndexTable.Node, of table: IndexTable, parent: UInt32, to data: inout [UInt8]) {
        let facts = node.facts
        data.appendRecord { record in
            record.append(number: parent)
            record.append(number: UInt8(kinds.firstIndex(of: facts.kind)!))
            var flags: Flags = []
            if facts.ordinal != nil { flags.insert(.ordinal) }
            if facts.size != nil { flags.insert(.size) }
            if facts.modified != nil { flags.insert(.modified) }
            if facts.isZoneKnown { flags.insert(.zoneKnown) }
            if facts.mode != nil { flags.insert(.mode) }
            if facts.isReadable { flags.insert(.readable) }
            record.append(number: flags.rawValue)
            record.append(number: facts.ordinal ?? 0)
            record.append(number: facts.size ?? 0)
            record.append(number: facts.modified ?? 0)
            record.append(number: facts.mode ?? 0)
            for text in [node.name, node.owner, node.group, node.symlink] {
                record.append(text: table.bytes(text))
            }
        }
    }

    /// nil for a record that `append` cannot have written.
    private static func entry(
        _ record: inout Reader, in table: IndexTable
    ) -> (name: [UInt8], parent: UInt32, attributes: IndexTable.Attributes)? {
        guard let parent = record.number(UInt32.self), let kind = record.number(UInt8.self),
            let flags = record.number(UInt8.self).map(Flags.init), let ordinal = record.number(UInt32.self),
            let size = record.number(UInt64.self), let modified = record.number(Int64.self),
            let mode = record.number(UInt16.self), let name = record.text(), let owner = record.text(),
            let group = record.text(), let symlink = record.text(), record.isAtEnd,
            parent < table.nodes.count, table.nodes[Int(parent)].facts.kind == .directory, kind < kinds.count,
            IndexTable.isName(name[...])
        else { return nil }
        let facts = IndexTable.Facts(
            size: flags.contains(.size) ? size : nil, modified: flags.contains(.modified) ? modified : nil,
            ordinal: flags.contains(.ordinal) ? ordinal : nil, mode: flags.contains(.mode) ? mode : nil,
            kind: kinds[Int(kind)], isZoneKnown: flags.contains(.zoneKnown), isReadable: flags.contains(.readable))
        return (name, parent, IndexTable.Attributes(facts: facts, owner: owner, group: group, symlink: symlink))
    }

    /// Reads forward and never past the end.
    private struct Reader {
        private var bytes: Slice<UnsafeRawBufferPointer>

        init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes[...] }

        var isAtEnd: Bool { bytes.isEmpty }

        private mutating func take(_ count: Int) -> UnsafeRawBufferPointer? {
            guard bytes.count >= count else { return nil }
            defer { bytes = bytes.dropFirst(count) }
            return UnsafeRawBufferPointer(rebasing: bytes.prefix(count))
        }

        mutating func number<T: FixedWidthInteger & BitwiseCopyable>(_: T.Type) -> T? {
            take(MemoryLayout<T>.size).map { T(littleEndian: $0.loadUnaligned(as: T.self)) }
        }

        mutating func record() -> Reader? {
            number(UInt32.self).flatMap { take(Int($0)) }.map(Reader.init)
        }

        mutating func text() -> [UInt8]? {
            number(UInt32.self).flatMap { take(Int($0)) }.map { [UInt8]($0) }
        }
    }
}

extension [UInt8] {
    fileprivate mutating func append(number: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: number.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func append(text: ArraySlice<UInt8>) {
        append(number: UInt32(text.count))
        append(contentsOf: text)
    }

    /// Writes the length in front of what `body` appends.
    fileprivate mutating func appendRecord(_ body: (inout [UInt8]) -> Void) {
        let start = count
        append(number: UInt32(0))
        body(&self)
        replace(number: UInt32(count - start - 4), at: start)
    }

    fileprivate mutating func replace(number: UInt32, at start: Int) {
        Swift.withUnsafeBytes(of: number.littleEndian) { replaceSubrange(start..<start + 4, with: $0) }
    }
}
