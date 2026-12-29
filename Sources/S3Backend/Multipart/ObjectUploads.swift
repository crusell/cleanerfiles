import Foundation
import HTTPTransport
import VFS

/// The parts of an upload that the server holds, from the first on and without a gap.
struct StoredParts {
    let uploadID: String
    let etags: [String]
    let partSize: Int
    let byteCount: UInt64
    /// It can only be the last one of the object.
    let lastIsShort: Bool

    /// nil unless they are what a sink leaves (protocols.md section 7.4).
    init?(_ uploadID: String, _ parts: [UploadedPart]) {
        guard let first = parts.first, let last = parts.last, parts.map(\.number) == Array(1...parts.count),
            // More than a sink holds in memory.
            first.size > 0, first.size <= PartSizes.largestPart, last.size > 0, last.size <= first.size,
            parts.dropLast().allSatisfy({ $0.size == first.size })
        else { return nil }
        self.uploadID = uploadID
        etags = parts.map(\.etag)
        partSize = Int(first.size)
        byteCount = parts.reduce(0) { $0 + $1.size }
        lastIsShort = last.size < first.size
    }

    /// Whether the parts can become an object of this size.
    func canHold(_ size: UInt64?) -> Bool {
        guard let size else { return !lastIsShort }
        return size == byteCount || size > byteCount && !lastIsShort && size <= UInt64(partSize * PartSizes.mostParts)
    }
}

/// The requests that make the object of one key, at once or in parts.
struct ObjectUploads: Sendable {
    let client: S3Client
    let place: Place

    /// Makes the object with one request.
    func put(_ content: Data) async throws {
        var request = place.request("PUT")
        request.body = content
        request.headers = headersOfNewObjects
        try await client.head(request)
    }

    /// Returns the id of a new multipart upload. `headers` describe the object.
    func create(_ headers: [HeaderPair] = []) async throws -> String {
        var request = place.request("POST")
        request.query = [("uploads", Data())]
        request.headers = headers + headersOfNewObjects
        return try uploadID(await client.document(request))
    }

    private var headersOfNewObjects: [HeaderPair] {
        client.configuration.sendsACLHeaders ? [("x-amz-acl", "private")] : []
    }

    /// Returns the ETag of the part.
    func upload(_ content: Data, part number: Int, of id: String) async throws -> String {
        var request = self.request("PUT", id, part: number)
        request.body = content
        guard let etag = try await client.head(request)["ETag"] else {
            throw VFSError.protocolViolation(detail: "a part without an ETag")
        }
        return etag
    }

    func complete(_ id: String, _ etags: [String]) async throws {
        var request = self.request("POST", id)
        request.body = completeUploadBody(etags.enumerated().map { ($0.offset + 1, $0.element) })
        do { _ = try await client.result(request) } catch {
            // Only the answer was lost if the object is there.
            guard let expected = multipartETag(etags),
                let object = try? await client.head(place.request("HEAD")), object["ETag"] == expected
            else { throw error }
        }
    }

    func abort(_ id: String) async throws {
        do { try await client.head(request("DELETE", id)) } catch let refusal as S3Refusal where refusal.status == 404 {
            // Garage drops the older uploads of a key when another one completes.
        }
    }

    /// For a caller that does not wait and may have been cancelled.
    func abortInBackground(_ id: String) { Task { try? await abort(id) } }

    // MARK: - What the server holds

    /// The parts that a write can go on from; nil if there are none.
    func continuable() async throws -> StoredParts? {
        guard let newest = try await newest() else { return nil }
        return try await parts(of: newest)
    }

    /// Aborts what `continuable` finds. Any other can belong to somebody else, and the engine cannot ask about it.
    func abortStale() async throws {
        guard let stored = try await continuable() else { return }
        // Keys that may not abort can still write.
        _ = try await told { try await abort(stored.uploadID) }
    }

    /// The upload that was started last; nil if there is none, or if more than one share the time.
    private func newest() async throws -> String? {
        var uploads: [UploadListing.Upload] = []
        var marker: UploadListing.Marker?
        repeat {
            var request = S3Request(method: "GET", bucket: place.bucket)
            request.query = [
                ("uploads", Data()), ("encoding-type", Data("url".utf8)), ("prefix", place.key),
            ]
            if let marker {
                request.query.append(("key-marker", marker.key))
                if let id = marker.uploadID { request.query.append(("upload-id-marker", Data(id.utf8))) }
            }
            guard let page = try await told({ try UploadListing(await client.document(request)) }) else { return nil }
            uploads += page.uploads.filter { $0.key == place.key }
            guard page.next != marker else { break }
            marker = page.next
        } while marker != nil
        func time(_ upload: UploadListing.Upload) -> (Int64, Int32) {
            upload.initiated.map { ($0.seconds, $0.nanoseconds) } ?? (.min, 0)
        }
        guard let last = uploads.max(by: { time($0) < time($1) }), uploads.count(where: { time($0) == time(last) }) == 1
        else { return nil }
        return last.id
    }

