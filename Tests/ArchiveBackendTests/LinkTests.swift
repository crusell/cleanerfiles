import Foundation
import Testing
import VFS

@testable import ArchiveBackend

/// `Rä` composed (NFC) and decomposed (NFD) in UTF-8, and in ISO 8859-1.
private let composed: [UInt8] = [0x52, 0xC3, 0xA4]
private let decomposed: [UInt8] = [0x52, 0x61, 0xCC, 0x88]
private let latin1: [UInt8] = [0x52, 0xE4]

private func little(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

/// A zip with one empty stored file whose name is flagged as UTF-8 (bit 11).
private func zip(_ name: [UInt8]) -> [UInt8] {
    // Version needed, flags, method, time, date (1980-01-01), CRC, both sizes, name and extra length.
    var fields = little(20, 2) + little(0x0800, 2) + little(0, 4)
    fields += little(0x21, 2) + little(0, 12) + little(name.count, 2) + little(0, 2)
    let local = little(0x0403_4B50, 4) + fields + name
    // Version made by; then comment length, disk, both attributes and the offset of the local header.
    let central = little(0x0201_4B50, 4) + little(20, 2) + fields + little(0, 14) + name
    let end =
        little(0x0605_4B50, 4) + little(0, 4) + little(1, 2) + little(1, 2)
        + little(central.count, 4) + little(local.count, 4) + little(0, 2)
    return local + central + end
}

/// One ustar header block and its content, padded to whole blocks.
private func ustar(_ name: [UInt8], type: Character = "0", content: [UInt8] = []) -> [UInt8] {
    var header = [UInt8](repeating: 0, count: 512)
    func put(_ bytes: [UInt8], at offset: Int) {
        header.replaceSubrange(offset..<offset + bytes.count, with: bytes)
    }
    func octal(_ value: Int, digits: Int) -> [UInt8] {
        let text = String(value, radix: 8)
        return Array((String(repeating: "0", count: digits - text.count) + text).utf8)
    }
    put(name, at: 0)
    put(octal(0o644, digits: 7), at: 100)
    put(octal(content.count, digits: 11), at: 124)
    put(octal(0, digits: 11), at: 136)
    put(Array(repeating: 0x20, count: 8), at: 148)  // The checksum counts its own field as spaces.
    put(Array(String(type).utf8), at: 156)
    put(Array("ustar\u{0}00".utf8), at: 257)
    put(octal(header.reduce(0) { $0 + Int($1) }, digits: 6) + [0, 0x20], at: 148)
    return header + content + [UInt8](repeating: 0, count: (512 - content.count % 512) % 512)
}

private func tar(_ blocks: [UInt8]) -> [UInt8] {
    blocks + [UInt8](repeating: 0, count: 1024)
}

/// A pax tar with one empty file whose name is in a `path` record.
private func pax(_ name: [UInt8]) -> [UInt8] {
    let body = Array(" path=".utf8) + name + Array("\n".utf8)
    var length = body.count
    while length != body.count + String(length).utf8.count {
        length = body.count + String(length).utf8.count
    }
    let record = Array(String(length).utf8) + body
    return tar(ustar(Array("PaxHeader/x".utf8), type: "x", content: record) + ustar(Array("x".utf8)))
}

/// Made by `bsdtar --format=7zip` from one empty file with the composed name, which it stores as UTF-16.
private let sevenZip = decoded(
    """
    N3q8ryccAAOmL5R5AAAAAAAAAABAAAAAAAAAAJosVuYBBQEOAYAPAYARBwBSAOQAAAAUCgEAFMRs1suW3QESCgEAlcVs1suW3QETCgEA
    FMRs1suW3QEVBgEAIICkgQAA
    """)

/// One ustar archive with an empty file with the composed name, compressed by each of the wanted filters.
private let gzip = decoded(
    """
    H4sIAAAAAAAC/+3NywmAQBBEwQnFEBZZJhAz2BT8ZGQmJubiUbwqCFWX17eejj3eVrqs9Wp378POHDOGEh/YlrXN/TIAAAAAAAAAAADgP07t
    TFGGACgAAA==
    """)
private let bzip2 = decoded(
    """
    QlpoOTFBWSZTWa2KEcgAAGt7lMiAABBAAFUAEAJgAB4ABAAIAAAIIABUNEaNBoGQRRQyNGg03+KyKEaIiW85qblKIJAQWkZgS8pNlNjRGkPd
    d3iFIiA+LuSKcKEhWxQjkA==
    """)
private let xz = decoded(
    """
    /Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4Cf/AFBdACkw0IAN5OnpUU25M+A2toqylTdQZeV+ETTe2C2+I52hZZMHMnNVwyqyF7oJ80/V9I6+
    OK7PmFt9Au2Kd/yRt16LnYDaTAjCM6GlUUgPsToAABfOSK504UoiAAFsgFAAAADMpIjGscRn+wIAAAAABFla
    """)
private let zstd = decoded("KLUv/QRojQEA4FLDpAAwNjQ0ADA2NjI2ACAwAAB1c3RhcgAwMAAHICA3HPMGf76newp4wKAA1hPOAo3EZNo=")

private func decoded(_ base64: String) -> [UInt8] {
    [UInt8](Data(base64Encoded: base64, options: .ignoreUnknownCharacters)!)
}

private struct NameCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let archive: [UInt8]
    let name: [UInt8]
}

private let nameCases = [
    NameCase(testDescription: "zip NFC", archive: zip(composed), name: composed),
    NameCase(testDescription: "zip NFD", archive: zip(decomposed), name: decomposed),
    NameCase(testDescription: "pax NFC", archive: pax(composed), name: composed),
    NameCase(testDescription: "pax NFD", archive: pax(decomposed), name: decomposed),
    NameCase(testDescription: "ustar Latin-1", archive: tar(ustar(latin1)), name: latin1),
    NameCase(testDescription: "7z NFC", archive: sevenZip, name: composed),
    NameCase(testDescription: "tar.gz", archive: gzip, name: composed),
    NameCase(testDescription: "tar.bz2", archive: bzip2, name: composed),
    NameCase(testDescription: "tar.xz", archive: xz, name: composed),
    NameCase(testDescription: "tar.zst", archive: zstd, name: composed),
]

struct Unit_Archive_Link {
    @Test func reportsTheBundledVersion() {
        #expect(LibArchive.version.hasPrefix("libarchive 3.8."))
    }

    @Test func registersEveryReader() {
        let statuses = LibArchive.readerStatuses()
        #expect(statuses.map(\.name) == ["zip", "tar", "7zip", "gzip", "bzip2", "xz", "zstd"])
        for reader in statuses {
            #expect(reader.status == 0, "\(reader.name)")
        }
    }

    @Test(arguments: nameCases)
    private func keepsNamesByteForByte(testCase: NameCase) throws {
        #expect(try LibArchive.entryNames(of: testCase.archive) == [testCase.name])
    }

    @Test func refusesWhatIsNoArchive() {
        #expect(throws: VFSError.self) { try LibArchive.entryNames(of: Array(repeating: 0x41, count: 1024)) }
    }

    @Test func committedLibraryMatchesItsRecordedHashes() throws {
        let repository = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        let pipe = Pipe()
        process.executableURL = repository.appending(path: "scripts/build-libarchive.sh")
        process.arguments = ["--verify"]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(String(decoding: output, as: UTF8.self))")
    }
}
