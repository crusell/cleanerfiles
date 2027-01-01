import Diagnostics
import Foundation
import VFS

extension SFTPFileSystem {
    package func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try refuseSplitNames(from, to)
        if from == to {
            _ = try await pipeline.look(from).get()
            return
        }
        if !overwrite {
            guard try await existing(to) == nil else { throw VFSError.alreadyExists(to) }
        } else if supports(.posixRename) {
            guard let refusal = try await move(from, to, replacing: true) else { return }
            if case .unsupported = refusal, case .success(let old) = try await pipeline.look(to),
                old.kind == .directory
            {
                throw VFSError.isADirectory(to)
            }
            throw refusal
        }
        guard let refusal = try await move(from, to) else { return }
        // The server may not replace a file. LSTAT says whether that is the reason.
        guard overwrite, case .success(let old) = try await pipeline.look(to) else { throw refusal }
        guard let new = try await existing(from) else { throw VFSError.notFound(from) }
        // Only what is surely no folder is moved aside, and never for a folder.
        guard old.permissions != nil else { throw refusal }
        if old.kind == .directory { throw VFSError.isADirectory(to) }
        if new.kind == .directory { throw VFSError.notADirectory(to) }
        try await replace(to, with: from, after: refusal)
    }

    /// RENAME, or with `replacing` posix-rename. Returns what the server says when it refuses; throws only when the
    /// session has ended or the caller is cancelled.
    ///
    /// OpenSSH answers FAILURE when the two folders are on different disks, and nothing tells that from other reasons.
    /// Between two folders it is `unsupported`, so that the caller copies: that works, or fails with the real reason.
    private func move(_ from: VFSPath, _ to: VFSPath, replacing: Bool = false) async throws -> VFSError? {
        let (source, target) = (from.sftpBytes, to.sftpBytes)
        let operation = replacing ? "posix-rename" : "RENAME"
        let reply = try await pipeline.request {
            replacing
                ? SFTPExtendedRequest.posixRename(from: source, to: target).request(id: $0)
                : .rename(id: $0, from: source, to: target)
        }
        switch reply {
        case .status(_, .ok, _): return nil
        case .status(_, .failure, _) where from.parent != to.parent: return .unsupported(operation: operation)
        case .status(_, let code, let text): return VFSError(code, text, path: from, operation: operation)
        default: throw await pipeline.violation("SFTP reply of the wrong type to \(operation)")
        }
    }

    /// Moves the file at `path` aside, gives `new` its name and then removes it; if `new` cannot have the name, the file
    /// goes back. To remove it first would lose it when the second step fails.
    ///
    /// All of this is a task of its own, which the cancellation of the caller does not reach: it would leave the file
    /// under the other name. The caller waits for it, because only then is it known which file has the name.
    private func replace(_ path: VFSPath, with new: VFSPath, after refusal: VFSError) async throws {
        guard !Task.isCancelled else { throw VFSError.cancelled }
        guard let parent = path.parent else { throw refusal }
        let aside = try parent.appending(temporaryName())
        let failure = try await Task { [self] in
            do { return try await exchange(path, with: new, aside: aside, after: refusal) } catch {
                log.error("The session ended while a file was replaced. The old one can be under a temporary name")
                throw error
            }
        }.value
        if let failure { throw failure }
    }

    /// The steps of `replace`. Returns why nothing has changed.
    private func exchange(
        _ path: VFSPath, with new: VFSPath, aside: VFSPath, after refusal: VFSError
    ) async throws -> VFSError? {
        guard try await move(path, aside) == nil else { return refusal }
        if let refusal = try await move(new, path) {
            if try await move(aside, path) != nil {
                log.error("A file that was to be replaced stays under a temporary name")
            }
            return refusal
        }
        do {
            let old = aside.sftpBytes
            try await pipeline.change(aside, "REMOVE") { .remove(id: $0, path: old) }
        } catch {
            // The new file has its name, so the rename is done.
            log.warning("A replaced file stays under a temporary name")
        }
        return nil
    }
}
