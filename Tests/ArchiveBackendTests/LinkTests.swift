import Foundation
import Testing
import VFS

@testable import ArchiveBackend

/// `Rä` composed (NFC) and decomposed (NFD) in UTF-8, and in ISO 8859-1.
private let composed: [UInt8] = [0x52, 0xC3, 0xA4]
private let decomposed: [UInt8] = [0x52, 0x61, 0xCC, 0x88]
private let latin1: [UInt8] = [0x52, 0xE4]

/// A pax tar with one empty file whose name is in a `path` record.
private func pax(_ name: [UInt8]) -> [UInt8] {
    let body = Array(" path=".utf8) + name + Array("\n".utf8)
    var length = body.count
    while length != body.count + String(length).utf8.count {
        length = body.count + String(length).utf8.count
    }
    let record = Array(String(length).utf8) + body
    return tar(ustar("PaxHeader/x", type: "x", content: record) + ustar("x"))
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
    NameCase(testDescription: "zip NFC", archive: zip([ZipEntry(bytes: composed, isFlagged: true)]), name: composed),
    NameCase(
        testDescription: "zip NFD", archive: zip([ZipEntry(bytes: decomposed, isFlagged: true)]), name: decomposed),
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
        #expect(try index(testCase.archive).tree().map(\.entry.name.raw) == [Data(testCase.name)])
    }
}
