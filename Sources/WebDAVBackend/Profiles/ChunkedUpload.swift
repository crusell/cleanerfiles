import Foundation
import HTTPTransport
import Synchronization
import VFS

/// The chunked upload of Nextcloud, version 2: the parts go into a folder of their own, and a `MOVE` makes them the file.
final class ChunkedUpload: Sendable {
    /// From here on a file is sent in chunks.
    static let smallestFile: UInt64 = 64 << 20
    private static let mostChunks: UInt64 = 10_000

    /// So large that `mostChunks` are enough.
    static func chunkSize(for size: UInt64) -> UInt64 { max(32 << 20, (size + mostChunks - 1) / mostChunks) }

    private static let pause = Duration.seconds(1)

    private let files: WebDAVClient
    private let target: VFSPath
    /// Of the folder for the chunks.
    private let client: WebDAVClient
    private let size: UInt64
    /// The `MOVE` has failed, and the server may have made the file all the same.
    private let mayBeThere = Mutex(false)

    /// `uploads` is the folder for the uploads of the user, and `name` one that nothing in it has.
    init(_ client: WebDAVClient, to target: VFSPath, size: UInt64, uploads: VFSPath, name: String) throws {
        files = client
        self.target = target
        self.client = client.at(try uploads.appending(name))
        self.size = size
    }

    /// Returns when the server has the file, with the answer if there was one. `mayOverwrite` is asked at the end, and
    /// `headers` go with the `MOVE`.
    func send(
        _ content: any ByteSource, headers: [String: String], mayOverwrite: () async throws -> Bool
    ) async throws -> HTTPResponse? {
        try await client.perform(request("MKCOL", .root, isFolder: true))
        let chunkSize = Self.chunkSize(for: size)
        for (index, start) in stride(from: 0, to: size, by: UInt64.Stride(chunkSize)).enumerated() {
            let length = min(chunkSize, size - start)
            var chunk = request("PUT", try VFSPath.root.appending(String(format: "%05d", index + 1)))
            chunk.replyTimeout = WebDAVFileSystem.replyTimeout(for: length)
            chunk.body = .stream(Chunk(of: content, length: length), length: length)
            try await client.perform(chunk)
        }
        // This also waits until the writer has said that it was all.
        guard try await content.read(upTo: 1) == nil else {
            throw VFSError.protocolViolation(detail: "a file that is longer than it was said to be")
        }
        var move = request("MOVE", try VFSPath.root.appending(".file"))
        move.replyTimeout = WebDAVFileSystem.replyTimeout(for: size)
        move.headers["Overwrite"] = try await mayOverwrite() ? "T" : "F"
        move.headers.merge(headers) { $1 }
        do { return try await client.perform(move) } catch {
            let status = (error as? WebDAVRefusal)?.status
            mayBeThere.withLock { $0 = status.map { [500, 502, 503, 504].contains($0) } ?? true }
            let isLost = [502, 504].contains(status) || [.timedOut, .connectionLost].contains(error as? VFSError)
            guard isLost, try await isMade() else { throw error }
            return nil
        }
    }

    /// Whether the server makes the file although its answer was lost, as behind a proxy that does not wait so long. It
    /// removes the folder at the end.
    private func isMade() async throws -> Bool {
        let end = ContinuousClock.now + WebDAVFileSystem.replyTimeout(for: size)
        while ContinuousClock.now < end {
            try await Task.sleep(for: Self.pause)
            do { _ = try await client.properties(["resourcetype"], of: .root, isFolder: true) } catch let refusal
                as WebDAVRefusal where refusal.status == 404
            {
                let found = try? await files.properties(WebDAVClient.listed, of: target).requested
                return found?.isCollection == false && found?.size == size
            } catch { return false }
        }
        return false
    }

    /// Removes the chunks. Returns whether the server may have made the file of them before.
    func removeFolder() async -> Bool {
        var removal = request("DELETE", .root, isFolder: true)
        removal.replyTimeout = .seconds(5)
        _ = try? await client.perform(removal)
        return mayBeThere.withLock { $0 }
    }

    private func request(_ method: String, _ path: VFSPath, isFolder: Bool = false) -> WebDAVClient.Request {
        var request = WebDAVClient.Request(method: method, path: path, isFolder: isFolder)
        // With the size the server looks at the quota before it takes anything, and at the end whether all is there.
        request.headers = [
            "Destination": files.address.text(target, isFolder: false), "OC-Total-Length": String(size),
        ]
        return request
    }
}

/// The next `length` bytes of a source that goes on after them. The transport reads from one task.
private final class Chunk: ByteSource {
    private let source: any ByteSource
    private let left: Mutex<UInt64>

    init(of source: any ByteSource, length: UInt64) {
        self.source = source
        left = Mutex(length)
    }

    func read(upTo count: Int) async throws -> Data? {
        let count = min(UInt64(count), left.withLock { $0 })
        guard count > 0, let data = try await source.read(upTo: Int(count)) else { return nil }
        left.withLock { $0 -= UInt64(data.count) }
        return data
    }

    /// The other chunks need the source.
    func close() {}
}
