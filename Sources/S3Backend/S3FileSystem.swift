import Diagnostics
import Foundation
import HTTPTransport
import VFS

/// Objects of an S3 store as files. The first component of a path is the bucket (protocols.md section 7).
final class S3FileSystem: FileSystem {
    typealias NeedCredential = @Sendable (CredentialRequest) async throws -> Secret

    private static let mostInOneRemoval = 1000

    let id: FileSystemID
    let client: S3Client
    private let sizes: PartSizes
    private let log: Log

    init(id: FileSystemID, client: S3Client, sizes: PartSizes = PartSizes(), log: Log = Log(.s3Backend)) {
        self.id = id
        self.client = client
        self.sizes = sizes
        self.log = log
    }

    /// Asks for the keys and returns when one signed request has succeeded. Without `checkServer` the system decides on
    /// the certificate.
    static func connect(
        _ configuration: S3Configuration, id: FileSystemID, limits: S3TimeLimits = S3TimeLimits(),
        checkServer: HTTPTransport.ServerTrustHook? = nil, sizes: PartSizes = PartSizes(),
        needCredential: NeedCredential
    ) async throws -> S3FileSystem {
        let secretKey = try await needCredential(
            CredentialRequest(kind: .s3SecretKey, fileSystem: id, prompt: configuration.accessKeyID))
        let sessionToken =
            configuration.usesSessionToken
            ? try await needCredential(
                CredentialRequest(kind: .s3SessionToken, fileSystem: id, prompt: configuration.accessKeyID)) : nil
        let signer = RequestSigner(
            accessKeyID: configuration.accessKeyID, secretKey: secretKey, sessionToken: sessionToken)
        let client = S3Client(
            configuration, limits: limits, signer: signer, transport: HTTPTransport(checkServer: checkServer))
        let fileSystem = S3FileSystem(id: id, client: client, sizes: sizes)
        do {
            try await fileSystem.check()
        } catch {
            client.invalidate()
            throw error
        }
        return fileSystem
    }

    func check() async throws {
        try await reporting(.root, "connect") {
            if let bucket = client.configuration.bucket {
                _ = try await page(Place(bucket: Data(bucket.utf8)), most: 1)
            } else {
                _ = try await buckets()
            }
        }
    }

    /// Ends every request. The file system cannot be used after it.
    func disconnect() { client.invalidate() }

