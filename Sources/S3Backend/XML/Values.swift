import Foundation
import VFS

extension XMLTree {
    /// SeaweedFS says so after the names.
    var namesAreEncoded: Bool { self["EncodingType"] == "url" }
}

/// Encoded as a form value: "+" is a space. SeaweedFS writes a space so, Garage as "%20". Only if the document says
/// that names are encoded, or "a+b" would become "a b".
func name(_ text: String, isEncoded: Bool) -> Data {
    guard isEncoded else { return Data(text.utf8) }
    var result = Data()
    var rest = Array(text.utf8)[...]
    while let byte = rest.popFirst() {
        if byte == UInt8(ascii: "%"), let high = rest.first.flatMap(digit),
            let low = rest.dropFirst().first.flatMap(digit)
        {
            result.append(high << 4 | low)
            rest = rest.dropFirst(2)
        } else {
            result.append(byte == UInt8(ascii: "+") ? UInt8(ascii: " ") : byte)
        }
    }
    return result
}

private func digit(_ byte: UInt8) -> UInt8? {
    Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init)
}
