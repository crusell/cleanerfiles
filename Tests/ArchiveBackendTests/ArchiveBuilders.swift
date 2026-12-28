import Foundation
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

func little(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// A file in a zip, stored and empty by default. The DOS time is 2020-06-01 12:00:02.
struct ZipEntry {
    var name: [UInt8]
    var content: [UInt8] = []
    /// What the headers say, when it is not the truth.
    var declaredSize: Int?
    var isDeflated = false
    /// Encrypts the content with ZipCrypto.
    var password: String?
    /// Bit 11: the name is UTF-8.
    var isFlagged = false
    var extra: [UInt8] = []
    var mode = 0o100644

    init(_ name: String, extra: [UInt8] = [], mode: Int = 0o100644) {
        self.init(bytes: Array(name.utf8), extra: extra)
        self.mode = mode
    }

    init(_ name: String, content: [UInt8], declaredSize: Int? = nil, password: String? = nil, isDeflated: Bool = false)
    {
        self.init(name)
        self.content = content
        self.declaredSize = declaredSize
        self.password = password
        self.isDeflated = isDeflated
    }

    init(bytes: [UInt8], isFlagged: Bool = false, extra: [UInt8] = []) {
        name = bytes
        self.isFlagged = isFlagged
        self.extra = extra
    }

    /// The extended timestamp field with a modification time.
    static func extendedTime(_ seconds: Int) -> [UInt8] {
        little(0x5455, 2) + little(5, 2) + [1] + little(seconds, 4)
    }
}

private let crcTable = (0..<256).map { index in
    (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 0 ? value >> 1 : value >> 1 ^ 0xEDB8_8320 }
}

/// One byte of the CRC-32 of zip.
private func crc(_ value: UInt32, _ byte: UInt8) -> UInt32 { value >> 8 ^ crcTable[Int(UInt8(value & 0xFF) ^ byte)] }

func crc32(_ bytes: [UInt8]) -> UInt32 {
    var value = ~UInt32(0)
    for byte in bytes { value = crc(value, byte) }
    return ~value
}

/// The traditional encryption of zip.
struct ZipCrypto {
    private var keys: (UInt32, UInt32, UInt32) = (0x1234_5678, 0x2345_6789, 0x3456_7890)

    init(_ password: String) {
        for byte in password.utf8 { update(byte) }
    }

    private mutating func update(_ byte: UInt8) {
        keys.0 = crc(keys.0, byte)
        keys.1 = (keys.1 &+ keys.0 & 0xFF) &* 134_775_813 &+ 1
        keys.2 = crc(keys.2, UInt8(keys.1 >> 24))
    }

    private var mask: UInt8 {
        let key = (keys.2 | 2) & 0xFFFF
        return UInt8(truncatingIfNeeded: (key &* (key ^ 1)) >> 8)
    }

    mutating func encrypt(_ byte: UInt8) -> UInt8 {
        defer { update(byte) }
        return byte ^ mask
    }

    mutating func decrypt(_ byte: UInt8) -> UInt8 {
        let plain = byte ^ mask
        update(plain)
        return plain
    }
}

/// The method of zip and gzip.
func deflated(_ bytes: [UInt8]) -> [UInt8] {
    [UInt8](try! (Data(bytes) as NSData).compressed(using: .zlib) as Data)
}

func zip(_ entries: [ZipEntry]) -> [UInt8] {
    var locals: [UInt8] = []
    var central: [UInt8] = []
    for entry in entries {
        let crc = Int(crc32(entry.content))
        var data = entry.isDeflated ? deflated(entry.content) : entry.content
        if let password = entry.password {
            // Twelve bytes go before the content; the last one lets a reader check the password.
            var cipher = ZipCrypto(password)
            data = ([UInt8](repeating: 0, count: 11) + [UInt8(crc >> 24)] + data).map { cipher.encrypt($0) }
        }
        // Version needed, flags, method, time, date, CRC, both sizes, name and extra length.
        let flags = (entry.isFlagged ? 0x0800 : 0) | (entry.password == nil ? 0 : 1)
        var fields = little(20, 2) + little(flags, 2) + little(entry.isDeflated ? 8 : 0, 2)
        fields += little(12 << 11 | 1, 2) + little(40 << 9 | 6 << 5 | 1, 2)
        fields += little(crc, 4) + little(data.count, 4) + little(entry.declaredSize ?? entry.content.count, 4)
        fields += little(entry.name.count, 2) + little(entry.extra.count, 2)
        // Version made by (Unix); then comment length, disk, both attributes and the offset of the local header.
        central += little(0x0201_4B50, 4) + little(3 << 8 | 20, 2) + fields + little(0, 6)
        central += little(entry.mode << 16, 4) + little(locals.count, 4) + entry.name + entry.extra
        locals += little(0x0403_4B50, 4) + fields + entry.name + entry.extra + data
    }
    let end =
        little(0x0605_4B50, 4) + little(0, 4) + little(entries.count, 2) + little(entries.count, 2)
        + little(central.count, 4) + little(locals.count, 4) + little(0, 2)
    return locals + central + end
}

/// One gzip member, with the bytes as they are or deflated.
func gzip(_ bytes: [UInt8], isDeflated: Bool = false) -> [UInt8] {
    var blocks: [UInt8] = []
    for start in stride(from: 0, to: bytes.count, by: 65_535) {
        let part = bytes[start..<min(start + 65_535, bytes.count)]
        let isLast = part.endIndex == bytes.count
        blocks += [isLast ? 1 : 0] + little(part.count, 2) + little(~part.count, 2) + part
    }
    return [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3] + (isDeflated ? deflated(bytes) : blocks) + little(Int(crc32(bytes)), 4)
        + little(bytes.count, 4)
}

/// A 7z whose content is encrypted: 16 bytes and a header.
func encrypted7z(header: [UInt8]) -> [UInt8] {
    let start = little(16, 8) + little(header.count, 8) + little(Int(crc32(header)), 4)
    return [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4] + little(Int(crc32(start)), 4) + start
        + Array(repeating: 0xAA, count: 16) + header
}

func decoded(_ base64: String) -> [UInt8] {
    [UInt8](Data(base64Encoded: base64, options: .ignoreUnknownCharacters)!)
}

/// One ustar header block and its content, padded to whole blocks. `size` is for content that follows elsewhere.
func ustar(
    _ name: String, type: Character = "0", content: [UInt8] = [], link: String = "", mode: Int = 0o644,
    modified: Int = 0, size: Int? = nil
) -> [UInt8] {
    ustar(Array(name.utf8), type: type, content: content, link: link, mode: mode, modified: modified, size: size)
}

func ustar(
    _ name: [UInt8], type: Character = "0", content: [UInt8] = [], link: String = "", mode: Int = 0o644,
    modified: Int = 0, size: Int? = nil
) -> [UInt8] {
    var header = [UInt8](repeating: 0, count: 512)
    func put(_ bytes: [UInt8], at offset: Int) {
        header.replaceSubrange(offset..<offset + bytes.count, with: bytes)
    }
    func octal(_ value: Int, digits: Int) -> [UInt8] {
        let text = String(value, radix: 8)
        return Array((String(repeating: "0", count: digits - text.count) + text).utf8)
    }
    put(name, at: 0)
    put(octal(mode, digits: 7), at: 100)
    put(octal(size ?? content.count, digits: 11), at: 124)
    put(octal(modified, digits: 11), at: 136)
    put(Array(repeating: 0x20, count: 8), at: 148)  // The checksum counts its own field as spaces.
    put(Array(String(type).utf8), at: 156)
    put(Array(link.utf8), at: 157)
    put(Array("ustar\u{0}00".utf8), at: 257)
    put(octal(header.reduce(0) { $0 + Int($1) }, digits: 6) + [0, 0x20], at: 148)
    return header + content + [UInt8](repeating: 0, count: (512 - content.count % 512) % 512)
}

func tar(_ blocks: [UInt8]...) -> [UInt8] { blocks.joined() + [UInt8](repeating: 0, count: 1024) }

extension ArchiveInput {
    init(_ bytes: [UInt8]) {
        self.init(size: UInt64(bytes.count)) { offset, buffer in
            guard offset < UInt64(bytes.count) else { return 0 }
            let rest = bytes[Int(offset)...].prefix(buffer.count)
            buffer.copyBytes(from: rest)
            return rest.count
        }
    }
}

func index(_ archive: [UInt8]) throws -> ArchiveIndex {
    let index = ArchiveIndex()
    try index.build(from: ArchiveInput(archive))
    return index
}

extension ArchiveIndexer {
    func fill(
        _ index: ArchiveIndex, from container: VFSPath, onBatch: @escaping @Sendable () -> Void = {}
    ) async throws {
        try await ArchiveQueue().run { isCancelled in
            let file = try ArchiveFile(container)
            try fill(index, from: file, file.key(), onBatch: onBatch, isCancelled: isCancelled)
        }
    }
}

func path(_ text: String) throws -> VFSPath {
    try DiskFileSystem.path("/" + text)
}

extension ArchiveIndex {
    /// Every entry below a folder with its path, in the order of the index.
    func tree(_ folder: String = "") throws -> [(path: String, entry: Entry)] {
        try #require(children(of: path(folder), after: nil, limit: .max)).flatMap { child in
            let name = folder.isEmpty ? child.entry.name.display : folder + "/" + child.entry.name.display
            return [(name, child.entry)] + (child.entry.kind == .directory ? try tree(name) : [])
        }
    }

    func paths() throws -> [String] { try tree().map(\.path) }
}
