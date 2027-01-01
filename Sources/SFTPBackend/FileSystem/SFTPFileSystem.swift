import Diagnostics
import Foundation
import SSHTransport
import VFS

/// The files of a server through one SFTP session (protocols.md sections 4.3 to 4.6). Any number of calls can run at the
/// same time; the session bounds their requests.
package final class SFTPFileSystem: FileSystem {
    package let id: FileSystemID
    /// Given to every openWrite. One for each connection, also across its sessions.
    package let gaps: SFTPGapRecord
    let session: SFTPSession
    let log: Log
    let temporaryName: @Sendable () -> String
    /// A server answers `copy-data` only when it has copied all that was asked for, so this has to be done within the
    /// limit of a slow reply.
    private let copyLength: UInt64
    private let options: SFTPOptions

    var pipeline: SFTPPipeline { session.pipeline }

    /// Opens the sftp subsystem on `provider` and the session on it. Leaves nothing open when it throws or is cancelled.
    package static func open(
        id: FileSystemID, on provider: any SSHChannelProvider, options: SFTPOptions, gaps: SFTPGapRecord
    ) async throws -> SFTPFileSystem {
        // The session closes the channel when it cannot start.
        let session = try await SFTPSession.open(on: provider.openSubsystem("sftp"))
        return SFTPFileSystem(id: id, session: session, options: options, gaps: gaps)
    }

    /// `temporaryName` gives a new name for a file that is moved aside. `copyLength` is the most that one `copy-data`
    /// copies.
    init(
        id: FileSystemID, session: SFTPSession, options: SFTPOptions = SFTPOptions(),
        gaps: SFTPGapRecord = SFTPGapRecord(), log: Log = Log(.sftpBackend), copyLength: UInt64 = 64 << 20,
        temporaryName: @escaping @Sendable () -> String = { ".cfm-\(UUID().uuidString)" }
    ) {
        self.id = id
        self.gaps = gaps
        self.session = session
        self.options = options
        self.log = log
        self.copyLength = copyLength
        self.temporaryName = temporaryName
    }

    /// Ends the session and its channel. Can be called more than once.
    package func disconnect() async { await pipeline.close() }

    package func capabilities(at path: VFSPath) -> Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: supports(.posixRename),
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: supports(.copyData),
            checksums: [], setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: true,
            trash: false, freeSpace: supports(.statvfs), maxConcurrentOperations: 8, readOnly: false, limited: false)
    }

    func supports(_ feature: SFTPExtension) -> Bool { session.extensions.supported.contains(feature) }

    package func makeName(_ display: String) throws -> FileName {
        let name = FileName(raw: Data(display.precomposedStringWithCanonicalMapping.utf8))
        guard name.isPathComponent else { throw VFSError.nameInvalid(display) }
        return name
    }

    // MARK: - Looking

    package func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        SFTPListing(pipeline, directory, log: log).entries
    }

    package func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        let attributes = try await pipeline.look(path, followSymlinks: followSymlinks).get()
        let target = attributes.kind == .symlink ? try await target(of: path) : nil
        return Entry(name: path.components.last ?? FileName(raw: Data("/".utf8)), attributes, symlinkTarget: target)
    }

    /// nil if the server does not tell it. The link is there all the same.
    private func target(of path: VFSPath) async throws -> String? {
        let bytes = path.sftpBytes
        switch try await pipeline.request({ .readlink(id: $0, path: bytes) }) {
        case .name(_, let names):
            guard names.count == 1 else {
                throw await pipeline.violation("SFTP reply to READLINK without exactly one name")
            }
            return String(decoding: names[0].filename, as: UTF8.self)
        case .status(_, .noSuchFile, _): throw VFSError.notFound(path)
        case .status(_, let code, _) where code != .ok: return nil
        default: throw await pipeline.violation("SFTP reply of the wrong type to READLINK")
        }
    }

    /// nil only if the server says that there is nothing. Any other refusal is thrown: something may be there.
    func existing(_ path: VFSPath) async throws -> SFTPAttributes? {
        switch try await pipeline.look(path) {
        case .success(let attributes): return attributes
        case .failure(.notFound): return nil
        case .failure(let error): throw error
        }
    }

    // MARK: - Reading and writing

    package func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await explaining(path) { try await session.openRead(path, offset: offset) }
    }

    package func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await explaining(path, isNew: options.mode == .create) {
            try await session.openWrite(
                path, options: options, syncsOnFinish: self.options.fsyncAfterUpload, gaps: gaps)
        }
    }

    /// OpenSSH answers most failures of OPEN with FAILURE, so LSTAT has to say why. `isNew`: the file must not exist.
    private func explaining<Opened>(
        _ path: VFSPath, isNew: Bool = false, _ open: () async throws -> Opened
    ) async throws -> Opened {
        do { return try await open() } catch let error as VFSError where error.isFailure {
            guard case .success(let found) = try await pipeline.look(path) else { throw error }
            if found.kind == .directory { throw VFSError.isADirectory(path) }
            throw isNew ? VFSError.alreadyExists(path) : error
        }
    }

    // MARK: - Changing

    package func createDirectory(_ path: VFSPath) async throws {
        let bytes = path.sftpBytes
        do {
            try await pipeline.change(path, "MKDIR") { .mkdir(id: $0, path: bytes, attributes: SFTPAttributes()) }
        } catch let error as VFSError where error.isFailure {
            guard case .success = try await pipeline.look(path) else { throw error }
            throw VFSError.alreadyExists(path)
        }
    }

    package func remove(_ path: VFSPath) async throws {
        try await removeFile(path) { try await removeFolder(path) }
    }

    package func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        if !isDirectory { return try await removeFile(path) { throw VFSError.isADirectory(path) } }
        do { try await removeFolder(path) } catch VFSError.notFound {
            // OpenSSH says this of a file too, and the caller would take the file for removed.
            throw try await existing(path) == nil ? VFSError.notFound(path) : .notADirectory(path)
        }
    }

    /// `ifFolder` decides if there is a folder. LSTAT and not STAT, because a link to a folder is a link.
    private func removeFile(_ path: VFSPath, ifFolder: () async throws -> Void) async throws {
        try refuseRoot(path)
        let bytes = path.sftpBytes
        do {
            try await pipeline.change(path, "REMOVE") { .remove(id: $0, path: bytes) }
        } catch let error as VFSError where error.isFailure || error == .permissionDenied(path) {
            guard case .success(let found) = try await pipeline.look(path), found.kind == .directory else {
                throw error
            }
            try await ifFolder()
        }
    }

    private func removeFolder(_ path: VFSPath) async throws {
        try refuseRoot(path)
        let bytes = path.sftpBytes
        do {
            try await pipeline.change(path, "RMDIR") { .rmdir(id: $0, path: bytes) }
        } catch let error as VFSError where error.isFailure {
            throw VFSError.directoryNotEmpty(path)
        }
    }

    private func refuseRoot(_ path: VFSPath) throws {
        guard path != .root else { throw VFSError.unsupported(operation: "remove the root folder") }
    }

    package func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        let time = changes.modified.flatMap { UInt32(exactly: $0.seconds) }
        let refused: [(String, Bool)] = [
            ("modified", changes.modified != nil && time == nil), ("created", changes.created != nil),
            ("owner", changes.owner != nil), ("group", changes.group != nil), ("locked", changes.locked != nil),
            ("tags", changes.tags != nil),
        ]
        if let first = refused.first(where: \.1) { throw VFSError.unsupported(operation: first.0) }
        let attributes = SFTPAttributes(
            permissions: changes.permissions.map { UInt32($0 & 0o7777) },
            times: time.map { .init(accessed: $0, modified: $0) })
        guard attributes != SFTPAttributes() else { return }
        let bytes = path.sftpBytes
        try await pipeline.change(path, "SETSTAT") { .setstat(id: $0, path: bytes, attributes: attributes) }
    }

    package func createSymlink(at path: VFSPath, target: String) async throws {
        guard !target.isEmpty, !target.utf8.contains(0) else { throw VFSError.nameInvalid(target) }
        guard try await existing(path) == nil else { throw VFSError.alreadyExists(path) }
        let (link, extensions) = (path.sftpBytes, session.extensions)
        try await pipeline.change(path, "SYMLINK") {
            extensions.symlinkRequest(id: $0, target: Array(target.utf8), link: link)
        }
    }

    // MARK: - Extensions

    package func freeSpace(at path: VFSPath) async throws -> UInt64 {
        guard supports(.statvfs) else { throw VFSError.unsupported(operation: "freeSpace") }
        let request = SFTPExtendedRequest.statvfs(path: path.sftpBytes)
        switch try await pipeline.request({ request.request(id: $0) }) {
        case .extendedReply(_, let body):
            guard let space = try? SFTPFileSystemStatistics(body: body) else {
                throw await pipeline.violation("malformed SFTP reply to statvfs")
            }
            let (bytes, isTooLarge) = space.availableBlocks.multipliedReportingOverflow(by: space.fragmentSize)
            return isTooLarge ? .max : bytes
        case .status(_, let code, let text) where code != .ok:
            throw VFSError(code, text, path: path, operation: "statvfs")
        default: throw await pipeline.violation("SFTP reply of the wrong type to statvfs")
        }
    }

    /// The copy is a new file: `to` must not exist. As with a streamed copy, the server decides its permissions.
    /// Progress is reported after each piece.
    package func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        guard supports(.copyData) else { throw VFSError.unsupported(operation: "copyWithinFileSystem") }
        let source = try await explaining(from) { try await pipeline.openFile(from, .read) }
        defer { pipeline.closeFile(source) }
        let size = try await pipeline.attributes(of: source, path: from).size ?? 0
        let target = try await explaining(to, isNew: true) { try await pipeline.createFile(to, SFTPAttributes()) }
        gaps.opened(to, isNew: true)

        // Started and not only requested, because a cancelled task can send nothing else.
        let close = SFTPPendingReply()
        var isClosed = false
        func startClose() async {
            guard !isClosed else { return }
            isClosed = true
            await pipeline.start(close) { .close(id: $0, handle: target) }
        }
        do {
            var done: UInt64 = 0
            while size - done > copyLength {
                try await copyData(from: source, to: target, at: done, length: copyLength, path: to)
                done += copyLength
                progress?(done)
            }
            // To the end of the file, wherever that is by now.
            try await copyData(from: source, to: target, at: done, length: 0, path: to)
            progress?(size)
            await startClose()
            try await pipeline.checkStatus(try await close.value(), path: to, operation: "CLOSE")
        } catch {
            // Both are on their way when the caller hears of the error, so they cannot meet a later file of this name.
            await startClose()
            let (removal, bytes) = (SFTPPendingReply(), to.sftpBytes)
            await pipeline.start(removal) { .remove(id: $0, path: bytes) }
            // At once if the caller is cancelled.
            _ = try? await removal.value()
            throw error
        }
    }

    /// The same place in both files. Length 0 is all that follows.
    private func copyData(
        from source: [UInt8], to target: [UInt8], at offset: UInt64, length: UInt64, path: VFSPath
    ) async throws {
        let copy = SFTPExtendedRequest.copyData(
            from: source, offset: offset, length: length, to: target, targetOffset: offset)
        try await pipeline.change(path, "copy-data", isSlow: true) { copy.request(id: $0) }
    }
}