    func capabilities(at path: VFSPath) -> Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: false,
            sinkPublishesAtomically: true, bulkRemove: true, copyWithinFileSystem: true, checksums: [],
            setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: false, trash: false,
            // The entries of the root are buckets, which are neither made nor removed.
            freeSpace: false, maxConcurrentOperations: 4, readOnly: path == .root, limited: false)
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
                    try await reporting(directory, "list") {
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

    private func list(_ directory: VFSPath, _ yield: ([Entry]) -> Void) async throws {
        guard let place = Place(directory) else {
            let (entries, unsafeNames) = try await buckets()
            warn(unsafeNames)
            if !entries.isEmpty { yield(entries) }
            return
        }
        var token: String?
        var held: [ObjectListing.Object] = []
        var unsafeNames = 0
        var isEmpty = true
        repeat {
            var page = try await page(place, most: 1000, delimiter: "/", after: token)
            isEmpty = isEmpty && page.isEmpty
            token = page.nextToken
            page.objects = held + page.objects
            held = token == nil ? [] : page.removeObjectsBeforeTheirFolders()
            let (entries, left) = page.entries(in: place.prefix)
            unsafeNames += left
            if !entries.isEmpty { yield(entries) }
        } while token != nil
        warn(unsafeNames)
        // A bucket can be empty. A folder is there only through what is in it, and its marker counts.
        if isEmpty, !place.key.isEmpty {
            guard try await object(place) != nil else { throw VFSError.notFound(directory) }
            throw VFSError.notADirectory(directory)
        }
    }

    private func warn(_ unsafeNames: Int) {
        guard unsafeNames > 0 else { return }
        log.warning("Left \(.public(String(unsafeNames))) names out of a listing that no path can hold")
    }

    private func buckets() async throws -> (entries: [Entry], unsafeNames: Int) {
        if let bucket = client.configuration.bucket {
            return ([.folder(FileName(raw: Data(bucket.utf8)))], 0)
        }
        let listing = try BucketListing(await client.document(S3Request(method: "GET")))
        return (listing.entries, listing.unsafeNames)
    }

    private func page(
        _ place: Place, most: Int, delimiter: String? = nil, after token: String? = nil
    ) async throws -> ObjectListing {
        var request = S3Request(method: "GET", bucket: place.bucket)
        request.query = [
            ("list-type", Data("2".utf8)), ("max-keys", Data(String(most).utf8)),
            ("encoding-type", Data("url".utf8)), ("prefix", place.prefix),
        ]
        if let delimiter { request.query.append(("delimiter", Data(delimiter.utf8))) }
        if let token { request.query.append(("continuation-token", Data(token.utf8))) }
        return try ObjectListing(await client.document(request))
    }

    /// Whether there is a folder: a marker, or anything below it.
    private func isFolder(_ place: Place) async throws -> Bool {
        let page = try await firstKeys(place, most: 1)
        return !page.isEmpty
    }

    /// The first page that is not empty, or the last. A server can send an empty one although keys follow.
    private func firstKeys(_ place: Place, most: Int) async throws -> ObjectListing {
        var page = try await page(place, most: most)
        while page.isEmpty, let token = page.nextToken {
            page = try await self.page(place, most: most, after: token)
        }
        return page
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        guard let place = Place(path), let name = path.components.last else {
            return .folder(FileName(raw: Data("/".utf8)))
        }
        return try await reporting(path, "stat") {
            if place.key.isEmpty {
                _ = try await page(place, most: 1)
                return .folder(name)
            }
            let object = try await object(place)
            // A folder takes the name from an object beside it, as in a listing. Or a job on the folder that is shown
            // would take the object that is not.
            if try await isFolder(place) { return .folder(name) }
            guard let object else { throw VFSError.notFound(path) }
            var details: [String: String] = [:]
            details["etag"] = object["ETag"]
            // The header is left out for this class; a listing names it.
            details["storageClass"] = object["x-amz-storage-class"] ?? "STANDARD"
            return Entry(
                name: name, kind: .file, size: object["Content-Length"].flatMap(UInt64.init),
                modified: object["Last-Modified"].flatMap(Timestamp.init(httpDate:)),
                isHidden: name.isHidden, backendSpecific: details)
        }
    }

    /// The answer to HeadObject; nil if there is no such object.
    private func object(_ place: Place) async throws -> HTTPResponse? {
        do {
            return try await client.head(place.request("HEAD"))
        } catch let refusal as S3Refusal where refusal.status == 404 {
            return nil
        }
    }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        guard let place = Place(path), !place.key.isEmpty else { throw VFSError.isADirectory(path) }
        return try await reporting(path, "read") {
            try await missing(place, path, orFolder: .isADirectory(path)) {
                try await S3Download.open(place.request("GET"), offset: offset, client)
            }
        }
    }

    /// Runs `body`. If there is no such object, tells whether there is a folder.
    private func missing<Result>(
        _ place: Place, _ path: VFSPath, orFolder error: VFSError, _ body: () async throws -> Result
    ) async throws -> Result {
        do {
            return try await body()
        } catch let refusal as S3Refusal where refusal.status == 404 {
            throw try await isFolder(place) ? error : VFSError.notFound(path)
        }
    }

    // MARK: - Writing

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        let place = try object(at: path)
        let partSize = try sizes.part(for: options.expectedSize)
        // Which of the uploads of a key is the caller's own cannot be told without its id.
        if case .resume = options.mode, options.uploadID == nil { throw VFSError.unsupported(operation: "resume") }
        let uploads = ObjectUploads(client: client, place: place)
        let (stored, created) = try await reporting(path, "write") { () -> (StoredParts?, String?) in
            // First, because the upload is to go also if the object cannot be made.
            if options.mode == .truncate, let id = options.uploadID { try await uploads.giveUp(id) }
            try await checkFree(place, path, options.mode)
            if case .resume(let offset) = options.mode {
                guard let id = options.uploadID, let stored = try await uploads.parts(of: id),
                    stored.byteCount == offset, stored.canHold(options.expectedSize)
                else { throw VFSError.unsupported(operation: "resume") }
                return (stored, nil)
            }
            // At once if it is sure to be needed, so that the caller can save the id before the first byte is sent.
            guard let size = options.expectedSize, size > partSize else { return (nil, nil) }
            return (nil, try await uploads.create())
        }
        return S3ObjectSink(
            uploads, path, partSize: partSize, expectedSize: options.expectedSize, created: created, continuing: stored
        ) { [self] in try await checkFree(place, path, options.mode) }
    }

    /// Whether an object may be made there.
    private func checkFree(_ place: Place, _ path: VFSPath, _ mode: WriteOptions.Mode) async throws {
        // `If-None-Match` does not do it: Garage ignores it.
        if mode == .create, try await object(place) != nil { throw VFSError.alreadyExists(path) }
        // An object beside a folder of its name is in no listing.
        if try await isFolder(place) { throw VFSError.isADirectory(path) }
    }

    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        guard let place = Place(path), !place.key.isEmpty else { return nil }
        return try await reporting(path, "resume") {
            try await ObjectUploads(client: client, place: place).parts(of: uploadID)?.byteCount
        }
    }

    /// Where an object may be made.
    private func object(at path: VFSPath) throws -> Place {
        guard let place = Place(path), !place.key.isEmpty else {
            throw VFSError.unsupported(operation: "create bucket")
        }
        return place
    }

    func createDirectory(_ path: VFSPath) async throws {
        let place = try object(at: path)
        try await reporting(path, "create folder") {
            if try await object(place) != nil { throw VFSError.alreadyExists(path) }
            if try await isFolder(place) { throw VFSError.alreadyExists(path) }
            try await ObjectUploads(client: client, place: place.marker).put(Data())
        }
    }

    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await copy(from, to: to, .create, "copy folder", progress)
    }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        // The object would be removed after its copy onto itself.
        guard from != to else {
            _ = try await stat(from, followSymlinks: false)
            return
        }
        let target = try object(at: to)
        try await reporting(to, "rename") {
            if !overwrite, try await object(target) != nil { throw VFSError.alreadyExists(to) }
            if try await isFolder(target) {
                throw overwrite ? VFSError.isADirectory(to) : VFSError.alreadyExists(to)
            }
        }
        // Before the copy: an object of the name of a folder is in no listing, and would be moved in its place.
        if let place = Place(from), !place.key.isEmpty {
            try await reporting(from, "rename") {
                if try await isFolder(place) { throw VFSError.unsupported(operation: "rename folder") }
            }
        }
        let source = try await copy(from, to: to, overwrite ? .truncate : .create, "rename folder")
        try await reporting(from, "rename") {
            do { try await client.head(source.request("DELETE")) } catch {
                // Only the answer was lost.
                guard try await object(source) != nil else { return }
                // A repeat would find the copy and fail. It goes only if the server has refused: after another error
                // the source could still be removed.
                if !overwrite, let refusal = error as? S3Refusal, refusal.status < 500 || refusal.status == 503 {
                    _ = try? await client.head(target.request("DELETE"))
                }
                throw error
            }
        }
    }

    /// Copies an object. `folder` names the operation that is refused for a folder.
    @discardableResult
    private func copy(
        _ from: VFSPath, to: VFSPath, _ mode: WriteOptions.Mode, _ folder: String,
        _ progress: (@Sendable (_ bytesDone: UInt64) -> Void)? = nil
    ) async throws -> Place {
        let target = try object(at: to)
        guard let source = Place(from), !source.key.isEmpty else { throw VFSError.unsupported(operation: folder) }
        try await reporting(from, "copy") {
            let object = try await missing(source, from, orFolder: .unsupported(operation: folder)) {
                try await client.head(source.request("HEAD"))
            }
            if let size = object["Content-Length"].flatMap(UInt64.init), size > sizes.oneCopy {
                try await ObjectUploads(client: client, place: target).copy(
                    from: source, object, size: size, partSize: sizes.copyPart(for: size), progress: progress
                ) { try await checkFree(target, to, mode) }
                return
            }
            var request = target.request("PUT")
            request.headers.append(source.copySource)
            _ = try await client.result(request)
        }
        return source
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) throws {
        let names: [(String, Bool)] = [
            ("modified", changes.modified != nil), ("created", changes.created != nil),
            ("permissions", changes.permissions != nil), ("owner", changes.owner != nil),
            ("group", changes.group != nil), ("locked", changes.locked != nil), ("tags", changes.tags != nil),
        ]
        if let first = names.first(where: \.1) { throw VFSError.unsupported(operation: first.0) }
    }

    // MARK: - Removing

    func remove(_ path: VFSPath) async throws {
        let place = try removable(path)
        try await reporting(path, "remove") {
            // The folder first: an object of the same name is in no listing, so nobody has asked for its removal.
            if try await removeFolder(place, path) { return }
            try await removeObject(place, path)
        }
    }

    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        let place = try removable(path)
        try await reporting(path, "remove") {
            guard isDirectory else { return try await removeObject(place, path) }
            guard try await removeFolder(place, path) else { throw VFSError.notFound(path) }
        }
    }

    private func removable(_ path: VFSPath) throws -> Place {
        guard let place = Place(path), !place.key.isEmpty else {
            throw VFSError.unsupported(operation: "remove bucket")
        }
        return place
    }

    private func removeObject(_ place: Place, _ path: VFSPath) async throws {
        guard try await object(place) != nil else { throw VFSError.notFound(path) }
        try await client.head(place.request("DELETE"))
    }

    /// Removes a folder that has nothing in it but its marker. False if there is no folder.
    private func removeFolder(_ place: Place, _ path: VFSPath) async throws -> Bool {
        let page = try await firstKeys(place, most: 2)
        if page.isEmpty { return false }
        guard page.objects.map(\.key) == [place.prefix], page.commonPrefixes.isEmpty, page.nextToken == nil else {
            throw VFSError.directoryNotEmpty(path)
        }
        try await client.head(place.marker.request("DELETE"))
        return true
    }

    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        var failures: [VFSPath: VFSError] = [:]
        var buckets: [Data: [(path: VFSPath, place: Place)]] = [:]
        for path in paths {
            guard let place = Place(path), !place.key.isEmpty else {
                failures[path] = .unsupported(operation: "remove bucket")
                continue
            }
            if textForXML(place.key) != nil {
                buckets[place.bucket, default: []].append((path, place))
            } else {
                do { try await client.head(place.request("DELETE")) } catch {
                    failures[path] = try failure(error, path)
                }
            }
        }
        for (bucket, items) in buckets {
            for start in stride(from: 0, to: items.count, by: Self.mostInOneRemoval) {
                let part = items[start...].prefix(Self.mostInOneRemoval)
                failures.merge(try await removeAtOnce(Array(part), in: bucket)) { _, new in new }
            }
        }
        return failures
    }

    private func removeAtOnce(
        _ items: [(path: VFSPath, place: Place)], in bucket: Data
    ) async throws -> [VFSPath: VFSError] {
        var failures: [VFSPath: VFSError] = [:]
        do {
            let body = deleteObjectsBody(items.map(\.place.key)) ?? Data()
            var request = S3Request(method: "POST", bucket: bucket, query: [("delete", Data())], body: body)
            request.headers = [("Content-MD5", Digest.of(body, .md5).base64EncodedString())]
            let refused = Dictionary(try deleteFailures(await client.document(request))) { first, _ in first }
            for (path, place) in items { failures[path] = refused[place.key].map { vfsError($0, at: path, "remove") } }
        } catch {
            for (path, _) in items { failures[path] = try failure(error, path) }
        }
        return failures
    }

    /// The error of one path. The end of the call itself is thrown.
    private func failure(_ error: any Error, _ path: VFSPath) throws -> VFSError {
        if Task.isCancelled { throw VFSError.cancelled }
        return vfsError(error, at: path, "remove")
    }

    // MARK: - Helpers

    private func reporting<Result>(
        _ path: VFSPath, _ operation: String, _ body: () async throws -> Result
    ) async throws -> Result {
        do { return try await body() } catch { throw vfsError(error, at: path, operation) }
    }
}

/// A bucket, or a key in it.
struct Place {
    let bucket: Data
    /// Empty for the bucket itself.
    var key = Data()

    init(bucket: Data, key: Data = Data()) {
        self.bucket = bucket
        self.key = key
    }

    /// nil for the root.
    init?(_ path: VFSPath) {
        guard let bucket = path.components.first?.raw else { return nil }
        self.init(bucket: bucket, key: Data(path.components.dropFirst().map(\.raw).joined(separator: "/".utf8)))
    }

    /// Of what is in it as a folder.
    var prefix: Data { key.isEmpty ? Data() : key + Data("/".utf8) }
    /// The object that makes an empty folder.
    var marker: Place { Place(bucket: bucket, key: prefix) }

    func request(_ method: String) -> S3Request { S3Request(method: method, bucket: bucket, key: key) }
}

extension Entry {
    static func folder(_ name: FileName) -> Entry {
        Entry(name: name, kind: .directory, isHidden: name.isHidden, backendSpecific: [:])
    }
}
