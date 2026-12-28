#if canImport(Darwin)
    import Darwin
    import Foundation
    import VFS

    extension LocalFS {
        /// Copies one regular file to a name that does not exist: as a clone where the volume allows it, which never
        /// calls `progress`, and otherwise byte by byte. The copy waits while `progress` runs. The holes of a sparse file
        /// are not counted, so only the return of this call says that the copy is complete. A copy that fails or is
        /// cancelled leaves no file. The copy of a locked file is not locked, so that it can be renamed.
        public func copyWithinFileSystem(
            _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
        ) async throws {
            guard from != .root, to != .root else { throw VFSError.permissionDenied(.root) }
            let stop = StopFlag()
            try await withTaskCancellationHandler {
                try await withItems(.copy(from, to: to)) { source, target in
                    try copyItem(source, to: target, CopyReport(progress: progress, stop: stop))
                }
            } onCancel: {
                stop.isSet.store(true, ordering: .relaxed)
            }
        }
    }

    /// What the status callback of `fcopyfile` needs and what it finds out.
    private struct CopyReport {
        let progress: (@Sendable (UInt64) -> Void)?
        let stop: StopFlag
        /// Whether the callback ended the copy because `stop` was set.
        var wasStopped = false
        /// The error at which the callback ended the copy.
        var failure: Int32?

        /// The answer to `fcopyfile`.
        mutating func answer(_ what: Int32, _ stage: Int32, _ state: copyfile_state_t?) -> Int32 {
            if stage == COPYFILE_ERR {
                // First of all, before another call changes it. Going on would lose an extended attribute silently, and
                // would repeat a write to a full volume for ever.
                failure = errno
                return COPYFILE_QUIT
            }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let progress {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                progress(UInt64(copied))
            }
            // Afterwards, because `progress` can block until the task is cancelled.
            wasStopped = stop.isSet.load(ordering: .relaxed)
            return wasStopped ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
    }

    private func copyItem(
        _ source: borrowing OpenItem, to target: borrowing OpenItem, _ report: consuming CopyReport
    ) throws {
        let (input, original) = try openRegularFile(source)
        defer { close(input) }
        if report.stop.isSet.load(ordering: .relaxed) { throw VFSError.cancelled }

        do {
            try target.call { fclonefileat(input, $0, $1, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) }
        } catch VFSError.alreadyExists(let path) {
            throw VFSError.alreadyExists(path)
        } catch {
            // Whatever the reason, the byte copy reports its own error.
            return try copyBytes(input, original, to: target, report)
        }
        // At once, because a clone has no descriptor that would tell it from another item later.
        let made = try target.status()
        do {
            try finish(target, made, original)
        } catch {
            remove(target, ifStill: made)
            throw error
        }
    }

    private func copyBytes(
        _ input: Int32, _ original: stat, to target: borrowing OpenItem, _ report: consuming CopyReport
    ) throws {
        let output = try target.call {
            openat($0, $1, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        defer { close(output) }
        do {
            try copyContentAndMetadata(input, output, target.path, &report)
            var made = stat()
            try check(fstat(output, &made), target.path)
            try finish(target, made, original)
        } catch {
            // Read again, because exFAT gives an empty file another number whenever it changes.
            var made = stat()
            if fstat(output, &made) == 0 { remove(target, ifStill: made) }
            throw error
        }
    }

    private func copyContentAndMetadata(
        _ input: Int32, _ output: Int32, _ path: VFSPath, _ report: inout CopyReport
    ) throws {
        guard let state = copyfile_state_alloc() else { throw posixError(errno, path) }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            context!.assumingMemoryBound(to: CopyReport.self).pointee.answer(what, stage, state)
        }
        let (result, code) = withUnsafeMutablePointer(to: &report) { report in
            copyfile_state_set(
                state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), report)
            let result = fcopyfile(input, output, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_DATA_SPARSE))
            return (result, errno)
        }
        if report.wasStopped { throw VFSError.cancelled }
        // Also when the call reports success, which it does for some errors of extended attributes.
        if let failure = report.failure { throw posixError(failure, path) }
        if result != 0 { throw posixError(code, path) }
    }

    /// Opens the source without waiting for the writer of a FIFO, and refuses what is not a regular file, also when it
    /// took the place of one just now.
    private func openRegularFile(_ source: borrowing OpenItem) throws -> (descriptor: Int32, status: stat) {
        try checkRegularFile(source.status(), source.path)
        let descriptor = try source.call { openat($0, $1, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        do {
            var status = stat()
            try check(fstat(descriptor, &status), source.path)
            try checkRegularFile(status, source.path)
            try check(fcntl(descriptor, F_SETFL, 0), source.path)  // so that a read waits for its data
            return (descriptor, status)
        } catch {
            close(descriptor)
            throw error
        }
    }

    private func checkRegularFile(_ status: stat, _ path: VFSPath) throws {
        switch status.st_mode & S_IFMT {
        case S_IFREG: return
        case S_IFDIR: throw VFSError.isADirectory(path)
        default: throw VFSError.unsupported(operation: "copyWithinFileSystem")
        }
    }

    private let locks = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// Unlocks the copy and gives it the creation date of the source. `made` is the copy: another program can have put
    /// its own item in this place meanwhile.
    private func finish(_ target: borrowing OpenItem, _ made: stat, _ original: stat) throws {
        let copy = try target.status()
        guard isSameItem(copy, made) else { throw VFSError.notFound(target.path) }
        if copy.st_flags & locks != 0 { try setAttribute(ATTR_CMN_FLAGS, of: target, to: copy.st_flags & ~locks) }
        let (now, wanted) = (copy.st_birthtimespec, original.st_birthtimespec)
        if (now.tv_sec, now.tv_nsec) != (wanted.tv_sec, wanted.tv_nsec) {
            // A volume that cannot store it does not make the copy fail.
            try? setAttribute(ATTR_CMN_CRTIME, of: target, to: wanted)
        }
    }

    /// Of an unfinished copy, which can be locked already, unless another item took its place.
    private func remove(_ target: borrowing OpenItem, ifStill made: stat) {
        guard let found = try? target.status(), isSameItem(found, made) else { return }
        if found.st_flags & locks != 0 {
            try? setAttribute(ATTR_CMN_FLAGS, of: target, to: found.st_flags & ~locks)
        }
        _ = try? target.call { unlinkat($0, $1, 0) }
    }
#endif
