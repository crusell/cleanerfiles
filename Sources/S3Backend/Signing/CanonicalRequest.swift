import Foundation

typealias HeaderPair = (name: String, value: String)

/// The path of a URL for a key or a bucket and key, encoded once. The same text must be sent and signed.
func encodedPath(_ path: Data) -> String {
    percentEncoded(path, keeping: UInt8(ascii: "/"))
}

/// The query of a URL, encoded once and in the order that is signed. The same text must be sent and signed.
func encodedQuery(_ items: [(name: String, value: String)]) -> String {
    items.map { (percentEncoded(Data($0.name.utf8)), percentEncoded(Data($0.value.utf8))) }
        .sorted { $0 < $1 }
        .map { "\($0)=\($1)" }.joined(separator: "&")
}

/// All bytes but the unreserved characters of RFC 3986.
private func percentEncoded(_ bytes: Data, keeping kept: UInt8? = nil) -> String {
    let digits = Array("0123456789ABCDEF".utf8)
    var result: [UInt8] = []
    for byte in bytes {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
            UInt8(ascii: "~"), kept:
            result.append(byte)
        default: result += [UInt8(ascii: "%"), digits[Int(byte >> 4)], digits[Int(byte & 15)]]
        }
    }
    return String(decoding: result, as: UTF8.self)
}

/// The text that a signature covers. All of `headers` are signed.
struct CanonicalRequest {
    let text: String
    let signedHeaders: String

    /// `path` and `query` come from `encodedPath` and `encodedQuery`, `bodyHash` is in hexadecimal.
    init(method: String, path: String, query: String, headers: [HeaderPair], bodyHash: String) {
        var values: [String: [String]] = [:]
        for header in headers {
            let words = header.value.split { $0 == " " || $0 == "\t" || $0.isNewline }
            values[header.name.lowercased(), default: []].append(words.joined(separator: " "))
        }
        let names = values.keys.sorted()
        signedHeaders = names.joined(separator: ";")
        let lines = names.map { "\($0):\(values[$0, default: []].joined(separator: ","))\n" }.joined()
        text = [method, path.isEmpty ? "/" : path, query, lines, signedHeaders, bodyHash].joined(separator: "\n")
    }
}
