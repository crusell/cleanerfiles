import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import S3Backend

private let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

/// The published example key of AWS.
private func exampleSigner(token: String? = nil, offset: Int64 = 0, log: Log = Log(.s3Backend)) -> RequestSigner {
    RequestSigner(
        accessKeyID: "AKIAIOSFODNN7EXAMPLE",
        secretKey: Secret(bytes: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY".utf8),
        sessionToken: token.map { Secret(bytes: $0.utf8) }, region: "us-east-1", clockOffset: offset, log: log)
}

/// 2013-05-24 00:00:00, the time of the examples.
private let exampleTime = Timestamp(seconds: 1_369_353_600, nanoseconds: 0, precision: .second, zoneKnown: true)

private func signature(_ headers: [HeaderPair]) -> String? {
    headers.first { $0.name == "Authorization" }?.value.components(separatedBy: "Signature=").last
}

private func signedHeaders(_ headers: [HeaderPair]) -> String? {
    headers.first { $0.name == "Authorization" }?.value.components(separatedBy: "SignedHeaders=").last?
        .components(separatedBy: ",").first
}

/// A directory of `Fixtures/sigv4/v4`.
private struct Vector {
    struct Context: Decodable {
        struct Credentials: Decodable {
            let accessKeyId: String
            let secretAccessKey: String
            let token: String?
        }
        let credentials: Credentials
        let normalize: Bool
        let region: String
        let service: String
        let signBody: Bool
        let timestamp: String
        let omitSessionToken: Bool?
    }

    let context: Context
    let method: String
    let path: String
    let query: [(name: String, value: String)]
    let headers: [HeaderPair]
    let body: String
    private let name: String

    init(_ name: String) throws {
        self.name = name
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        context = try decoder.decode(Context.self, from: Fixtures.data("sigv4/v4/\(name)/context.json"))
        let request = String(decoding: try Fixtures.data("sigv4/v4/\(name)/request.txt"), as: UTF8.self)
        let halves = request.components(separatedBy: "\n\n")
        body = halves.count > 1 ? halves[1] : ""
        var lines = halves[0].components(separatedBy: "\n")
        // The target may have a space in it.
        let words = lines.removeFirst().components(separatedBy: " ")
        method = words[0]
        let target = words[1..<words.count - 1].joined(separator: " ")
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        path = String(parts[0])
        query =
            parts.count == 1
            ? []
            : parts[1].split(separator: "&").map { item in
                let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    .map { String($0).removingPercentEncoding ?? String($0) }
                return (pair[0], pair.count > 1 ? pair[1] : "")
            }
        var headers: [HeaderPair] = []
        for line in lines where !line.isEmpty {
            if line.hasPrefix(" "), let last = headers.popLast() {
                headers.append((last.name, last.value + "\n" + line))
            } else {
                let colon = try #require(line.firstIndex(of: ":"))
                headers.append((String(line[..<colon]), String(line[line.index(after: colon)...])))
            }
        }
        self.headers = headers
    }

    func expected(_ file: String) throws -> String {
        String(decoding: try Fixtures.data("sigv4/v4/\(name)/header-\(file).txt"), as: UTF8.self)
    }

    /// S3 keeps `.`, `..` and empty segments, so only the other services do this.
    var normalizedPath: String {
        guard context.normalize else { return path }
        var segments: [Substring] = []
        for segment in path.split(separator: "/") where segment != "." {
            if segment == ".." { _ = segments.popLast() } else { segments.append(segment) }
        }
        let end = path.hasSuffix("/") && !segments.isEmpty ? "/" : ""
        return "/" + segments.joined(separator: "/") + end
    }
}

private func vectorNames() throws -> [String] {
    let folder = try Fixtures.url("sigv4/v4")
    return try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.sorted()
}

@Suite(.tags(.unit)) struct Unit_S3_SigV4 {
    @Test func everyVectorIsThere() throws {
        #expect(try vectorNames().count == 38)
    }

    @Test(arguments: try vectorNames())
    func aPublishedVectorIsSigned(_ name: String) throws {
        let vector = try Vector(name)
        let context = vector.context
        let seconds = try #require(ISO8601DateFormatter().date(from: context.timestamp)).timeIntervalSince1970
        let scope = SigningScope(seconds: Int64(seconds), region: context.region, service: context.service)
        let bodyHash = hexadecimal(Digest.of(Data(vector.body.utf8), .sha256))
        var headers = vector.headers + [("X-Amz-Date", scope.time)]
        if context.signBody { headers.append(("x-amz-content-sha256", bodyHash)) }
        if let token = context.credentials.token, context.omitSessionToken != true {
            headers.append(("X-Amz-Security-Token", token))
        }
        let request = CanonicalRequest(
            method: vector.method, path: encodedPath(Data(vector.normalizedPath.utf8)),
            query: encodedQuery(vector.query), headers: headers, bodyHash: bodyHash)
        #expect(request.text == (try vector.expected("canonical-request")))
        #expect(scope.stringToSign(request) == (try vector.expected("string-to-sign")))
        let signer = RequestSigner(
            accessKeyID: context.credentials.accessKeyId,
            secretKey: Secret(bytes: context.credentials.secretAccessKey.utf8), sessionToken: nil,
            region: context.region)
        let authorization = signer.authorization(for: request, in: scope)
        #expect(signature([("Authorization", authorization)]) == (try vector.expected("signature")))
        #expect(try vector.expected("signed-request").contains("Authorization:\(authorization)\n"))
    }

    /// From "Examples: Signature Calculations" in the S3 documentation, compared with the page on 2026-12-29.
    @Test(arguments: [
        ("lifecycle", "", "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543"),
        ("max-keys", "2", "34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"),
    ])
    func aDocumentedBucketRequestIsSigned(_ name: String, _ value: String, _ expected: String) {
        let items = name == "max-keys" ? [("prefix", "J"), (name, value)] : [(name, value)]
        let headers = exampleSigner().headers(
            method: "GET", path: "/", query: encodedQuery(items),
            headers: [("Host", "examplebucket.s3.amazonaws.com")], bodyHash: emptyHash, now: exampleTime)
        #expect(signature(headers) == expected)
        #expect(headers.map(\.name) == ["x-amz-content-sha256", "x-amz-date", "Authorization"])
        #expect(headers[1].value == "20130524T000000Z")
    }

    /// These two also sign `Range` and `Date`, which we send unsigned.
    @Test(arguments: [
        (
            "GET", "/test.txt", "", [("Range", "bytes=0-9")],
            "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"
        ),
        (
            "PUT", "/test$file.text", "Welcome to Amazon S3.",
            [("Date", "Fri, 24 May 2013 00:00:00 GMT"), ("x-amz-storage-class", "REDUCED_REDUNDANCY")],
            "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"
        ),
    ])
    func aDocumentedObjectRequestIsSigned(
        _ method: String, _ key: String, _ body: String, _ more: [(String, String)], _ expected: String
    ) {
        let bodyHash = hexadecimal(Digest.of(Data(body.utf8), .sha256))
        let scope = SigningScope(seconds: exampleTime.seconds, region: "us-east-1", service: "s3")
        let request = CanonicalRequest(
            method: method, path: encodedPath(Data(key.utf8)), query: "",
            headers: more + [
                ("Host", "examplebucket.s3.amazonaws.com"), ("x-amz-content-sha256", bodyHash),
                ("x-amz-date", scope.time),
            ], bodyHash: bodyHash)
        #expect(signature([("Authorization", exampleSigner().authorization(for: request, in: scope))]) == expected)
    }

    @Test(arguments: [
        ("/a b/c+d", "/a%20b/c%2Bd"), ("/å/日本", "/%C3%A5/%E6%97%A5%E6%9C%AC"), ("/100%25", "/100%2525"),
        ("/a//./../b", "/a//./../b"), ("/-._~*'()!$&=?#", "/-._~%2A%27%28%29%21%24%26%3D%3F%23"),
    ])
    func aKeyIsEncodedOnce(_ key: String, _ expected: String) {
        #expect(encodedPath(Data(key.utf8)) == expected)
        let request = CanonicalRequest(
            method: "GET", path: encodedPath(Data(key.utf8)), query: "", headers: [], bodyHash: emptyHash)
        #expect(request.text.split(separator: "\n")[1] == expected)
    }

    @Test func aKeyThatIsNotUTF8IsEncoded() {
        #expect(encodedPath(Data([0x2F, 0xFF, 0x00])) == "/%FF%00")
    }

    @Test func aQueryIsEncodedAndSorted() {
        let items = [("prefix", "a b/+å"), ("delimiter", "/"), ("list-type", "2"), ("a", "2"), ("a", "1"), ("a-b", "")]
        #expect(encodedQuery(items) == "a=1&a=2&a-b=&delimiter=%2F&list-type=2&prefix=a%20b%2F%2B%C3%A5")
    }

    @Test func theAmazonHeadersAreSignedAndOthersAreNot() {
        let given: [HeaderPair] = [
            ("Host", "h"), ("Range", "bytes=0-9"), ("Content-Type", "text/plain"), ("If-None-Match", "*"),
            ("Content-MD5", "x"), ("X-Amz-Copy-Source", "/b/k"), ("x-amz-copy-source-range", "bytes=0-1"),
            ("x-amz-acl", "private"),
        ]
        let headers = exampleSigner(token: "the-token").headers(
            method: "PUT", path: "/k", query: "", headers: given, bodyHash: emptyHash, now: exampleTime)
        #expect(
            signedHeaders(headers)
                == "content-md5;host;x-amz-acl;x-amz-content-sha256;x-amz-copy-source;x-amz-copy-source-range;"
                + "x-amz-date;x-amz-security-token")
        #expect(headers.first { $0.name == "x-amz-security-token" }?.value == "the-token")
        let other = exampleSigner(token: "another-token").headers(
            method: "PUT", path: "/k", query: "", headers: given, bodyHash: emptyHash, now: exampleTime)
        #expect(signature(headers) != signature(other))
    }

    @Test func aRequestCanBeSignedAgain() {
        func sign(_ signer: RequestSigner, _ given: [HeaderPair]) -> [HeaderPair] {
            signer.headers(
                method: "GET", path: "/", query: "", headers: given, bodyHash: emptyHash, now: exampleTime)
        }
        let host: [HeaderPair] = [("Host", "h")]
        let earlier = sign(exampleSigner(token: "the-token", offset: 1000), host)
        let signer = exampleSigner(token: "the-token")
        #expect(signature(sign(signer, host + earlier)) == signature(sign(signer, host)))
    }

    @Test func theClockOffsetMovesTheSignature() {
        func sign(_ signer: RequestSigner, at seconds: Int64) -> [HeaderPair] {
            signer.headers(
                method: "GET", path: "/", query: "lifecycle=",
                headers: [("Host", "examplebucket.s3.amazonaws.com")], bodyHash: emptyHash,
                now: Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true))
        }
        // The clock is wrong by 1,000 s to either side, over midnight.
        for offset: Int64 in [1000, -1000] {
            let headers = sign(exampleSigner(offset: offset), at: exampleTime.seconds - offset)
            #expect(signature(headers) == "fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543")
            #expect(headers[1].value == "20130524T000000Z")
        }
        #expect(sign(exampleSigner(), at: exampleTime.seconds - 1000)[1].value == "20130523T234320Z")
    }

    @Test func noSecretIsLoggedOrDescribed() throws {
        let lines = Mutex<[String]>([])
        let log = Log(.s3Backend) { line in lines.withLock { $0.append("\(line)") } }
        let signer = exampleSigner(token: "planted-token", log: log)
        let headers = signer.headers(
            method: "GET", path: "/", query: "", headers: [("Host", "h")], bodyHash: emptyHash, now: exampleTime)
        var dumped = ""
        dump(signer, to: &dumped)
        let texts = lines.withLock { $0 } + [dumped, "\(signer)", String(reflecting: signer)]
        #expect(lines.withLock { $0.count } == 1)
        let key = SigningScope(seconds: exampleTime.seconds, region: "us-east-1", service: "s3").key(
            of: signer.secretKey
        ).withUnsafeBytes { Data($0) }
        for secret in [
            "wJalrXUtnFEMI", "planted-token", hexadecimal(key), key.base64EncodedString(),
            try #require(signature(headers)),
        ] {
            for text in texts { #expect(!text.contains(secret)) }
        }
    }

    /// RFC 4231, cases 1, 2, 3 and 6: a short key, a shorter one, bytes above 127 and a key longer than a block.
    @Test(arguments: [
        (
            Data(repeating: 0x0B, count: 20), Data("Hi There".utf8),
            "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
        ),
        (
            Data("Jefe".utf8), Data("what do ya want for nothing?".utf8),
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        ),
        (
            Data(repeating: 0xAA, count: 20), Data(repeating: 0xDD, count: 50),
            "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"
        ),
        (
            Data(repeating: 0xAA, count: 131), Data("Test Using Larger Than Block-Size Key - Hash Key First".utf8),
            "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"
        ),
    ])
    func theHMACIsRight(_ key: Data, _ message: Data, _ expected: String) {
        #expect(hexadecimal(hmacSHA256(key: Secret(bytes: key), message)) == expected)
    }
}
