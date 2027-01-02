/// Archives that no ordinary tool makes, built in code. Nothing is checked in.

/// An entry that every format here can hold. Any name is taken as it is, also one that leads out, and may come twice.
/// A hard link is only in tar: `ustar(_:type:link:)` with the type "1".
struct HostileEntry: Sendable {
    enum Kind { case file, folder, link }

    var name: String
    var kind: Kind
    /// What is stored: the content of a file, the target of a link, nothing for a folder.
    var content: [UInt8]
    /// The Unix permissions.
    var mode: Int

    static func file(_ name: String, _ content: [UInt8] = [], mode: Int = 0o644) -> Self {
        Self(name: name, kind: .file, content: content, mode: mode)
    }

    static func folder(_ name: String, mode: Int = 0o755) -> Self {
        Self(name: name, kind: .folder, content: [], mode: mode)
    }

    static func link(_ name: String, to target: String) -> Self {
        Self(name: name, kind: .link, content: Array(target.utf8), mode: 0o755)
    }

    /// The mode with the bits of the file type.
    fileprivate var unixMode: Int {
        switch kind {
        case .file: 0o100000 | mode
        case .folder: 0o040000 | mode
        case .link: 0o120000 | mode
        }
    }
}

enum HostileFormat: CaseIterable, Sendable { case zip, tar, sevenZip }

/// The entries as an archive, in their order. In a tar no name and no link target is longer than 100 bytes.
func hostileArchive(_ entries: [HostileEntry], as format: HostileFormat) -> [UInt8] {
    switch format {
    case .zip:
        zip(
            entries.map { entry in
                var result = ZipEntry(entry.kind == .folder ? entry.name + "/" : entry.name, mode: entry.unixMode)
                result.content = entry.content
                return result
            })
    case .tar:
        tar(
            Array(
                entries.map { entry in
                    switch entry.kind {
                    case .file: ustar(entry.name, content: entry.content, mode: entry.mode)
                    case .folder: ustar(entry.name, type: "5", mode: entry.mode)
                    case .link:
                        ustar(
                            entry.name, type: "2", link: String(decoding: entry.content, as: UTF8.self),
                            mode: entry.mode)
                    }
                }.joined()))
    case .sevenZip:
        sevenZipStored(entries)
    }
}

// MARK: - 7z

/// A number of 7z: one byte when it is below 128, otherwise a marker and eight bytes.
private func number(_ value: Int) -> [UInt8] { value < 128 ? [UInt8(value)] : [0xFF] + little(value, 8) }

/// One bit for each value, the first in the highest bit of the first byte.
private func bits(_ values: [Bool]) -> [UInt8] {
    var result = [UInt8](repeating: 0, count: (values.count + 7) / 8)
    for (index, value) in values.enumerated() where value { result[index / 8] |= 0x80 >> (index % 8) }
    return result
}

/// A 7z without compression. Each entry with content has a folder of its own with the Copy coder. A link is what 7-Zip
/// makes of it: a file with the Unix mode of a link, whose content is the target.
private func sevenZipStored(_ entries: [HostileEntry]) -> [UInt8] {
    let stored = entries.map(\.content).filter { !$0.isEmpty }
    let packed = Array(stored.joined())
    var header: [UInt8] = [0x01]  // The header.
    if !stored.isEmpty {
        let sizes = stored.flatMap { number($0.count) }
        header += [0x04]  // The streams: where the packed ones are and their sizes.
        header += [0x06] + number(0) + number(stored.count) + [0x09] + sizes + [0x00]
        // The folders, each of one coder, which has an id of one byte, 0 for Copy; then the unpacked sizes.
        header += [0x07, 0x0B] + number(stored.count) + [0x00]
        header += Array(repeating: [1, 0x01, 0x00], count: stored.count).joined()
        header += [0x0C] + sizes + [0x00]
        // One stream in each folder, with its CRC.
        header += [0x08, 0x0A, 0x01] + stored.flatMap { little(Int(crc32($0)), 4) } + [0x00]
        header += [0x00]
    }
    func property(_ id: UInt8, _ data: [UInt8]) -> [UInt8] { [id] + number(data.count) + data }
    header += [0x05] + number(entries.count)  // The files.
    let isEmpty = entries.map(\.content.isEmpty)
    if isEmpty.contains(true) {
        header += property(0x0E, bits(isEmpty))  // Without a stream: a folder, unless the next says it is a file.
        header += property(0x0F, bits(entries.filter(\.content.isEmpty).map { $0.kind != .folder }))
    }
    // The names in UTF-16, each ended by a zero.
    let names = entries.flatMap { entry in (Array(entry.name.utf16) + [0]).flatMap { little(Int($0), 2) } }
    header += property(0x11, [0x00] + names)
    // For all files, here: the Windows attributes, with the Unix mode in the upper half.
    let attributes = entries.flatMap { little($0.unixMode << 16 | 0x8000 | ($0.kind == .folder ? 0x10 : 0x20), 4) }
    header += property(0x15, [0x01, 0x00] + attributes)
    header += [0x00, 0x00]  // The end of the files and of the header.
    let start = little(packed.count, 8) + little(header.count, 8) + little(Int(crc32(header)), 4)
    return [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4] + little(Int(crc32(start)), 4) + start + packed + header
}

