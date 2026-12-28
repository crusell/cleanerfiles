import Foundation
import VFS

#if canImport(CryptoKit)
    import CryptoKit
#endif

/// A streaming digest for each `ChecksumAlgorithm`.
package struct Digest: Sendable {
    private enum State: Sendable {
        case crc(UInt32, table: [UInt32])
        case pure(PureHash)
        #if canImport(CryptoKit)
            case md5(Insecure.MD5)
            case sha1(Insecure.SHA1)
            case sha256(SHA256)
        #endif
    }

    private var state: State

    package init(_ algorithm: ChecksumAlgorithm) {
        #if canImport(CryptoKit)
            switch algorithm {
            case .md5: state = .md5(Insecure.MD5())
            case .sha1: state = .sha1(Insecure.SHA1())
            case .sha256: state = .sha256(SHA256())
            case .crc32, .crc32c: self = Digest(pure: algorithm)
            }
        #else
            self = Digest(pure: algorithm)
        #endif
    }

    /// The pure-Swift implementation, on every platform, so that macOS tests cover it.
    init(pure algorithm: ChecksumAlgorithm) {
        switch algorithm {
        case .crc32: state = .crc(.max, table: Self.crc32Table)
        case .crc32c: state = .crc(.max, table: Self.crc32cTable)
        case .md5: state = .pure(PureHash(.md5))
        case .sha1: state = .pure(PureHash(.sha1))
        case .sha256: state = .pure(PureHash(.sha256))
        }
    }

    package mutating func update(_ data: Data) {
        switch state {
        case .crc(var crc, let table):
            data.withUnsafeBytes { bytes in
                for byte in bytes {
                    crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
                }
            }
            state = .crc(crc, table: table)
        case .pure(var hash):
            hash.update(data)
            state = .pure(hash)
        #if canImport(CryptoKit)
            case .md5(var hash):
                hash.update(data: data)
                state = .md5(hash)
            case .sha1(var hash):
                hash.update(data: data)
                state = .sha1(hash)
            case .sha256(var hash):
                hash.update(data: data)
                state = .sha256(hash)
        #endif
        }
    }

    /// The digest bytes, big-endian for the CRCs.
    package func finalize() -> Data {
        switch state {
        case .crc(let crc, _): withUnsafeBytes(of: (~crc).bigEndian) { Data($0) }
        case .pure(let hash): hash.finalize()
        #if canImport(CryptoKit)
            case .md5(let hash): Data(hash.finalize())
            case .sha1(let hash): Data(hash.finalize())
            case .sha256(let hash): Data(hash.finalize())
        #endif
        }
    }

    package static func of(_ data: Data, _ algorithm: ChecksumAlgorithm) -> Data {
        var digest = Digest(algorithm)
        digest.update(data)
        return digest.finalize()
    }

    private static let crc32Table = crcTable(0xEDB8_8320)
    private static let crc32cTable = crcTable(0x82F6_3B78)

    private static func crcTable(_ polynomial: UInt32) -> [UInt32] {
        (0..<256).map { index in
            var crc = UInt32(index)
            for _ in 0..<8 {
                crc = crc & 1 == 1 ? polynomial ^ (crc >> 1) : crc >> 1
            }
            return crc
        }
    }
}

/// MD5 (RFC 1321), SHA-1 and SHA-256 (FIPS 180-4), for platforms without CryptoKit.
private struct PureHash: Sendable {
    enum Kind: Sendable { case md5, sha1, sha256 }

    private let kind: Kind
    private var words: [UInt32]
    private var pending: [UInt8] = []  // less than one 64-byte block
    private var length: UInt64 = 0

    init(_ kind: Kind) {
        self.kind = kind
        words =
            switch kind {
            case .md5: [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476]
            case .sha1: [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0]
            case .sha256:
                [
                    0x6A09_E667, 0xBB67_AE85, 0x3C6E_F372, 0xA54F_F53A,
                    0x510E_527F, 0x9B05_688C, 0x1F83_D9AB, 0x5BE0_CD19,
                ]
            }
    }

    mutating func update(_ data: Data) {
        length &+= UInt64(data.count)
        pending.append(contentsOf: data)
        var start = 0
        while pending.count - start >= 64 {
            compress(pending[start..<start + 64])
            start += 64
        }
        pending.removeFirst(start)
    }

    func finalize() -> Data {
        var hash = self
        var tail = Data([0x80])
        tail.append(Data(count: (119 - Int(length % 64)) % 64))
        let bits = length &* 8
        withUnsafeBytes(of: kind == .md5 ? bits.littleEndian : bits.bigEndian) { tail.append(contentsOf: $0) }
        hash.update(tail)
        var result = Data()
        for word in hash.words {
            withUnsafeBytes(of: kind == .md5 ? word.littleEndian : word.bigEndian) { result.append(contentsOf: $0) }
        }
        return result
    }

    private mutating func compress(_ block: ArraySlice<UInt8>) {
        var input = [UInt32](repeating: 0, count: 16)
        for (index, byte) in block.enumerated() {
            let shift = kind == .md5 ? index % 4 * 8 : (3 - index % 4) * 8
            input[index / 4] |= UInt32(byte) << shift
        }
        switch kind {
        case .md5: compressMD5(input)
        case .sha1: compressSHA1(input)
        case .sha256: compressSHA256(input)
        }
    }

