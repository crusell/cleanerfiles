import Foundation
import VFS

/// What a server says about one file or folder. A value that it does not give or that makes no sense is nil.
package struct DAVResource: Equatable {
    package enum Property: Equatable {
        case resourceType, contentLength, modified, created, etag, availableBytes, usedBytes
        case ownCloud(String)

        init?(_ name: String, namespace: String?) {
            switch (namespace, name) {
            case ("DAV:", "resourcetype"): self = .resourceType
            case ("DAV:", "getcontentlength"): self = .contentLength
            case ("DAV:", "getlastmodified"): self = .modified
            case ("DAV:", "creationdate"): self = .created
            case ("DAV:", "getetag"): self = .etag
            case ("DAV:", "quota-available-bytes"): self = .availableBytes
            case ("DAV:", "quota-used-bytes"): self = .usedBytes
            case ("http://owncloud.org/ns", "id"), ("http://owncloud.org/ns", "fileid"),
                ("http://owncloud.org/ns", "permissions"), ("http://owncloud.org/ns", "size"):
                self = .ownCloud(name)
            default: return nil
            }
        }
    }

    package internal(set) var isCollection = false
    package private(set) var size: UInt64?
    package private(set) var modified: Timestamp?
    package private(set) var created: Timestamp?
    package private(set) var availableBytes: UInt64?
    package private(set) var usedBytes: UInt64?
    /// `etag`, and the properties of ownCloud and Nextcloud as `oc:<name>`. For display only.
    package private(set) var details: [String: String] = [:]

    mutating func set(_ property: Property, to text: String) {
        guard !text.isEmpty else { return }
        switch property {
        case .resourceType: break
        case .contentLength: size = UInt64(text)
        case .modified: modified = httpDate(text)
        // Nextcloud says 1970 when it does not know.
        case .created: created = isoDate(text).flatMap { $0.seconds == 0 ? nil : $0 }
        case .etag: details["etag"] = text
        // Nextcloud and ownCloud have negative numbers for "unknown" and "unlimited".
        case .availableBytes: availableBytes = UInt64(text)
        case .usedBytes: usedBytes = UInt64(text)
        case .ownCloud(let name): details["oc:\(name)"] = text
        }
    }

    func merging(_ other: DAVResource) -> DAVResource {
        var result = self
        result.isCollection = isCollection || other.isCollection
        result.size = other.size ?? size
        result.modified = other.modified ?? modified
        result.created = other.created ?? created
        result.availableBytes = other.availableBytes ?? availableBytes
        result.usedBytes = other.usedBytes ?? usedBytes
        result.details.merge(other.details) { $1 }
        return result
    }

    package func entry(named name: FileName) -> Entry {
        Entry(
            name: name, kind: isCollection ? .directory : .file, size: isCollection ? nil : size, modified: modified,
            created: created, isHidden: name.raw.first == UInt8(ascii: "."), backendSpecific: details)
    }
}

/// `Thu, 29 Feb 2024 12:34:56 GMT`, the only form that a server may write (RFC 9110 section 5.6.7).
private func httpDate(_ text: String) -> Timestamp? {
    let parts = text.split(separator: " ")
    let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    guard parts.count == 6, parts[5] == "GMT", let day = Int(parts[1]),
        let month = months.firstIndex(of: String(parts[2])),
        let year = Int(parts[3])
    else { return nil }
    return timestamp(year, month + 1, day, parts[4], offset: 0)
}

/// RFC 3339, as `2026-12-28T20:06:29Z` or with a zone as `+01:00`. A fraction of a second is left out.
private func isoDate(_ text: String) -> Timestamp? {
    let halves = text.split(separator: "T", omittingEmptySubsequences: false)
    guard halves.count == 2 else { return nil }
    let date = halves[0].split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
    let time = halves[1].prefix { $0.isNumber || $0 == ":" }
    var zone = halves[1].dropFirst(time.count)
    if zone.first == "." { zone = zone.dropFirst().drop { $0.isNumber } }
    guard date.count == 3, let year = date[0], let month = date[1], let day = date[2] else { return nil }
    if zone == "Z" { return timestamp(year, month, day, time, offset: 0) }
    let offset = zone.dropFirst().split(separator: ":").map { Int($0) }
    guard let sign = zone.first, sign == "+" || sign == "-", offset.count == 2, let hours = offset[0],
        let minutes = offset[1], (0...23).contains(hours), (0...59).contains(minutes)
    else { return nil }
    return timestamp(year, month, day, time, offset: (hours * 60 + minutes) * (sign == "+" ? 60 : -60))
}

private func timestamp(_ year: Int, _ month: Int, _ day: Int, _ time: Substring, offset: Int) -> Timestamp? {
    let clock = time.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
    guard clock.count == 3, let hour = clock[0], let minute = clock[1], let second = clock[2],
        let seconds = secondsSince1970(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    else { return nil }
    return Timestamp(seconds: seconds - Int64(offset), nanoseconds: 0, precision: .second, zoneKnown: true)
}
