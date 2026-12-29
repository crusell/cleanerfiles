import Foundation
import VFS

/// One page of `ListObjectsV2`.
package struct ObjectListing {
    package struct Object: Equatable {
        package let key: Data
        package let size: UInt64
        package let modified: Timestamp?
        package let etag: String?
        package let storageClass: String?
    }

    package internal(set) var objects: [Object]
    package let commonPrefixes: [Data]
    /// Nil on the last page.
    package let nextToken: String?

    package init(_ document: Data) throws {
        let root = try XMLTree(document, root: "ListBucketResult")
        let isEncoded = root.namesAreEncoded
        objects = try root.all("Contents").map {
            Object(
                key: name(try $0.required("Key"), isEncoded: isEncoded), size: try $0.number("Size"),
                modified: $0["LastModified"].flatMap(Timestamp.init(iso8601:)), etag: $0["ETag"],
                storageClass: $0["StorageClass"])
        }
        commonPrefixes = try root.all("CommonPrefixes").map { name(try $0.required("Prefix"), isEncoded: isEncoded) }
        // Otherwise the rest of the folder would be missing without a word.
        nextToken = root["IsTruncated"] == "true" ? try root.required("NextContinuationToken") : nil
    }

    var isEmpty: Bool { objects.isEmpty && commonPrefixes.isEmpty }

    /// Takes out the objects whose name a folder on a later page can have: the page ends between "a" and "a/".
    mutating func removeObjectsBeforeTheirFolders() -> [Object] {
        guard let last = (objects.map(\.key) + commonPrefixes).max(by: { $0.lexicographicallyPrecedes($1) }) else {
            return []
        }
        var held: [Object] = []
        // Nearly no key begins the last one, and only then can its folder come later.
        objects.removeAll { object in
            guard last.starts(with: object.key), last.lexicographicallyPrecedes(object.key + [UInt8(ascii: "/")]) else {
                return false
            }
            held.append(object)
            return true
        }
        return held
    }

    /// The entries of the folder whose key is `prefix`, which ends in "/" or is empty, from a page that was asked for
    /// with the delimiter "/", and the number of keys that were left out: no path can hold them or they are not in that
    /// folder. An object "a" beside a folder "a/" is left out too, because two entries cannot have the same name and
    /// without the folder everything in it would be missing. The two can be on
    /// different pages, see `removeObjectsBeforeTheirFolders`.
    package func entries(in prefix: Data) -> (entries: [Entry], unsafeNames: Int) {
        var entries: [Entry] = []
        var unsafeNames = 0
        func add(_ key: Data, _ makeEntry: (FileName) -> Entry) {
            let name = FileName(raw: Data(key.dropFirst(prefix.count)))
            guard key.starts(with: prefix), name.isPathComponent else {
                unsafeNames += 1
                return
            }
            entries.append(makeEntry(name))
        }
        for folder in commonPrefixes {
            let slash = UInt8(ascii: "/")
            add(folder.last == slash ? folder.dropLast() : folder) {
                Entry.folder($0)
            }
        }
        // The one with the key of the folder is its marker.
        let folders = Set(commonPrefixes)
        for object in objects where object.key != prefix {
            guard !folders.contains(object.key + [UInt8(ascii: "/")]) else {
                unsafeNames += 1
                continue
            }
            add(object.key) {
                var details: [String: String] = [:]
                details["etag"] = object.etag
                details["storageClass"] = object.storageClass
                return Entry(
                    name: $0, kind: .file, size: object.size, modified: object.modified?.wholeSeconds,
                    isHidden: $0.isHidden, backendSpecific: details)
            }
        }
        return (entries, unsafeNames)
    }
}

/// The answer to `ListBuckets`.
package struct BucketListing {
    package let entries: [Entry]
    package let unsafeNames: Int

    package init(_ document: Data) throws {
        let buckets = try XMLTree(document, root: "ListAllMyBucketsResult").all("Buckets").flatMap { $0.all("Bucket") }
        entries = try buckets.compactMap { bucket -> Entry? in
            let name = FileName(raw: Data(try bucket.required("Name").utf8))
            guard name.isPathComponent else { return nil }
            return Entry(
                name: name, kind: .directory,
                created: bucket["CreationDate"].flatMap(Timestamp.init(iso8601:))?.wholeSeconds,
                isHidden: name.isHidden, backendSpecific: [:])
        }
        unsafeNames = buckets.count - entries.count
    }
}

extension FileName {
    var isHidden: Bool { raw.first == UInt8(ascii: ".") }
}