    private mutating func compressMD5(_ input: [UInt32]) {
        var (a, b, c, d) = (words[0], words[1], words[2], words[3])
        for i in 0..<64 {
            let f: UInt32
            let g: Int
            switch i / 16 {
            case 0: (f, g) = ((b & c) | (~b & d), i)
            case 1: (f, g) = ((d & b) | (~d & c), (5 * i + 1) % 16)
            case 2: (f, g) = (b ^ c ^ d, (3 * i + 5) % 16)
            default: (f, g) = (c ^ (b | ~d), (7 * i) % 16)
            }
            let sum = a &+ f &+ Self.md5Constants[i] &+ input[g]
            (a, d, c) = (d, c, b)
            b = b &+ rotate(sum, left: Self.md5Shifts[i / 16 * 4 + i % 4])
        }
        add([a, b, c, d])
    }

    private mutating func compressSHA1(_ input: [UInt32]) {
        var w = input
        for i in 16..<80 {
            w.append(rotate(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], left: 1))
        }
        var (a, b, c, d, e) = (words[0], words[1], words[2], words[3], words[4])
        for i in 0..<80 {
            let f: UInt32
            let k: UInt32
            switch i / 20 {
            case 0: (f, k) = ((b & c) | (~b & d), 0x5A82_7999)
            case 1: (f, k) = (b ^ c ^ d, 0x6ED9_EBA1)
            case 2: (f, k) = ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC)
            default: (f, k) = (b ^ c ^ d, 0xCA62_C1D6)
            }
            let next = rotate(a, left: 5) &+ f &+ e &+ k &+ w[i]
            (e, d, c, b, a) = (d, c, rotate(b, left: 30), a, next)
        }
        add([a, b, c, d, e])
    }

    private mutating func compressSHA256(_ input: [UInt32]) {
        var w = input
        for i in 16..<64 {
            let s0 = rotate(w[i - 15], left: 25) ^ rotate(w[i - 15], left: 14) ^ (w[i - 15] >> 3)
            let s1 = rotate(w[i - 2], left: 15) ^ rotate(w[i - 2], left: 13) ^ (w[i - 2] >> 10)
            w.append(w[i - 16] &+ s0 &+ w[i - 7] &+ s1)
        }
        var (a, b, c, d) = (words[0], words[1], words[2], words[3])
        var (e, f, g, h) = (words[4], words[5], words[6], words[7])
        for i in 0..<64 {
            let sum1 = rotate(e, left: 26) ^ rotate(e, left: 21) ^ rotate(e, left: 7)
            let t1 = h &+ sum1 &+ ((e & f) ^ (~e & g)) &+ Self.sha256Constants[i] &+ w[i]
            let sum0 = rotate(a, left: 30) ^ rotate(a, left: 19) ^ rotate(a, left: 10)
            let t2 = sum0 &+ ((a & b) ^ (a & c) ^ (b & c))
            (h, g, f, e) = (g, f, e, d &+ t1)
            (d, c, b, a) = (c, b, a, t1 &+ t2)
        }
        add([a, b, c, d, e, f, g, h])
    }

    private mutating func add(_ values: [UInt32]) {
        for (index, value) in values.enumerated() {
            words[index] &+= value
        }
    }

    private func rotate(_ value: UInt32, left count: Int) -> UInt32 {
        (value << count) | (value >> (32 - count))
    }

    private static let md5Shifts = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]

    private static let md5Constants: [UInt32] = [
        0xd76a_a478, 0xe8c7_b756, 0x2420_70db, 0xc1bd_ceee, 0xf57c_0faf, 0x4787_c62a, 0xa830_4613, 0xfd46_9501,
        0x6980_98d8, 0x8b44_f7af, 0xffff_5bb1, 0x895c_d7be, 0x6b90_1122, 0xfd98_7193, 0xa679_438e, 0x49b4_0821,
        0xf61e_2562, 0xc040_b340, 0x265e_5a51, 0xe9b6_c7aa, 0xd62f_105d, 0x0244_1453, 0xd8a1_e681, 0xe7d3_fbc8,
        0x21e1_cde6, 0xc337_07d6, 0xf4d5_0d87, 0x455a_14ed, 0xa9e3_e905, 0xfcef_a3f8, 0x676f_02d9, 0x8d2a_4c8a,
        0xfffa_3942, 0x8771_f681, 0x6d9d_6122, 0xfde5_380c, 0xa4be_ea44, 0x4bde_cfa9, 0xf6bb_4b60, 0xbebf_bc70,
        0x289b_7ec6, 0xeaa1_27fa, 0xd4ef_3085, 0x0488_1d05, 0xd9d4_d039, 0xe6db_99e5, 0x1fa2_7cf8, 0xc4ac_5665,
        0xf429_2244, 0x432a_ff97, 0xab94_23a7, 0xfc93_a039, 0x655b_59c3, 0x8f0c_cc92, 0xffef_f47d, 0x8584_5dd1,
        0x6fa8_7e4f, 0xfe2c_e6e0, 0xa301_4314, 0x4e08_11a1, 0xf753_7e82, 0xbd3a_f235, 0x2ad7_d2bb, 0xeb86_d391,
    ]

    private static let sha256Constants: [UInt32] = [
        0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
        0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
        0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
        0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7, 0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
        0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
        0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
        0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
        0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2,
    ]
}
