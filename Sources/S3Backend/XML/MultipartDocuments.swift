import Foundation
import VFS

/// The answer to `CreateMultipartUpload`.
package func uploadID(_ document: Data) throws -> String {
    try XMLTree(document, root: "InitiateMultipartUploadResult").required("UploadId")
}

/// The ETag in the answer to `CompleteMultipartUpload`, `CopyObject` or `UploadPartCopy`. All three can bring an error
/// with status 200, which is thrown as `S3Error`.
package func resultETag(_ document: Data) throws -> String {
    try XMLTree(document, root: "CompleteMultipartUploadResult", "CopyObjectResult", "CopyPartResult").required("ETag")
}

/// The answer to `GetObjectTagging`.
func objectTags(_ document: Data) throws -> [(name: String, value: Data)] {
    try XMLTree(document, root: "Tagging").all("TagSet").flatMap { $0.all("Tag") }.map {
        (try $0.required("Key"), Data(($0["Value"] ?? "").utf8))
    }
}

/// The region in the answer to `GetBucketLocation`. Amazon leaves out that of its first region, and has an old name for
/// another.
func bucketRegion(_ document: Data) throws -> String {
    switch try XMLTree(document, root: "LocationConstraint").text {
    case "": "us-east-1"
    case "EU": "eu-west-1"
    case let region: region
    }
}

/// One page of `ListMultipartUploads`.
package struct UploadListing {
    package struct Upload: Equatable {
        package let key: Data
        package let id: String
        /// Some servers give whole seconds, others thousandths.
        package let initiated: Timestamp?
    }

    package struct Marker: Equatable {
        package let key: Data
        package let uploadID: String?
    }

    package let uploads: [Upload]
    /// Nil on the last page.
    package let next: Marker?

    package init(_ document: Data) throws {
        let root = try XMLTree(document, root: "ListMultipartUploadsResult")
        let isEncoded = root.namesAreEncoded
        uploads = try root.all("Upload").map {
            Upload(
                key: name(try $0.required("Key"), isEncoded: isEncoded), id: try $0.required("UploadId"),
                initiated: $0["Initiated"].flatMap(Timestamp.init(iso8601:)))
        }
        next =
            root["IsTruncated"] == "true"
            ? Marker(
                key: name(try root.required("NextKeyMarker"), isEncoded: isEncoded),
                uploadID: root["NextUploadIdMarker"])
            : nil
    }
}

package struct UploadedPart: Equatable {
    package let number: Int
    package let etag: String
    package let size: UInt64
}

/// One page of `ListParts`.
package struct PartListing {
    package let parts: [UploadedPart]
    /// The `part-number-marker` of the next page; nil on the last one.
    package let nextMarker: Int?

    package init(_ document: Data) throws {
        let root = try XMLTree(document, root: "ListPartsResult")
        parts = try root.all("Part").map {
            UploadedPart(
                number: try $0.number("PartNumber"), etag: try $0.required("ETag"), size: try $0.number("Size"))
        }
        nextMarker = root["IsTruncated"] == "true" ? try root.number("NextPartNumberMarker") : nil
    }
}

/// The keys that `DeleteObjects` could not delete. The others are deleted.
package func deleteFailures(_ document: Data) throws -> [(key: Data, error: S3Error)] {
    try XMLTree(document, root: "DeleteResult").all("Error").map {
        (Data(try $0.required("Key").utf8), try S3Error($0))
    }
}

/// The body of `CompleteMultipartUpload`.
package func completeUploadBody(_ parts: [(number: Int, etag: String)]) -> Data {
    let parts = parts.map { "<Part><PartNumber>\($0.number)</PartNumber><ETag>\(escaped($0.etag))</ETag></Part>" }
    return Data(
        "<CompleteMultipartUpload xmlns=\"\(namespace)\">\(parts.joined())</CompleteMultipartUpload>".utf8)
}

/// The body of `DeleteObjects`. Only failures are to be reported. Nil if XML cannot hold one of the keys, which is
/// then to be deleted on its own. So is a key with a carriage return: Garage writes it plain in its answer, where a
/// parser reads a line feed, and the failure would be told of another key.
package func deleteObjectsBody(_ keys: [Data]) -> Data? {
    var objects = ""
    for key in keys {
        guard let text = textForXML(key) else { return nil }
        objects += "<Object><Key>\(escaped(text))</Key></Object>"
    }
    return Data("<Delete xmlns=\"\(namespace)\"><Quiet>true</Quiet>\(objects)</Delete>".utf8)
}

private let namespace = "http://s3.amazonaws.com/doc/2006-03-01/"

/// Nil if XML cannot hold the key.
func textForXML(_ key: Data) -> String? {
    String(validating: key, as: UTF8.self).flatMap { $0.unicodeScalars.allSatisfy(isAllowedInXML) ? $0 : nil }
}

private func isAllowedInXML(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x9, 0xA, 0x20...0xFFFD, 0x10000...: true
    default: false
    }
}

private func escaped(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "&", "<", ">", "\"", "\t", "\n": result += "&#\(scalar.value);"
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result
}
