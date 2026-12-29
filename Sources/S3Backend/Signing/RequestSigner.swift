import Diagnostics
import Foundation
import VFS

/// Signs requests with AWS Signature Version 4 in headers (protocols.md section 7.2).
struct RequestSigner: Sendable {
    let accessKeyID: String
    let secretKey: Secret
    let sessionToken: Secret?
    var region: String
    /// Seconds to add to the time of this computer to get the time of the server.
    var clockOffset: Int64 = 0
    var log = Log(.s3Backend)

    /// The headers to set on the request, in place of those of an earlier signature. `headers` are those that it has
    /// already, with `host`. The values are secrets for logging (security.md section 9).
    func headers(
        method: String, path: String, query: String, headers: [HeaderPair], bodyHash: String, now: Timestamp
    ) -> [HeaderPair] {
        let scope = SigningScope(seconds: now.seconds + clockOffset, region: region, service: "s3")
        var added: [HeaderPair] = [("x-amz-content-sha256", bodyHash), ("x-amz-date", scope.time)]
        if let sessionToken {
            added.append(("x-amz-security-token", sessionToken.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }))
        }
        let signed = headers.filter { header in
            let name = header.name.lowercased()
            return name == "host" || name == "content-md5"
                || name.hasPrefix("x-amz-")
                    && !["x-amz-content-sha256", "x-amz-date", "x-amz-security-token"].contains(name)
        }
        let request = CanonicalRequest(
            method: method, path: path, query: query, headers: signed + added, bodyHash: bodyHash)
        added.append(("Authorization", authorization(for: request, in: scope)))
        log.debug("Signed a \(.public(method)) request")
        return added
    }

    func authorization(for request: CanonicalRequest, in scope: SigningScope) -> String {
        let signature = hexadecimal(
            hmacSHA256(key: scope.key(of: secretKey), Data(scope.stringToSign(request).utf8)))
        return "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(scope.text), "
            + "SignedHeaders=\(request.signedHeaders), Signature=\(signature)"
    }
}

/// Where and when a signature is valid.
struct SigningScope {
    /// `20130524T000000Z`
    let time: String
    let region: String
    let service: String

    init(seconds: Int64, region: String, service: String) {
        time = Date(timeIntervalSince1970: TimeInterval(seconds))
            .formatted(Date.ISO8601FormatStyle(dateSeparator: .omitted, timeSeparator: .omitted))
        self.region = region
        self.service = service
    }

    private var day: String { String(time.prefix(8)) }

    var text: String { "\(day)/\(region)/\(service)/aws4_request" }

    func stringToSign(_ request: CanonicalRequest) -> String {
        let hash = hexadecimal(Digest.of(Data(request.text.utf8), .sha256))
        return "AWS4-HMAC-SHA256\n\(time)\n\(text)\n\(hash)"
    }

    func key(of secret: Secret) -> Secret {
        let start = Array("AWS4".utf8).withUnsafeBytes { prefix in
            secret.withUnsafeBytes { Secret(bytes: [prefix, $0].joined()) }
        }
        return [day, region, service, "aws4_request"].reduce(start) { key, part in
            var code = hmacSHA256(key: key, Data(part.utf8))
            defer { code.resetBytes(in: code.startIndex..<code.endIndex) }
            return Secret(bytes: code)
        }
    }
}
