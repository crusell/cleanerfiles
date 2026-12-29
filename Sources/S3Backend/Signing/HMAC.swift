import Foundation
import VFS

/// HMAC-SHA256 (RFC 2104) over `Digest`, which uses CryptoKit where it exists.
func hmacSHA256(key: Data, _ message: Data) -> Data {
    let blockSize = 64
    var block = key.count > blockSize ? Digest.of(key, .sha256) : key
    block.append(Data(count: blockSize - block.count))
    let inner = Digest.of(Data(block.map { $0 ^ 0x36 }) + message, .sha256)
    return Digest.of(Data(block.map { $0 ^ 0x5C }) + inner, .sha256)
}

func hexadecimal(_ data: Data) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: data.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}
