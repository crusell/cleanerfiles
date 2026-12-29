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

/// `2026-12-28T11:28:47.904Z`, with or without a fraction. S3 writes no other zone.
func isoDate(_ text: String) -> Timestamp? {
    guard text.last == "Z" else { return nil }
    let halves = text.dropLast().split(separator: "T", omittingEmptySubsequences: false)
    guard halves.count == 2 else { return nil }
    let clock = halves[1].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    let numbers = (halves[0].split(separator: "-") + clock[0].split(separator: ":")).map { Int($0) }
    guard numbers.count == 6, let year = numbers[0], let month = numbers[1], let day = numbers[2],
        let hour = numbers[3], let minute = numbers[4], let second = numbers[5],
        let seconds = secondsSince1970(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    else { return nil }
    guard clock.count == 2 else {
        return Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
    }
    let digits = clock[1].prefix(9)
    guard let fraction = Int32(digits + String(repeating: "0", count: 9 - digits.count)) else { return nil }
    return Timestamp(seconds: seconds, nanoseconds: fraction, precision: .nanosecond, zoneKnown: true)
}
