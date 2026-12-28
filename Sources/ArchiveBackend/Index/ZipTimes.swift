/// The times in the extra fields of a zip's directory. libarchive returns one time for each entry and does not say
/// whether it is one of these, which are UTC, or the local time that every entry has.
struct ZipTimes {
    /// In the order in which libarchive returns the entries.
    private var times: [Int64?] = []

    /// Whether the time that libarchive returned for an entry comes from an extra field.
    func isExtended(_ time: Int64, at ordinal: Int) -> Bool {
        times.indices.contains(ordinal) && times[ordinal] == time
    }

    /// Empty when the directory cannot be read.
    init(_ input: ArchiveInput) throws {
        guard let directory = try Self.directory(of: input) else { return }
        var entries: [(header: UInt64, time: Int64?)] = []
        var window = Window(input, from: directory)
        while entries.count < IndexTable.maximumEntries, let fixed = try window.take(46),
            fixed.number(0, 4) == 0x0201_4B50
        {
            let (name, extra, comment) = (Int(fixed.number(28, 2)), Int(fixed.number(30, 2)), Int(fixed.number(32, 2)))
            var header = fixed.number(42, 4)
            guard let rest = try window.take(name + extra + comment) else { break }
            let fields = Fields(rest.dropFirst(name).prefix(extra))
            if header == 0xFFFF_FFFF, let large = fields.last(0x0001) {
                // The sizes come first, each only when it is needed.
                let offset = [20, 24].count { fixed.number($0, 4) == 0xFFFF_FFFF } * 8
                if large.count >= offset + 8 { header = large.number(offset, 8) }
            }
            entries.append((header, fields.time))
        }
        entries.sort { $0.header < $1.header }
        times = entries.map(\.time)
    }

    /// Where the directory starts.
    private static func directory(of input: ArchiveInput) throws -> UInt64? {
        // The last record has 22 bytes and a comment of at most 65,535. A zip64 locator of 20 bytes can precede it.
        let start = input.size - min(input.size, 20 + 22 + 65_535)
        var window = Window(input, from: start)
        guard let tail = try window.take(Int(input.size - start)), tail.count >= 22 else { return nil }
        for end in (0...tail.count - 22).reversed() where tail.number(end, 4) == 0x0605_4B50 {
            if end >= 20, tail.number(end - 20, 4) == 0x0706_4B50 {
                window = Window(input, from: tail.number(end - 12, 8))
                guard let large = try window.take(56), large.number(0, 4) == 0x0606_4B50 else { return nil }
                return large.number(48, 8)
            }
            // Counted back from the end, because other data can precede the archive.
            let size = tail.number(end + 12, 4)
            let position = start + UInt64(end)
            return size <= position ? position - size : nil
        }
        return nil
    }

    /// The extra fields of one entry.
    private struct Fields {
        private var all: [(id: UInt64, value: ArraySlice<UInt8>)] = []

        init(_ bytes: ArraySlice<UInt8>) {
            var rest = bytes
            while rest.count >= 4 {
                let count = Int(rest.number(2, 2))
                all.append((rest.number(0, 2), rest.dropFirst(4).prefix(count)))
                rest = rest.dropFirst(4 + count)
            }
        }

        func last(_ id: UInt64) -> ArraySlice<UInt8>? { all.last { $0.id == id }?.value }

        /// The modification time. As in libarchive the last field counts.
        var time: Int64? {
            for (id, value) in all.reversed() {
                switch id {
                case 0x5455 where value.count >= 5 && value.number(0, 1) & 1 != 0:  // Extended timestamp
                    return Int64(Int32(truncatingIfNeeded: value.number(1, 4)))
                case 0x5855 where value.count >= 8:  // Info-ZIP Unix, old
                    return Int64(Int32(truncatingIfNeeded: value.number(4, 4)))
                case 0x000A where value.count >= 16 && value.number(4, 2) == 1:  // NTFS, in 100 ns since 1601
                    return Int64(value.number(8, 8) / 10_000_000) - 11_644_473_600
                default: continue
                }
            }
            return nil
        }
    }

    /// Reads forward in large pieces.
    private struct Window {
        private let input: ArchiveInput
        private var offset: UInt64
        private var bytes: ArraySlice<UInt8> = []

        init(_ input: ArchiveInput, from offset: UInt64) {
            self.input = input
            self.offset = offset
        }

        /// The next `count` bytes, or nil when there are fewer.
        mutating func take(_ count: Int) throws -> ArraySlice<UInt8>? {
            while bytes.count < count {
                guard offset < input.size else { return nil }
                let piece = try [UInt8](unsafeUninitializedCapacity: 256 * 1024) { buffer, filled in
                    filled = try input.read(offset, UnsafeMutableRawBufferPointer(buffer))
                }
                if piece.isEmpty { return nil }
                offset += UInt64(piece.count)
                bytes = bytes + piece
            }
            defer { bytes = bytes.dropFirst(count) }
            return bytes.prefix(count)
        }
    }
}

extension ArraySlice<UInt8> {
    /// A little-endian number at a distance from the start. The bytes must be there.
    func number(_ distance: Int, _ count: Int) -> UInt64 {
        (0..<count).reduce(0) { $0 | UInt64(self[startIndex + distance + $1]) << (8 * $1) }
    }
}
