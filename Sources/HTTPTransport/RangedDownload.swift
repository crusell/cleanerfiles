#if !canImport(Darwin)
    import Foundation
    import VFS

    /// One download in ranges, for FoundationNetworking, where nothing holds back a server that sends one large body
    /// (spike S8). For the caller it looks like one response. A server that knows no ranges sends all at once.
    actor RangedDownload: ByteSource {
        typealias Send = @Sendable (HTTPRequest) async throws -> HTTPResponse

        private static let rangeSize: UInt64 = 8 << 20

        private let request: HTTPRequest
        private let send: Send
        private let end: UInt64  // one past the last byte wanted
        private let tag: String?
        private var next: UInt64
        private var part: any ByteSource

        static func start(_ request: HTTPRequest, _ send: @escaping Send) async throws -> HTTPResponse {
            // Another kind of range is small or rare enough to go as it is.
            let range = request.headers.first { $0.key.lowercased() == "range" }?.value
            guard let start = range.map(openStart) ?? .some(0) else { return try await send(request) }
            let response = try await send(ranged(request, from: start, to: start + rangeSize))
            let content = ContentRange(response)
            // No byte lies in the first range of an empty file, and a part of unknown length does not tell what is left.
            if response.status == 416 && range == nil || response.status == 206 && content?.start != start {
                await response.body.close()
                return try await send(request)
            }
            guard response.status == 206, let content else { return response }
            var headers = response.headers
            headers["content-length"] = String(content.total - start)
            headers["content-range"] = range == nil ? nil : "bytes \(start)-\(content.total - 1)/\(content.total)"
            return HTTPResponse(
                status: range == nil ? 200 : 206, url: response.url, headers: headers,
                body: RangedDownload(request: request, send: send, first: response, content: content))
        }

        private init(request: HTTPRequest, send: @escaping Send, first: HTTPResponse, content: ContentRange) {
            self.request = request
            self.send = send
            end = content.total
            tag = first["ETag"]
            next = content.end
            part = first.body
        }

        func read(upTo count: Int) async throws -> Data? {
            while true {
                if let data = try await part.read(upTo: count) { return data }
                guard next < end else { return nil }
                let response = try await send(Self.ranged(request, from: next, to: min(next + Self.rangeSize, end)))
                guard response.status == 206, let content = ContentRange(response), content.start == next,
                    content.end > next, content.total == end, response["ETag"] == tag
                else {
                    // The file has changed in the meantime, or the server has given up.
                    await response.body.close()
                    throw VFSError.connectionLost
                }
                part = response.body
                next = content.end
            }
        }

        func close() async {
            next = end
            await part.close()
        }

        private static func ranged(_ request: HTTPRequest, from start: UInt64, to end: UInt64) -> HTTPRequest {
            var request = request
            request.headers = request.headers.filter { $0.key.lowercased() != "range" }
            request.headers["Range"] = "bytes=\(start)-\(end - 1)"
            return request
        }

        /// The start in `bytes=<start>-`.
        private static func openStart(_ range: String) -> UInt64? {
            guard range.hasPrefix("bytes="), range.hasSuffix("-") else { return nil }
            return UInt64(range.dropFirst(6).dropLast())
        }

        /// `bytes <start>-<last>/<total>`
        private struct ContentRange {
            let start: UInt64
            let end: UInt64
            let total: UInt64

            init?(_ response: HTTPResponse) {
                guard let text = response["Content-Range"], text.hasPrefix("bytes ") else { return nil }
                let numbers = text.dropFirst(6).split { $0 == "-" || $0 == "/" }.map { UInt64($0) }
                guard numbers.count == 3, let start = numbers[0], let last = numbers[1], let total = numbers[2],
                    start <= last, last < total
                else { return nil }
                self.start = start
                end = last + 1
                self.total = total
            }
        }
    }
#endif
