import Diagnostics
import Foundation
import VFS

/// HMAC-SHA256 (RFC 2104) over `Digest`, which uses CryptoKit where it exists. Its own copies of the key are
/// erased.
func hmacSHA256(key: Secret, _ message: Data) -> Data {
    let blockSize = 64
    if key.withUnsafeBytes({ $0.count > blockSize }) {
        var hash = digest(of: key, Data())
        return hmacSHA256(key: Secret(erasing: &hash), message)
    }
    func padded(_ pad: UInt8) -> Secret {
        key.withUnsafeBytes { bytes in
            Secret(bytes: (0..<blockSize).lazy.map { ($0 < bytes.count ? bytes[$0] : 0) ^ pad })
        }
    }
    return digest(of: padded(0x5C), digest(of: padded(0x36), message))
}

extension Secret {
    /// Moves a computed key out of `bytes`.
    convenience init(erasing bytes: inout Data) {
        self.init(bytes: bytes)
        bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex)
    }
}

private func digest(of secret: Secret, _ rest: Data) -> Data {
    var digest = Digest(.sha256)
    secret.withUnsafeBytes { bytes in
        guard let start = bytes.baseAddress else { return }
        digest.update(
            Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: start), count: bytes.count, deallocator: .none))
    }
    digest.update(rest)
    return digest.finalize()
}

func hexadecimal(_ data: Data) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: data.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}
