import Diagnostics
import Foundation
import HTTPTransport
import VFS

/// The files of a WebDAV server below the folder of its URL (protocols.md section 8).
final class WebDAVFileSystem: FileSystem {
    typealias NeedCredential = @Sendable (CredentialRequest) async throws -> Secret

    /// From here on the server is asked before the content is sent.
    private static let sizeToAskFor: UInt64 = 1 << 20

    let id: FileSystemID
    let client: WebDAVClient
    private let hasFreeSpace: Bool
    private let log: Log

    init(id: FileSystemID, client: WebDAVClient, hasFreeSpace: Bool, log: Log = Log(.webDAVBackend)) {
        self.id = id
        self.client = client
        self.hasFreeSpace = hasFreeSpace
        self.log = log
    }

    /// Returns when the server has shown the folder of the URL. Asks for the password if the server does. Without
    /// `checkServer` the system decides on the certificate.
    static func connect(
        _ configuration: WebDAVConfiguration, id: FileSystemID, checkServer: HTTPTransport.ServerTrustHook? = nil,
        needCredential: @escaping NeedCredential
    ) async throws -> WebDAVFileSystem {
        let client = try WebDAVClient(configuration, checkServer: checkServer) {
            try await needCredential(CredentialRequest(kind: .password, fileSystem: id, prompt: configuration.user))
        }
        do {
            return WebDAVFileSystem(id: id, client: client, hasFreeSpace: try await check(client))
        } catch {
            client.invalidate()
            throw error
        }
    }

    /// Whether the server tells the free space.
    private static func check(_ client: WebDAVClient) async throws -> Bool {
        do {
            let options = try await client.perform(.init(method: "OPTIONS", path: .root, isFolder: true))
            let methods = options["Allow"]?.uppercased().split { $0 == "," || $0 == " " }
            if options["DAV"] == nil, methods?.contains("PROPFIND") == false {
                throw VFSError.unsupported(operation: "PROPFIND")
            }
            let root = try await client.properties(["resourcetype"] + WebDAVClient.quota, of: .root, isFolder: true)
            guard root.requested.isCollection else { throw VFSError.notADirectory(.root) }
            return root.requested.availableBytes != nil
        } catch {
            // A server that refuses `OPTIONS` counts as one without `PROPFIND`.
            throw vfsError(error, "PROPFIND", at: .root)
        }
    }

    /// Ends every request and forgets the password. The file system cannot be used after it.
    func disconnect() { client.invalidate() }

