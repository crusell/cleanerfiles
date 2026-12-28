import Foundation
import Testing
import VFS

@testable import TestSupport

private func hex(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_Digest {
    /// `input` is repeated `count` times in the test, because the test log prints every argument.
    @Test(arguments: [
        (ChecksumAlgorithm.crc32, "", 1, "00000000"),
        (.crc32, "abc", 1, "352441c2"),
        (.crc32, "123456789", 1, "cbf43926"),
        (.crc32c, "", 1, "00000000"),
        (.crc32c, "abc", 1, "364b3fb7"),
        (.crc32c, "123456789", 1, "e3069283"),
        (.md5, "", 1, "d41d8cd98f00b204e9800998ecf8427e"),
        (.md5, "abc", 1, "900150983cd24fb0d6963f7d28e17f72"),
        (.md5, "a", 1_000_000, "7707d6ae4e027c70eea2a935c2296f21"),
        (.sha1, "", 1, "da39a3ee5e6b4b0d3255bfef95601890afd80709"),
        (.sha1, "abc", 1, "a9993e364706816aba3e25717850c26c9cd0d89d"),
        (.sha1, "a", 1_000_000, "34aa973cd4c4daa4f61eeb2bdbad27316534016f"),
        (.sha256, "", 1, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        (.sha256, "abc", 1, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        (.sha256, "a", 1_000_000, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"),
    ])
    func publishedVectors(algorithm: ChecksumAlgorithm, input: String, count: Int, expected: String) {
        let data = Data(String(repeating: input, count: count).utf8)
        #expect(hex(Digest.of(data, algorithm)) == expected)
        var pure = Digest(pure: algorithm)
        pure.update(data)
        #expect(hex(pure.finalize()) == expected)
    }

    @Test(arguments: [ChecksumAlgorithm.crc32, .crc32c, .md5, .sha1, .sha256])
    func streamingEqualsOneShot(algorithm: ChecksumAlgorithm) {
        let data = SeededContent(seed: 7).bytes(at: 0, count: 1000)
        for chunk in [1, 3, 55, 64, 65, 999] {
            var digest = Digest(algorithm)
            var pure = Digest(pure: algorithm)
            // Slices, so that a start index other than zero is covered.
            for start in stride(from: 0, to: data.count, by: chunk) {
                let slice = data[start..<min(start + chunk, data.count)]
                digest.update(slice)
                pure.update(slice)
            }
            #expect(digest.finalize() == Digest.of(data, algorithm), "chunk \(chunk)")
            #expect(pure.finalize() == Digest.of(data, algorithm), "pure, chunk \(chunk)")
        }
    }

    @Test(arguments: [ChecksumAlgorithm.md5, .sha1, .sha256])
    func pureSwiftAgreesAtEveryPaddingLength(algorithm: ChecksumAlgorithm) {
        for count in 0...200 {
            let data = SeededContent(seed: 8).bytes(at: 0, count: count)
            var pure = Digest(pure: algorithm)
            pure.update(data)
            #expect(pure.finalize() == Digest.of(data, algorithm), "count \(count)")
        }
    }
}
