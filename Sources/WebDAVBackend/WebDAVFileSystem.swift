import Diagnostics
import Foundation
import HTTPTransport
import Synchronization
import VFS

/// The files of a WebDAV server below the folder of its URL (protocols.md section 8).
final class WebDAVFileSystem: FileSystem {
    typealias NeedCredential = @Sendable (CredentialRequest) async throws -> Secret

    /// From here on the server is asked before the content is sent.
    private static let sizeToAskFor: UInt64 = 1 << 20

    let id: FileSystemID
    let client: WebDAVClient
    let profile: WebDAVProfile
    private let hasFreeSpace: Bool
    /// The server takes a backslash for a slash, so `a\b` would be the file `b` in `a`.
    private let refusesBackslash: Bool
    private let uploadName: @Sendable () -> String
    private let uploadPause: Duration
    /// The forms of the address to try in a `Destination`, until the server has taken one: a proxy may have changed the
    /// host or the scheme, which the server compares with its own.
    private let destinations: Mutex<[WebDAVAddress]>
    private let log: Log

    init(
        id: FileSystemID, client: WebDAVClient, profile: WebDAVProfile = .generic, hasFreeSpace: Bool,
        refusesBackslash: Bool = false,
        uploadName: @escaping @Sendable () -> String = { "cleaner-files-" + UUID().uuidString.lowercased() },
        uploadPause: Duration = .seconds(1), log: Log = Log(.webDAVBackend)
    ) {
        self.id = id
        self.client = client
        self.profile = profile
        self.hasFreeSpace = hasFreeSpace
        self.refusesBackslash = refusesBackslash
        self.uploadName = uploadName
        self.uploadPause = uploadPause
        destinations = Mutex(client.address.formsOfDestination)
        self.log = log
    }

    /// Returns when the server has shown the folder of the URL. Asks for the password if the server does. Without
    /// `checkServer` the system decides on the certificate.
    static func connect(
        _ configuration: WebDAVConfiguration, id: FileSystemID, limits: WebDAVTimeLimits = WebDAVTimeLimits(),
        checkServer: HTTPTransport.ServerTrustHook? = nil,
        needCredential: @escaping NeedCredential
    ) async throws -> WebDAVFileSystem {
        let client = try WebDAVClient(configuration, limits: limits, checkServer: checkServer) {
            try await needCredential(CredentialRequest(kind: .password, fileSystem: id, prompt: configuration.user))
        }
        do {
            let (answer, hasFreeSpace) = try await check(client)
            let profile =
                if let chosen = configuration.profile { chosen } else {
                    try await WebDAVProfile(of: client, header: { answer[$0] })
                }
            return WebDAVFileSystem(
                id: id, client: client, profile: profile, hasFreeSpace: hasFreeSpace,
                refusesBackslash: WebDAVProfile.takesBackslashForSlash(answer["Server"]))
        } catch {
            client.invalidate()
            throw error
        }
    }

    /// The answer about the root, and whether the server tells the free space.
    private static func check(_ client: WebDAVClient) async throws -> (HTTPResponse, hasFreeSpace: Bool) {
        do {
            let options = try await client.perform(.init(method: "OPTIONS", path: .root, isFolder: true))
            let methods = options["Allow"]?.uppercased().split { $0 == "," || $0 == " " }
            if options["DAV"] == nil, methods?.contains("PROPFIND") == false {
                throw VFSError.unsupported(operation: "PROPFIND")
            }
            let (response, root) = try await client.answer(
                ["resourcetype"] + WebDAVClient.quota, of: .root, isFolder: true)
            guard root.requested.isCollection else { throw VFSError.notADirectory(.root) }
            return (response, root.requested.availableBytes != nil)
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
            setModifiedOnWrite: profile.isCloud, setModified: false, posixPermissions: false, symlinks: false,
            trash: false,
            freeSpace: hasFreeSpace, maxConcurrentOperations: 4, readOnly: false, limited: false)
    }

