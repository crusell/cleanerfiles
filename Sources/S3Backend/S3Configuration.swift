import Foundation
import VFS

/// What the options of protocols.md section 7.7 come down to.
struct S3Configuration: Sendable {
    /// Scheme, host and port.
    var endpoint: URL
    var region = "us-east-1"
    /// The only bucket to show. nil lists all.
    var bucket: String?
    var usesPathStyle = true
    var sendsACLHeaders = false
    var usesSessionToken = false
    var accessKeyID: String
}

/// The address of a bucket, or of the service if `bucket` is empty.
struct S3Address {
    let scheme: String
    /// As in the `Host` header, so without the default port of the scheme.
    let host: String
    /// Encoded, for the signature and the URL.
    let path: String

    init(_ configuration: S3Configuration, bucket: Data, key: Data, region: String) throws {
        let parts = URLComponents(url: configuration.endpoint, resolvingAgainstBaseURL: false)
        guard let parts, let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
            var host = parts.encodedHost?.lowercased(), !host.isEmpty, ["", "/"].contains(parts.path),
            parts.query == nil, parts.user == nil
        else { throw VFSError.unsupported(operation: "this S3 endpoint") }
        // Each region of Amazon has its own endpoint. Another store can have the region in its name by chance.
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if region != configuration.region, labels.first == "s3", labels.suffix(2) == ["amazonaws", "com"],
            (3...4).contains(labels.count)
        {
            host = "s3.\(region).amazonaws.com"
        }
        if let port = parts.port, port != (scheme == "http" ? 80 : 443) { host += ":\(port)" }
        self.scheme = scheme
        // The certificate of the store does not cover a bucket with a dot, and no other character can be in a host.
        if configuration.usesPathStyle || bucket.isEmpty || !isHostLabel(bucket) {
            self.host = host
            path = "/" + encodedPath(bucket + (key.isEmpty ? Data() : Data("/".utf8) + key))
        } else {
            self.host = String(decoding: bucket, as: UTF8.self) + "." + host
            path = "/" + encodedPath(key)
        }
    }
}

/// Lower-case letters, digits and hyphens only.
func isHostLabel(_ bytes: some Sequence<UInt8>) -> Bool {
    bytes.allSatisfy {
        switch $0 {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"): true
        default: false
        }
    }
}
