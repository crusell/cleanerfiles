import Foundation
import VFS

/// What a server says about one file or folder. A value that it does not give or that makes no sense is nil.
package struct DAVResource: Equatable {
    package enum Property {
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
            case ("http://owncloud.org/ns", _) where ["id", "fileid", "permissions", "size"].contains(name):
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
        case .modified: modified = Timestamp(httpDate: text)
        // Nextcloud says 1970 when it does not know.
        case .created: created = Timestamp(iso8601: text).flatMap { $0.seconds == 0 ? nil : $0.wholeSeconds }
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
