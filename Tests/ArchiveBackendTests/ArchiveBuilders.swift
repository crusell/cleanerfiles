import Foundation
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

func little(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// An empty stored file in a zip. The DOS time is 2020-06-01 12:00:02.
struct ZipEntry {
    var name: [UInt8]
    /// Bit 11: the name is UTF-8.
    var isFlagged = false
    var extra: [UInt8] = []
    var mode = 0o100644

    init(_ name: String, extra: [UInt8] = [], mode: Int = 0o100644) {
        self.init(bytes: Array(name.utf8), extra: extra)
        self.mode = mode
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

func zip(_ entries: [ZipEntry]) -> [UInt8] {
    var locals: [UInt8] = []
    var central: [UInt8] = []
    for entry in entries {
        // Version needed, flags, method, time, date, CRC, both sizes, name and extra length.
        var fields = little(20, 2) + little(entry.isFlagged ? 0x0800 : 0, 2) + little(0, 2)
        fields += little(12 << 11 | 1, 2) + little(40 << 9 | 6 << 5 | 1, 2) + little(0, 12)
        fields += little(entry.name.count, 2) + little(entry.extra.count, 2)
        // Version made by (Unix); then comment length, disk, both attributes and the offset of the local header.
        central += little(0x0201_4B50, 4) + little(3 << 8 | 20, 2) + fields + little(0, 6)
        central += little(entry.mode << 16, 4) + little(locals.count, 4) + entry.name + entry.extra
        locals += little(0x0403_4B50, 4) + fields + entry.name + entry.extra
    }
    let end =
        little(0x0605_4B50, 4) + little(0, 4) + little(entries.count, 2) + little(entries.count, 2)
        + little(central.count, 4) + little(locals.count, 4) + little(0, 2)
    return locals + central + end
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