// MARK: - The entry that claims another size

/// Writes bits as deflate has them: from the lowest bit of each byte.
private struct BitWriter {
    private(set) var bytes: [UInt8] = []
    /// How many bits of the last byte are taken, 0 when it is full.
    private var used = 0

    /// A number, with its lowest bit first.
    mutating func put(_ value: Int, _ count: Int) {
        for bit in 0..<count {
            if used == 0 { bytes.append(0) }
            bytes[bytes.count - 1] |= UInt8(value >> bit & 1) << used
            used = (used + 1) % 8
        }
    }

    /// A Huffman code, which goes with its highest bit first.
    mutating func code(_ value: Int, _ count: Int) {
        for bit in (0..<count).reversed() { put(value >> bit & 1, 1) }
    }

    /// Many zero bits.
    mutating func zeros(_ count: Int) {
        let first = min((8 - used) % 8, count)
        put(0, first)
        bytes += [UInt8](repeating: 0, count: (count - first) / 8)
        put(0, (count - first) % 8)
    }
}

/// A deflate stream of 4 GiB of zeros in 4 MB: one dynamic block in which a repeat of 258 bytes takes two zero bits.
let fourGiBOfZeros: [UInt8] = {
    // 16 literal zeros and 16,647,160 repeats of 258 bytes at distance 1 are 1 << 32 bytes.
    let literals = 16
    let repeats = 16_647_160
    var out = BitWriter()
    out.put(1, 1)  // The last block.
    out.put(2, 2)  // With its own codes.
    out.put(286 - 257, 5)  // Literals and lengths up to 285, which is the length 258.
    out.put(1 - 1, 5)  // One distance.
    out.put(18 - 4, 4)
    // The code of the code lengths, in the order of the format: 0, 1, 2 and 18 ("zeros follow") take two bits each.
    for symbol in [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1] {
        out.put([0, 1, 2, 18].contains(symbol) ? 2 : 0, 3)
    }
    let (length1, length2, zeroRun) = (0b01, 0b10, 0b11)
    func skip(_ count: Int) {
        out.code(zeroRun, 2)
        out.put(count - 11, 7)
    }
    // Lengths: literal 0 two bits, 256 (the end) two, 285 one, distance 0 one. So the codes are 285 = 0, 0 = 10 and
    // 256 = 11, and the distance is 0.
    out.code(length2, 2)
    skip(138)
    skip(117)
    out.code(length2, 2)
    skip(28)
    out.code(length1, 2)
    out.code(length1, 2)
    for _ in 0..<literals { out.code(0b10, 2) }
    out.zeros(2 * repeats)
    out.code(0b11, 2)
    return out.bytes
}()

/// A zip with one file, `bomb`, which unpacks to 4 GiB while both headers say 1,024 bytes. The CRC is that of 1,024
/// zeros, so that it fits what is claimed.
let forgedSizeZip: [UInt8] = {
    let name = "bomb"
    var result = zip([ZipEntry(name, content: fourGiBOfZeros, declaredSize: 1024)])
    let crc = little(Int(crc32([UInt8](repeating: 0, count: 1024))), 4)
    // `zip` stored the stream as it is. Both headers get the method of deflate and the CRC.
    let central = 30 + name.utf8.count + fourGiBOfZeros.count
    for (method, check) in [(8, 14), (central + 10, central + 16)] {
        result[method] = 8
        result.replaceSubrange(check..<check + 4, with: crc)
    }
    return result
}()