    func capabilities(at path: VFSPath) -> Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: true, checksums: [],
            setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: false, trash: false,
            freeSpace: hasFreeSpace, maxConcurrentOperations: 4, readOnly: false, limited: false)
    }

    func makeName(_ display: String) throws -> FileName {
        let name = FileName(raw: Data(display.precomposedStringWithCanonicalMapping.utf8))
        guard name.isPathComponent else { throw VFSError.nameInvalid(display) }
        return name
    }

    // MARK: - Reading

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await list(directory) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: vfsError(error, "PROPFIND", at: directory))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func list(_ directory: VFSPath, _ yield: @escaping @Sendable ([Entry]) -> Void) async throws {
        let listing: MultistatusParser.Result
        do {
            listing = try await client.properties(
                WebDAVClient.listed, of: directory, isFolder: true, onMembers: yield)
        } catch let refusal as WebDAVRefusal {
            // Servers disagree on the address of a file with a slash after it.
            if let resource = try? await resource(directory), !resource.isCollection {
                throw VFSError.notADirectory(directory)
            }
            throw refusal
        }
        guard listing.requested.isCollection else { throw VFSError.notADirectory(directory) }
        if listing.unsafeNames + listing.unreadable > 0 {
            log.warning(
                """
                Left \(.public(String(listing.unsafeNames))) names out of a listing that no path can hold, and \
                \(.public(String(listing.unreadable))) without properties
                """)
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        let name = path.components.last ?? FileName(raw: Data("/".utf8))
        return try await reporting("PROPFIND", path) { try await resource(path).entry(named: name) }
    }

    private func resource(_ path: VFSPath) async throws -> DAVResource {
        try await client.properties(WebDAVClient.listed, of: path, isFolder: path == .root).requested
    }

    /// nil if there is nothing.
    private func existing(_ path: VFSPath) async throws -> DAVResource? {
        do { return try await resource(path) } catch let refusal as WebDAVRefusal where refusal.status == 404 {
            return nil
        }
    }

    func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await reporting("PROPFIND", path) {
            let folder = try await client.properties(WebDAVClient.quota, of: path, isFolder: true)
            guard let bytes = folder.requested.availableBytes else {
                throw VFSError.unsupported(operation: "freeSpace")
            }
            return bytes
        }
    }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await reporting("GET", path) {
            // Most servers answer the GET of a folder with a page about it.
            guard try await !resource(path).isCollection else { throw VFSError.isADirectory(path) }
            return try await open(path, from: offset)
        }
    }

    private func open(_ path: VFSPath, from offset: UInt64) async throws -> any ByteSource {
        var request = WebDAVClient.Request(method: "GET", path: path)
        request.isDownload = true
        if offset > 0 { request.headers["Range"] = "bytes=\(offset)-" }
        let response: HTTPResponse
        do {
            response = try await client.send(request)
        } catch let refusal as WebDAVRefusal where refusal.status == 416 && offset > 0 {
            return NoBytes()
        } catch VFSError.other(domain: "http", code: URLError.Code.cannotDecodeRawData.rawValue, _) {
            throw Self.isCoded
        }
        do { try check(response, from: offset) } catch {
            await response.body.close()
            throw error
        }
        return response.body
    }

    private static let isCoded = VFSError.unsupported(operation: "read file with a content encoding")

    /// Whether the body is the file from `offset` on.
    private func check(_ response: HTTPResponse, from offset: UInt64) throws {
        guard ["", "identity"].contains(response["Content-Encoding"]?.lowercased() ?? "") else { throw Self.isCoded }
        guard offset == 0 || response.status == 206 else { throw VFSError.unsupported(operation: "resume") }
        guard offset == 0 || response["Content-Range"]?.hasPrefix("bytes \(offset)-") == true else {
            throw VFSError.protocolViolation(detail: "another range than asked for")
        }
    }

    // MARK: - Writing

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        if case .resume = options.mode { throw VFSError.unsupported(operation: "resume") }
        try await reporting("PUT", path) {
            // Some servers ignore `If-None-Match`. The question also answers a new challenge, which the PUT cannot do.
            guard let existing = try await existing(path) else { return }
            if existing.isCollection { throw VFSError.isADirectory(path) }
            if options.mode == .create { throw VFSError.alreadyExists(path) }
        }
        var request = WebDAVClient.Request(method: "PUT", path: path)
        request.replyTimeout = Self.replyTimeout(for: options.expectedSize ?? 0)
        if let size = options.expectedSize, size >= Self.sizeToAskFor { request.headers["Expect"] = "100-continue" }
        var removeRemains: (@Sendable (UInt64) async -> Void)?
        if options.mode == .create {
            request.headers["If-None-Match"] = "*"
            removeRemains = { [client] in await Self.removeRemains(of: $0, at: path, client) }
        }
        return WebDAVUpload(
            { [self, request] content in
                var request = request
                request.body = .stream(content, length: options.expectedSize)
                try await put(request)
            }, removeRemains: removeRemains)
    }

    /// Removes what is left of an upload that has sent `sent` bytes. There was no file before it, but many servers show
    /// one only when it is complete, so another client can have made one meanwhile. A larger one is not ours. A pause
    /// waits for this.
    private static func removeRemains(of sent: UInt64, at path: VFSPath, _ client: WebDAVClient) async {
        let limit = Duration.seconds(5)
        for _ in 0..<5 {
            guard
                let found = try? await client.properties(WebDAVClient.listed, of: path, replyTimeout: limit).requested,
                !found.isCollection, let size = found.size, size <= sent
            else { return }
            do {
                try await client.perform(.init(method: "DELETE", path: path, replyTimeout: limit))
            } catch let refusal as WebDAVRefusal where refusal.status == 423 {
                // SFTPGo has not ended the upload yet.
                try? await Task.sleep(for: .milliseconds(200))
                continue
            } catch {}
            return
        }
    }

    /// A refusal with one of these statuses leaves no part of the file.
    private static let makesNothing: Set<Int> = [401, 403, 404, 405, 409, 412, 423, 429, 501]

    private func put(_ request: WebDAVClient.Request) async throws {
        do { try await client.perform(request) } catch let refusal as WebDAVRefusal
            where Self.makesNothing.contains(refusal.status)
        {
            let error = refusal.status == 401 ? await answerChallenge(refusal) : refusal
            throw WebDAVUpload.NothingMade(error: vfsError(error, "PUT", at: request.path))
        } catch { throw vfsError(error, "PUT", at: request.path) }
    }

    /// The server lets everybody read, so nobody has been asked yet, or the login has run out. The folder exists: this
    /// only answers the challenge, and the next upload is let in. Returns the error of this one.
    private func answerChallenge(_ refusal: WebDAVRefusal) async -> any Error {
        do { try await client.perform(.init(method: "MKCOL", path: .root, isFolder: true)) } catch {
            guard let answer = error as? WebDAVRefusal else { return error }
            if answer.status == 401 { return refusal }
        }
        return client.answers.holdsPassword ? VFSError.serverBusy : refusal
    }

    func createDirectory(_ path: VFSPath) async throws {
        try await reporting("MKCOL", path) {
            // rclone says that it has made a folder that was there.
            guard try await existing(path) == nil else { throw VFSError.alreadyExists(path) }
            try await client.perform(.init(method: "MKCOL", path: path, isFolder: true))
        }
    }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        let isFolder = try await stat(from, followSymlinks: false).kind == .directory
        guard from != to else { return }
        var replaces = false
        if overwrite {
            // The server would remove a folder with all that is in it.
            let existing = try await reporting("PROPFIND", to) { try await self.existing(to) }
            if existing?.isCollection == true { throw VFSError.isADirectory(to) }
            if existing != nil, isFolder { throw VFSError.notADirectory(to) }
            replaces = existing != nil
        }
        try await transfer("MOVE", from, to: to, isFolder: isFolder, overwrite: replaces)
    }

    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        let source = try await stat(from, followSymlinks: false)
        // The server would copy all that is in it.
        guard source.kind != .directory else { throw VFSError.unsupported(operation: "copy folder") }
        try await transfer("COPY", from, to: to, isFolder: false, overwrite: false, size: source.size ?? 0)
    }

    /// The server says nothing until it has finished, so it gets time for `size` bytes that it copies.
    private func transfer(
        _ method: String, _ from: VFSPath, to: VFSPath, isFolder: Bool, overwrite: Bool, size: UInt64 = 0
    ) async throws {
        var request = WebDAVClient.Request(method: method, path: from, isFolder: isFolder)
        request.replyTimeout = Self.replyTimeout(for: size)
        request.headers["Destination"] = client.address.text(to, isFolder: isFolder)
        request.headers["Overwrite"] = overwrite ? "T" : "F"
        try await reporting(method, from, target: to) { [request] in try await client.perform(request) }
    }

    /// For a server that copies the file, or passes it on when all of it is there: 10 MB/s at least.
    static func replyTimeout(for size: UInt64) -> Duration { .seconds(120 + size / 10_000_000) }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) throws {
        let names: [(String, Bool)] = [
            ("modified", changes.modified != nil), ("created", changes.created != nil),
            ("permissions", changes.permissions != nil), ("owner", changes.owner != nil),
            ("group", changes.group != nil), ("locked", changes.locked != nil), ("tags", changes.tags != nil),
        ]
        if let first = names.first(where: \.1) { throw VFSError.unsupported(operation: first.0) }
    }

    func remove(_ path: VFSPath) async throws {
        guard path != .root else { throw VFSError.unsupported(operation: "remove the root folder") }
        try await reporting("DELETE", path) {
            // The server would remove a folder with all that is in it, also what no path can hold.
            let found = try await client.properties(["resourcetype"], of: path, onMembers: { _ in })
            guard found.responses == 1 else { throw VFSError.directoryNotEmpty(path) }
            try await client.perform(
                .init(method: "DELETE", path: path, isFolder: found.requested.isCollection, replyTimeout: .seconds(120))
            )
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func reporting<Result>(
        _ method: String, _ path: VFSPath, target: VFSPath? = nil, _ body: () async throws -> Result
    ) async throws -> Result {
        do { return try await body() } catch { throw vfsError(error, method, at: path, target: target) }
    }
}

private struct NoBytes: ByteSource {
    func read(upTo count: Int) -> Data? { nil }
    func close() {}
}
