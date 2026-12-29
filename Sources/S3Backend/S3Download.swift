import Foundation
import HTTPTransport
import VFS

/// An object as it is stored. `URLSession` would decode one with a content coding (protocols.md section 7.3).
actor S3Download: ByteSource {
    private let body: any ByteSource
    /// Read before the caller asks.
    private var first: Data?

    private init(_ body: any ByteSource, first: Data?) {
        self.body = body
        self.first = first
    }

    static func open(_ request: S3Request, offset: UInt64, _ client: S3Client) async throws -> S3Download {
        do {
            if offset > 0, let download = try await start(request, at: offset, client) { return download }
        } catch let refusal as S3Refusal where refusal.status == 416 {
            return S3Download(NoBytes(), first: nil)
        }
        var first = try await start(request, at: 0, client)
        #if !canImport(Darwin)
            // A download is made of ranges there, for which Garage ignores the query.
            if first == nil { first = try await start(request, at: 0, client, isDownload: false) }
        #endif
        guard let download = first else {
            throw VFSError.unsupported(operation: "read object with a content encoding")
        }
        try await download.skip(offset)
        return download
    }

    /// nil if the bytes would not be the stored ones.
    private static func start(
        _ request: S3Request, at offset: UInt64, _ client: S3Client, isDownload: Bool = true
    ) async throws -> S3Download? {
        var request = request
        request.isDownload = isDownload
        request.query.append(("response-content-encoding", Data("identity".utf8)))
        if offset > 0 { request.headers.append(("Range", "bytes=\(offset)-")) }
        do {
            let response = try await client.send(request)
            let coding = response["Content-Encoding"]?.lowercased() ?? "identity"
            // A server may ignore the range.
            guard ["", "identity"].contains(coding), offset == 0 || response.status == 206 else {
                await response.body.close()
                return nil
            }
            // `URLSession` can fail to decode only when the first bytes come.
            return S3Download(response.body, first: try await response.body.read(upTo: 64 << 10))
        } catch VFSError.other(domain: "http", code: URLError.Code.cannotDecodeRawData.rawValue, _) {
            return nil
        }
    }

    private func skip(_ count: UInt64) async throws {
        var left = count
        while left > 0, let part = try await read(upTo: Int(min(left, 256 << 10))) { left -= UInt64(part.count) }
    }

    func read(upTo count: Int) async throws -> Data? {
        guard let data = first else { return try await body.read(upTo: count) }
        first = data.count > count ? Data(data.dropFirst(count)) : nil
        return Data(data.prefix(count))
    }

    func close() async {
        first = nil
        await body.close()
    }
}

private struct NoBytes: ByteSource {
    func read(upTo count: Int) -> Data? { nil }
    func close() {}
}
