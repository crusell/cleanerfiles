import Diagnostics
import Foundation
import HTTPTransport
import Synchronization
import VFS

struct S3Request {
    var method: String
    /// Empty for the service itself.
    var bucket = Data()
    /// Empty for the bucket itself.
    var key = Data()
    /// A value can be a key, which need not be UTF-8.
    var query: [(name: String, value: Data)] = []
    var headers: [HeaderPair] = []
    var body: Data?
    var isDownload = false
    /// For the operations in which the server copies.
    var isSlow = false
}

/// As of protocols.md section 2.4. Tests give shorter ones.
struct S3TimeLimits: Sendable {
    var reply = Duration.seconds(30)
    var dataStall = Duration.seconds(60)
}

/// A response that is not a success.
struct S3Refusal: Error, Equatable {
    let status: Int
    /// Of the error document. A response to `HEAD` has none.
    var code: String?
    /// See `HTTPResponse.retryAfter`.
    var retryAfter: Int?
}

/// Sends signed requests and corrects the region and the clock (protocols.md section 7.2).
final class S3Client: Sendable {
    private struct Corrections {
        var regions: [Data: String] = [:]
        var clockOffset: Int64 = 0
    }

    /// Of Amazon, in seconds.
    private static let allowedSkew: Int64 = 15 * 60

    let configuration: S3Configuration
    private let limits: S3TimeLimits
    private let transport: HTTPTransport
    private let signer: RequestSigner
    private let now: @Sendable () -> Date
    private let corrections = Mutex(Corrections())
    /// Says when the keys no longer work, for example because the session token has expired.
    let loginRefusal = LoginRefusal()

    init(
        _ configuration: S3Configuration, limits: S3TimeLimits = S3TimeLimits(), signer: RequestSigner,
        transport: HTTPTransport,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.limits = limits
        self.signer = signer
        self.transport = transport
        self.now = now
    }

    func invalidate() { transport.invalidate() }

    /// Sends the request and reads the whole answer, for one that is a document.
    func document(_ request: S3Request) async throws -> Data {
        try await contents(of: send(request), upTo: XMLTree.maximumSize)
    }

    /// Sends the request, for an answer that has nothing to read.
    @discardableResult
    func head(_ request: S3Request) async throws -> HTTPResponse {
        let response = try await send(request)
        _ = try await contents(of: response, upTo: XMLTree.maximumSize)
        return response
    }

    /// Sends a request with which the server makes an object or a part of it, and returns the ETag of that. It can take
    /// long, and an error can come with status 200.
    func result(_ request: S3Request) async throws -> String {
        var request = request
        request.isSlow = true
        let document = try await document(request)
        do { return try resultETag(document) } catch let error as S3Error {
            throw S3Refusal(status: 200, code: error.code)
        }
    }

    /// Returns the response if it is a success, else throws `S3Refusal` or `VFSError`.
    func send(_ request: S3Request) async throws -> HTTPResponse {
        let hash = hexadecimal(Digest.of(request.body ?? Data(), .sha256))
        var region = corrections.withLock { $0.regions[request.bucket] } ?? configuration.region
        var mayCorrectRegion = true
        var offset = corrections.withLock { $0.clockOffset }
        var mayCorrectClock = true
        while true {
            let response = try await exchange(request, hash: hash, region: region, clockOffset: offset)
            if (200..<300).contains(response.status) {
                if !mayCorrectRegion { keep(region, for: request.bucket) }
                if !mayCorrectClock { keep(offset) }
                return response
            }
            let error = try await errorDocument(response)
            let date = response["Date"].flatMap(Timestamp.init(httpDate:)).map { $0.seconds - time }
            // The answer to a HEAD has no code.
            let isSkewed =
                error?.code == "RequestTimeTooSkewed"
                || request.method == "HEAD" && response.status == 403
                    && date.map { abs($0 - offset) > Self.allowedSkew } == true
            if isSkewed {
                guard mayCorrectClock, let date else { throw VFSError.authenticationFailed(reason: "clock skew") }
                mayCorrectClock = false
                offset = date
                continue
            }
            // After a HEAD it can have been another reason.
            if !mayCorrectClock, request.method != "HEAD" { keep(offset) }
            var refusal = S3Refusal(status: response.status, code: error?.code, retryAfter: response.retryAfter)
            if response.status == 301 || response.status == 307
                || response.status == 400
                    && (request.method == "HEAD" || error?.code == "AuthorizationHeaderMalformed")
            {
                if mayCorrectRegion {
                    let answer = try await self.region(of: request.bucket, response, error, clockOffset: offset)
                    if let found = answer.region, found != region {
                        mayCorrectRegion = false
                        region = found
                        continue
                    }
                    if refusal.code == nil {
                        refusal.code = answer.code
                        refusal.retryAfter = answer.retryAfter
                    }
                }
            } else if !mayCorrectRegion {
                // It was the right one: the refusal is about something else.
                keep(region, for: request.bucket)
            }
            if refusal.endsTheLogin { loginRefusal.refuse(.authenticationFailed(reason: refusal.code ?? "")) }
            throw refusal
        }
    }