    private func parts(of id: String) async throws -> StoredParts? {
        var parts: [UploadedPart] = []
        var marker: Int?
        repeat {
            var request = self.request("GET", id)
            if let marker { request.query.append(("part-number-marker", Data(String(marker).utf8))) }
            guard let page = try await told({ try PartListing(await client.document(request)) }) else { return nil }
            parts += page.parts
            guard page.nextMarker != marker else { break }
            marker = page.nextMarker
        } while marker != nil
        return StoredParts(id, parts)
    }

    /// nil if the server does not do it: there is no such thing, the keys may only write, or the store does not know the
    /// request and says so or sends another document. An upload cannot be continued then, but it can be made.
    private func told<Page>(_ list: () async throws -> Page) async throws -> Page? {
        do { return try await list() } catch let refusal as S3Refusal
            where [403, 404, 405, 501].contains(refusal.status) || refusal.code == "NotImplemented"
        {
            // With other keys there could be something.
            if refusal.isAboutTheKeys { throw refusal }
            return nil
        } catch VFSError.protocolViolation {
            return nil
        }
    }

    // MARK: - Copying

    /// Makes the object from ranges of another one. `head` is the answer to HeadObject for that one. It can take hours,
    /// so `checkPath` looks at the end whether the object may be made.
    func copy(
        from source: Place, _ head: HTTPResponse, size: UInt64, partSize: UInt64,
        progress: (@Sendable (_ bytesDone: UInt64) -> Void)?, checkPath: () async throws -> Void
    ) async throws {
        // CopyObject takes them over by itself, and after a move there is no other place to find them.
        let tags = try await tags(of: source)
        let id = try await create(
            head.describingHeaders + (tags.isEmpty ? [] : [("x-amz-tagging", encodedQuery(tags))]))
        do {
            var etags: [String] = []
            for start in stride(from: 0, to: size, by: UInt64.Stride(partSize)) {
                let end = min(start + partSize, size)
                var request = self.request("PUT", id, part: etags.count + 1)
                request.headers = [source.copySource, ("x-amz-copy-source-range", "bytes=\(start)-\(end - 1)")]
                // Or the parts could come from two versions.
                if let etag = head["ETag"] { request.headers.append(("x-amz-copy-source-if-match", etag)) }
                etags.append(try await client.result(request))
                progress?(end)
            }
            try await checkPath()
            try await complete(id, etags)
        } catch {
            // Nobody continues it.
            abortInBackground(id)
            throw error
        }
    }

    /// None if the store has no tags. That the keys may not read them is an error: there can be some.
    func tags(of object: Place) async throws -> [(name: String, value: Data)] {
        var request = object.request("GET")
        request.query = [("tagging", Data())]
        do { return try objectTags(await client.document(request)) } catch let refusal as S3Refusal
            where [404, 405, 501].contains(refusal.status) || refusal.code == "NotImplemented"
        {
            return []
        } catch VFSError.protocolViolation {
            return []
        }
    }

    private func request(_ method: String, _ id: String, part: Int? = nil) -> S3Request {
        var request = place.request(method)
        request.query = [("uploadId", Data(id.utf8))]
        if let part { request.query.append(("partNumber", Data(String(part).utf8))) }
        return request
    }
}

extension Place {
    var copySource: HeaderPair { ("x-amz-copy-source", "/" + encodedPath(bucket + Data("/".utf8) + key)) }
}

extension HTTPResponse {
    /// What CopyObject takes over from the source by itself.
    fileprivate var describingHeaders: [HeaderPair] {
        let names: Set = [
            "cache-control", "content-disposition", "content-encoding", "content-language", "content-type", "expires",
        ]
        return headers.filter { names.contains($0.key) || $0.key.hasPrefix("x-amz-meta-") }.map { ($0.key, $0.value) }
    }
}

/// The ETag of an object in parts, as every known store makes it. nil if those of the parts are something else.
func multipartETag(_ etags: [String]) -> String? {
    var digests = Data()
    for etag in etags {
        var digits = etag.filter { $0 != "\"" }[...]
        while !digits.isEmpty {
            guard let byte = UInt8(digits.prefix(2), radix: 16) else { return nil }
            digests.append(byte)
            digits = digits.dropFirst(2)
        }
    }
    return "\"\(hexadecimal(Digest.of(digests, .md5)))-\(etags.count)\""
}
