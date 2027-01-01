import Diagnostics
import Foundation
import VFS

/// What the source and the sink of a file share: paths on the wire, the status codes and the file handles.
extension VFSPath {
    /// As it goes on the wire: absolute, the raw bytes of the names.
    var sftpBytes: [UInt8] {
        guard !components.isEmpty else { return [UInt8(ascii: "/")] }
        var bytes: [UInt8] = []
        for name in components {
            bytes.append(UInt8(ascii: "/"))
            bytes.append(contentsOf: name.raw)
        }
        return bytes
    }
}

extension VFSError {
    /// The rows of protocols.md section 4.5 that need no further request. `operation` is a name of ours, never text of
    /// the server.
    init(_ code: SFTPStatusCode, _ text: SFTPStatusText?, path: VFSPath, operation: String) {
        switch code {
        case .noSuchFile: self = .notFound(path)
        case .permissionDenied: self = .permissionDenied(path)
        case .noConnection, .connectionLost: self = .connectionLost
        case .unsupported: self = .unsupported(operation: operation)
        default:
            self = .other(
                domain: "sftp", code: Int(code.rawValue),
                message: ServerText.cleaned(String(decoding: text?.message ?? [], as: UTF8.self)))
        }
    }

    /// FAILURE, with which OpenSSH answers most errors.
    var isFailure: Bool {
        if case .other("sftp", 4, _) = self { true } else { false }
    }
}

extension SFTPPipeline {
    /// OPEN. In a cancelled task no handle is left open on the server.
    nonisolated func openFile(
        _ path: VFSPath, _ flags: SFTPOpenFlags, _ attributes: SFTPAttributes = SFTPAttributes()
    ) async throws -> [UInt8] {
        let bytes = path.sftpBytes
        let reply = try await request { .open(id: $0, path: bytes, flags: flags, attributes: attributes) }
        let handle = try await openedHandle(reply, path: path)
        // The reply can arrive before the cancellation: then the handle is ours, and nobody else would close it.
        guard !Task.isCancelled else {
            closeFile(handle)
            throw VFSError.cancelled
        }
        return handle
    }

    /// OPEN of a file that must not exist yet. When this throws `cancelled`, the caller takes it that there is no file, so
    /// one that the server makes all the same is removed as soon as the reply says so.
    nonisolated func createFile(_ path: VFSPath, _ attributes: SFTPAttributes) async throws -> [UInt8] {
        guard !Task.isCancelled else { throw VFSError.cancelled }
        let bytes = path.sftpBytes
        let pending = SFTPPendingReply()
        await start(pending) {
            .open(id: $0, path: bytes, flags: [.write, .create, .exclusive], attributes: attributes)
        }
        let reply: SFTPReply
        do {
            reply = try await pending.value()
        } catch VFSError.cancelled {
            // A task of its own, because a cancelled task can send nothing.
            Task {
                await withdraw([pending])
                guard let reply = try? await pending.value(),
                    let handle = try? await openedHandle(reply, path: path)
                else { return }
                // Some servers do not remove an open file.
                _ = try? await request { .close(id: $0, handle: handle) }
                _ = try? await request { .remove(id: $0, path: bytes) }
            }
            throw VFSError.cancelled
        }
        return try await openedHandle(reply, path: path)
    }

    /// OPENDIR. In a cancelled task the caller has to close the handle if it gets one.
    nonisolated func openFolder(_ path: VFSPath) async throws -> [UInt8] {
        let bytes = path.sftpBytes
        let reply = try await request { .opendir(id: $0, path: bytes) }
        do {
            return try await openedHandle(reply, path: path, operation: "OPENDIR")
        } catch let error as VFSError {
            throw try await explainedFolderError(error, path)
        }
    }

    /// `notADirectory` if `error`, from OPENDIR or READDIR, only means that there is a file. OpenSSH says of a file that
    /// it does not exist. OPENDIR follows links, so STAT does too.
    nonisolated func explainedFolderError(_ error: VFSError, _ path: VFSPath) async throws -> VFSError {
        guard error == .notFound(path) || error.isFailure,
            case .success(let found) = try await look(path, followSymlinks: true),
            found.permissions != nil, found.kind != .directory
        else { return error }
        return .notADirectory(path)
    }

    /// LSTAT, or STAT. What the server refuses is a `failure`; throws only when the session has ended or the caller is
    /// cancelled.
    nonisolated func look(
        _ path: VFSPath, followSymlinks: Bool = false
    ) async throws -> Result<SFTPAttributes, VFSError> {
        let bytes = path.sftpBytes
        let operation = followSymlinks ? "STAT" : "LSTAT"
        let reply = try await request { followSymlinks ? .stat(id: $0, path: bytes) : .lstat(id: $0, path: bytes) }
        switch reply {
        case .attributes(_, let attributes):
            return .success(attributes)
        case .status(_, let code, let text) where code != .ok:
            return .failure(VFSError(code, text, path: path, operation: operation))
        default:
            throw await violation("SFTP reply of the wrong type to \(operation)")
        }
    }

    private nonisolated func openedHandle(
        _ reply: SFTPReply, path: VFSPath, operation: String = "OPEN"
    ) async throws -> [UInt8] {
        switch reply {
        case .handle(_, let handle):
            return handle
        case .status(_, let code, let text) where code != .ok:
            throw VFSError(code, text, path: path, operation: operation)
        default:
            throw await violation("SFTP reply of the wrong type to \(operation)")
        }
    }

    /// FSTAT.
    nonisolated func attributes(of handle: [UInt8], path: VFSPath) async throws -> SFTPAttributes {
        switch try await request({ .fstat(id: $0, handle: handle) }) {
        case .attributes(_, let attributes):
            return attributes
        case .status(_, let code, let text) where code != .ok:
            throw VFSError(code, text, path: path, operation: "FSTAT")
        default:
            throw await violation("SFTP reply of the wrong type to FSTAT")
        }
    }

    /// A request that is answered with a STATUS only, as checkStatus takes it.
    nonisolated func change(
        _ path: VFSPath, _ operation: String, isSlow: Bool = false, _ make: @Sendable (UInt32) -> SFTPRequest
    ) async throws {
        try await checkStatus(try await request(isSlow: isSlow, make), path: path, operation: operation)
    }

    /// For a request that is answered with a STATUS only. Returns for OK and throws the mapped error for every other
    /// code.
    nonisolated func checkStatus(_ reply: SFTPReply, path: VFSPath, operation: String) async throws {
        guard case .status(_, let code, let text) = reply else {
            throw await violation("SFTP reply of the wrong type to \(operation)")
        }
        guard code == .ok else { throw VFSError(code, text, path: path, operation: operation) }
    }

    /// A reply of a type that the request cannot have: ends the session and returns the error to throw.
    nonisolated func violation(_ detail: String) async -> VFSError {
        let error = VFSError.protocolViolation(detail: detail)
        await fail(error)
        return error
    }

    /// Sends CLOSE and does not wait for it, for a handle whose CLOSE can tell nothing: one that was only read or that
    /// nobody wrote to. In a task of its own, because a cancelled task can send nothing. The caller calls it once per
    /// handle. `replies`: to requests with the handle that need not be sent any more.
    nonisolated func closeFile(_ handle: [UInt8], withdrawing replies: [SFTPPendingReply] = []) {
        Task {
            if !replies.isEmpty { await withdraw(replies) }
            guard let reply = try? await request({ .close(id: $0, handle: handle) }) else { return }
            // What a STATUS says changes nothing here.
            if case .status = reply { return }
            _ = await violation("SFTP reply of the wrong type to CLOSE")
        }
    }
}