    private var time: Int64 { Int64(now().timeIntervalSince1970) }

    private func keep(_ region: String, for bucket: Data) {
        corrections.withLock { $0.regions[bucket] = region }
    }

    private func keep(_ clockOffset: Int64) { corrections.withLock { $0.clockOffset = clockOffset } }

    // MARK: - Corrections

    /// The region of the bucket, or the code and the stated time of the refusal to tell it.
    private func region(
        of bucket: Data, _ response: HTTPResponse, _ error: S3Error?, clockOffset: Int64
    ) async throws -> (region: String?, code: String?, retryAfter: Int?) {
        if let region = Self.named(by: response, error) { return (region, nil, nil) }
        // The list of the buckets belongs to none that could be asked about.
        guard !bucket.isEmpty else { return (nil, nil, nil) }
        let question = S3Request(method: "GET", bucket: bucket, query: [("location", Data())])
        let hash = hexadecimal(Digest.of(Data(), .sha256))
        let answer = try await exchange(
            question, hash: hash, region: configuration.region, clockOffset: clockOffset)
        guard answer.status == 200 else {
            let error = try await errorDocument(answer)
            return (Self.named(by: answer, error), error?.code, answer.retryAfter)
        }
        let region = try bucketRegion(await contents(of: answer, upTo: XMLTree.maximumSize))
        return (Self.isRegion(region) ? region : nil, nil, nil)
    }

    private static func named(by response: HTTPResponse, _ error: S3Error?) -> String? {
        [response["x-amz-bucket-region"], error?.region].compactMap(\.self).first(where: isRegion)
    }

    /// The text of a server becomes part of a header and, at Amazon, of the host.
    private static func isRegion(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && isHostLabel(text.utf8)
    }

    // MARK: - One exchange

    /// Sends the request once, and corrects nothing.
    func exchange(
        _ request: S3Request, hash: String, region: String, clockOffset: Int64
    ) async throws -> HTTPResponse {
        let address = try S3Address(configuration, bucket: request.bucket, key: request.key, region: region)
        let query = encodedQuery(request.query)
        var signer = signer
        signer.clockOffset = clockOffset
        let time = Timestamp(seconds: time, nanoseconds: 0, precision: .second, zoneKnown: true)
        let added = signer.headers(
            method: request.method, path: address.path, query: query,
            headers: request.headers + [("host", address.host)], bodyHash: hash, region: region, now: time)
        // Without a second encoding, or the path would not be the one that is signed.
        let text = "\(address.scheme)://\(address.host)\(address.path)" + (query.isEmpty ? "" : "?\(query)")
        guard let url = URL(string: text, encodingInvalidCharacters: false) else {
            throw VFSError.unsupported(operation: "this S3 endpoint")
        }
        var message = HTTPRequest(
            request.method, url,
            headers: Dictionary((request.headers + added).map { ($0.name, $0.value) }) { _, last in last },
            body: request.body.map { .data($0) })
        // The signature is for this URL only.
        message.followsRedirects = false
        // Some server or proxy would otherwise code what is stored without a coding.
        message.headers["Accept-Encoding"] = "identity"
        // URLSession calls the body of a POST a form otherwise, and AWS takes a form for a part of the signed query.
        if request.method == "POST", request.body != nil { message.headers["Content-Type"] = "application/xml" }
        message.isDownload = request.isDownload
        message.replyTimeout = limits.reply
        message.dataStall = limits.dataStall
        if request.isSlow {
            message.replyTimeout = .seconds(120)
            message.dataStall = .seconds(120)
        }
        return try await transport.send(message)
    }

    /// nil if there is none that can be read: the status tells enough.
    private func errorDocument(_ response: HTTPResponse) async throws -> S3Error? {
        do {
            return try S3Error(await contents(of: response, upTo: 64 << 10))
        } catch VFSError.protocolViolation {
            return nil
        }
    }

    func contents(of response: HTTPResponse, upTo limit: Int) async throws -> Data {
        var data = Data()
        while let part = try await response.body.read(upTo: 64 << 10) {
            data += part
            guard data.count <= limit else {
                await response.body.close()
                throw VFSError.protocolViolation(detail: "an answer that is too long")
            }
        }
        return data
    }
}