    func makeName(_ display: String) throws -> FileName {
        let name = FileName(raw: Data(display.precomposedStringWithCanonicalMapping.utf8))
        guard name.isPathComponent, !isRefused(name) else { throw VFSError.nameInvalid(display) }
        return name
    }

    // MARK: - Reading

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await reporting("PROPFIND", directory) {
                        try await list(directory) { continuation.yield($0) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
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
        var date: [String: String] = [:]
        // Nextcloud refuses the first day of 1970, and what is before it.
        if profile.isCloud, let modified = options.modified, modified.seconds > 86_400 {
            date["X-OC-Mtime"] = String(modified.seconds)
        }
        if profile == .nextcloud, let size = options.expectedSize, size >= ChunkedUpload.smallestFile,
            let uploads = try CloudPaths(client.address.full(path))?.uploads
        {
            return try sendInChunks(path, size, options, uploads, date)
        }
        var request = WebDAVClient.Request(method: "PUT", path: path, headers: date)
        request.replyTimeout = Self.replyTimeout(for: options.expectedSize ?? 0)
        if let size = options.expectedSize, size >= Self.sizeToAskFor { request.headers["Expect"] = "100-continue" }
        var removeRemains: (@Sendable (UInt64) async -> Void)?
        if options.mode == .create {
            request.headers["If-None-Match"] = "*"
            removeRemains = { [client] in await Self.removeRemains(of: 0...$0, at: path, client) }
        }
        return WebDAVUpload(
            { [self, request, date] content in
                var request = request
                request.body = .stream(content, length: options.expectedSize)
                let response: HTTPResponse
                do { response = try await client.perform(request) } catch let refusal as WebDAVRefusal
                    where Self.makesNothing.contains(refusal.status)
                { throw WebDAVUpload.NothingToRemove(error: await uploadError(refusal, at: path)) } catch {
                    if (error as? WebDAVRefusal)?.status == 500, await isParentMissing(path) {
                        throw WebDAVUpload.NothingToRemove(error: VFSError.notFound(path))
                    }
                    throw failure(error, "PUT", at: path)
                }
                try checkDate(options, date, response)
            }, removeRemains: removeRemains)
    }

    /// nginx answers a `PUT` with `500` then.
    private func isParentMissing(_ path: VFSPath) async -> Bool {
        guard let parent = path.parent else { return false }
        do { return try await existing(parent) == nil } catch { return false }
    }

    private func sendInChunks(
        _ path: VFSPath, _ size: UInt64, _ options: WriteOptions, _ uploads: VFSPath, _ date: [String: String]
    ) throws -> WebDAVUpload {
        let upload = try ChunkedUpload(
            client, to: path, size: size, uploads: uploads, name: uploadName(), pause: uploadPause)
        return WebDAVUpload(
            { [self] content in
                let response: HTTPResponse?
                do {
                    response = try await upload.send(content, headers: date) {
                        guard options.mode != .create, let existing = try await existing(path) else { return false }
                        // It has come to be there in the meantime, and would go with all that is in it.
                        if existing.isCollection { throw VFSError.isADirectory(path) }
                        return true
                    }
                } catch { throw await uploadError(error, at: path) }
                try checkDate(options, date, response)
            },
            removeRemains: { [client] _ in
                // The server shows the file only when it has all of it.
                guard await upload.removeFolder(), options.mode == .create else { return }
                await Self.removeRemains(of: size...size, at: path, client)
            })
    }

    /// Removes what is left of an upload, if it has one of `sizes`. There was no file before it, but many servers show
    /// one only when it is complete, so another client can have made one meanwhile. One of another size is not ours. A
    /// pause waits for this.
    private static func removeRemains(of sizes: ClosedRange<UInt64>, at path: VFSPath, _ client: WebDAVClient) async {
        let limit = Duration.seconds(5)
        for _ in 0..<5 {
            guard
                let found = try? await client.properties(WebDAVClient.listed, of: path, replyTimeout: limit).requested,
                !found.isCollection, let size = found.size, sizes.contains(size)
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

    /// Throws if the file is complete, but without the date that `options` ask for. `date` is what was sent of it.
    /// Without a `response`, which was lost, a date that was sent counts as taken.
    private func checkDate(_ options: WriteOptions, _ date: [String: String], _ response: HTTPResponse?) throws {
        guard profile.isCloud, options.modified != nil else { return }
        if !date.isEmpty, response == nil || response?["X-OC-MTime"] == "accepted" { return }
        throw WebDAVUpload.NothingToRemove(error: .attributesNotSet)
    }

    /// A refusal with one of these statuses leaves no part of the file.
    private static let makesNothing: Set<Int> = [401, 403, 404, 405, 409, 412, 423, 429, 501]

    /// Answers the challenge if there is one.
    private func uploadError(_ error: any Error, at path: VFSPath) async -> VFSError {
        guard let refusal = error as? WebDAVRefusal, refusal.status == 401 else {
            return failure(error, "PUT", at: path)
        }
        return failure(await answerChallenge(refusal), "PUT", at: path)
    }

    /// The server lets everybody read, so nobody has been asked yet, or the login has run out. The folder exists: this
    /// only answers the challenge, and the next upload is let in. Returns the error of this one.
    private func answerChallenge(_ refusal: WebDAVRefusal) async -> any Error {
        var retryAfter: Int?
        do { try await client.perform(.init(method: "MKCOL", path: .root, isFolder: true)) } catch {
            guard let answer = error as? WebDAVRefusal else { return error }
            if answer.status == 401 { return refusal }
            retryAfter = answer.retryAfter
        }
        return client.answers.holdsPassword ? VFSError.serverBusy(retryAfter: retryAfter) : refusal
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
        request.headers["Overwrite"] = overwrite ? "T" : "F"
        try await reporting(method, from, target: to) { [request] in
            let addresses = destinations.withLock { $0 }
            var refusal: WebDAVRefusal?
            for address in addresses {
                var request = request
                request.headers["Destination"] = address.text(to, isFolder: isFolder)
                do {
                    try await client.perform(request)
                    if refusal != nil { destinations.withLock { $0 = [address] } }
                    return
                } catch let next as WebDAVRefusal {
                    if next.status == 502 {
                        refusal = next
                    } else if next.status == 400, refusal != nil || address != client.address {
                        // Apache wants a host.
                        refusal = refusal ?? next
                    } else if refusal?.status == 502 {
                        // This can come from the first request having been carried out, so the 502 counts. The next try
                        // begins with this form and gets the right error. Only a 412 shows that the server takes it: the
                        // others can come before a look at it.
                        let others = next.status == 412 ? [] : addresses.filter { $0 != address }
                        destinations.withLock { $0 = [address] + others }
                        refusal?.retryAfter = next.retryAfter
                        break
                    } else {
                        throw next
                    }
                }
            }
            if let refusal { throw refusal }
        }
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

    private func failure(_ error: any Error, _ method: String, at path: VFSPath, target: VFSPath? = nil) -> VFSError {
        vfsError(error, method, at: path, target: target, profile: profile)
    }

    @discardableResult
    private func reporting<Result>(
        _ method: String, _ path: VFSPath, target: VFSPath? = nil, _ body: () async throws -> Result
    ) async throws -> Result {
        do {
            try checkNames(path)
            if let target { try checkNames(target) }
            return try await body()
        } catch { throw failure(error, method, at: path, target: target) }
    }

    private func isRefused(_ name: FileName) -> Bool { refusesBackslash && name.raw.contains(UInt8(ascii: "\\")) }

    /// Before anything is sent.
    private func checkNames(_ path: VFSPath) throws {
        if let name = path.components.first(where: isRefused) { throw VFSError.nameInvalid(name.display) }
    }
}

private struct NoBytes: ByteSource {
    func read(upTo count: Int) -> Data? { nil }
    func close() {}
}
