import Foundation
import Synchronization
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

extension LocalFS {
    /// Opens regular files only, and never blocks on a FIFO. A symlink is refused, also as the item itself.
    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await queue.run {
            try holdingAccess(.write(path, replacing: options.mode == .truncate)) { path, access in
                let descriptor = try openItem(path).openForWriting(options)
                return FileSink(descriptor: descriptor, options: options, path: path, queue: queue, access: access)
            }
        }
    }
}

extension OpenItem {
    fileprivate borrowing func openForWriting(_ options: WriteOptions) throws -> Int32 {
        let (descriptor, isNew) = try openOrCreate(options)
        do {
            try prepare(descriptor, isNew: isNew, options.mode)
            return descriptor
        } catch {
            close(descriptor)
            if isNew { _ = withName { unlinkat(directory, $0, 0) } }
            throw error
        }
    }

    private borrowing func openOrCreate(_ options: WriteOptions) throws -> (descriptor: Int32, isNew: Bool) {
        let flags = O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        // With permissions of its own, a new file is private until `finish` sets them.
        let mode: mode_t = options.permissions == nil ? 0o666 : 0o600
        if case .resume = options.mode { return (try open(flags, mode), false) }
        do {
            return (try open(flags | O_CREAT | O_EXCL, mode), true)
        } catch VFSError.alreadyExists where options.mode == .truncate {
            // Not O_TRUNC: the file is emptied only once it is known to be one that may be changed.
            return (try open(flags | O_CREAT, mode), false)
        }
    }

    private borrowing func open(_ flags: Int32, _ mode: mode_t) throws -> Int32 {
        let (descriptor, code) = withName { name in
            let descriptor = openat(directory, name, flags, mode)
            return (descriptor, errno)
        }
        if descriptor != -1 { return descriptor }
        switch code {
        case ELOOP, ENXIO, EOPNOTSUPP:  // a symlink, a FIFO without a reader or a socket
            throw VFSError.unsupported(operation: "openWrite")
        case EEXIST where (try? status().st_mode & S_IFMT) == S_IFDIR:
            throw VFSError.isADirectory(path)
        default:
            throw posixError(code, path)
        }
    }

    /// Checks everything before it changes the file.
    private borrowing func prepare(_ descriptor: Int32, isNew: Bool, _ mode: WriteOptions.Mode) throws {
        var status = stat()
        try check(fstat(descriptor, &status), path)
        switch status.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFDIR: throw VFSError.isADirectory(path)
        default: throw VFSError.unsupported(operation: "openWrite")
        }
        try check(fcntl(descriptor, F_SETFL, 0), path)
        if case .resume(let offset) = mode {
            guard let position = off_t(exactly: offset), position == status.st_size else {
                throw VFSError.unsupported(operation: "resume at an offset that is not the current length")
            }
            try check(lseek(descriptor, position, SEEK_SET) == position ? 0 : -1, path)
        }
        // A write clears these bits, but `ftruncate` does not. Without them there is no `fchmod`, which fails on a file
        // of another user that this one may write.
        if status.st_mode & (S_ISUID | S_ISGID) != 0 {
            try check(fchmod(descriptor, status.st_mode & 0o7777 & ~(S_ISUID | S_ISGID)), path)
        }
        if mode == .truncate, !isNew { try check(ftruncate(descriptor, 0), path) }
    }
}

final class FileSink: ByteSink {
    /// As `write(2)`.
    typealias WriteCall = @Sendable (_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int
    /// As `fsync(2)`: -1 and `errno` if it failed.
    typealias SyncCall = @Sendable (_ descriptor: Int32) -> Int32

    private struct State {
        var descriptor: Int32  // -1 once ended
        var failure: VFSError?  // of a write, after which the file is incomplete
        var hasTriedToWrite = false

        func openDescriptor(for operation: String) throws -> Int32 {
            if let failure { throw failure }
            guard descriptor >= 0 else { throw VFSError.unsupported(operation: operation) }
            return descriptor
        }

        /// Gives the descriptor away once, for closing.
        mutating func takeDescriptor() -> Int32? {
            defer { descriptor = -1 }
            return descriptor >= 0 ? descriptor : nil
        }
    }

    /// Locked during a call, so there is one at a time and none on a closed descriptor. Only worker threads wait.
    private let state: Mutex<State>
    private let options: WriteOptions
    private let path: VFSPath
    private let queue: BlockingQueue
    private let writeCall: WriteCall
    private let fullSyncCall: SyncCall?
    private let syncCall: SyncCall
    /// `abort` could not bring the data to the disk.
    private let isUnsynced = Atomic(false)
    private let access: HeldAccess?

    /// Takes over the descriptor, and writes from its position on. Tests pass calls that fail.
    init(
        descriptor: Int32, options: WriteOptions, path: VFSPath, queue: BlockingQueue,
        access: HeldAccess? = nil, write: @escaping WriteCall = systemWrite,
        fullSync: SyncCall? = systemFullSync, sync: @escaping SyncCall = systemSync
    ) {
        state = Mutex(State(descriptor: descriptor))
        self.options = options
        self.path = path
        self.queue = queue
        self.access = access
        writeCall = write
        fullSyncCall = fullSync
        syncCall = sync
    }

    deinit {
        if let descriptor = state.withLock({ $0.takeDescriptor() }) {
            queue.submit { [access] in
                close(descriptor)
                access?.release()
            }
        }
    }

    /// Data that was not written is missing from the file, so after any error, also `cancelled`, this and `finish`
    /// throw the same one.
    func write(_ data: Data) async throws {
        let isCancelled = Task.isCancelled
        try await queue.run { [self] in
            try state.withLock { state in
                let descriptor = try state.openDescriptor(for: "write")
                // Before the call, because one that fails can have written a part.
                if !isCancelled, !data.isEmpty { state.hasTriedToWrite = true }
                state.failure = isCancelled ? .cancelled : writeAll(data, to: descriptor)
                if let failure = state.failure { throw failure }
            }
        }
    }

    private func writeAll(_ data: Data, to descriptor: Int32) -> VFSError? {
        data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let count = writeCall(descriptor, buffer.baseAddress! + done, buffer.count - done)
                let code = errno
                if count > 0 {
                    done += count
                } else if count == 0 || code != EINTR {
                    return posixError(count == 0 ? EIO : code, path)
                }
            }
            return nil
        }
    }

    /// The sink has ended also when this throws.
    func finish() async throws {
        try await queue.run { [self] in
            try state.withLock { state in
                let descriptor = try state.openDescriptor(for: "finish")
                state.descriptor = -1
                #if canImport(Darwin)
                    let mark = Result { if options.isDownload { try setQuarantine(descriptor, path) } }
                #else
                    let mark = Result<Void, any Error>.success(())
                #endif
                let attributes = Result { try applyAttributes(to: descriptor) }
                let closed = Result { try check(close(descriptor), path) }
                access?.release()
                try mark.get()
                try closed.get()
                // Last, because it says that everything else is done.
                if case .failure = attributes { throw VFSError.attributesNotSet }
            }
        }
    }

    private func applyAttributes(to descriptor: Int32) throws {
        if let permissions = options.permissions,
            try VolumeFacts(descriptor: descriptor, path: path).posixPermissions
        {
            try check(fchmod(descriptor, mode_t(permissions & 0o777)), path)
        }
        if let modified = options.modified {
            try check(futimens(descriptor, times(settingModified: modified)), path)
        }
    }

    /// Keeps what was written, because a paused transfer continues it with `.resume(at:)`. The data is on the disk
    /// when this returns, or `leavesGap` is true: after an orderly quit the engine trusts the length of the file, also
    /// if the power fails then. It runs also in a cancelled task.
    func abort() async {
        try? await queue.run { [self] in
            // Locked until the file is closed, so that a second call does not return before.
            state.withLock { state in
                guard let descriptor = state.takeDescriptor() else { return }
                if state.hasTriedToWrite, !bringToDisk(descriptor) { isUnsynced.store(true, ordering: .relaxed) }
                close(descriptor)
                access?.release()
            }
        }
    }

    var leavesGap: Bool {
        get async { isUnsynced.load(ordering: .relaxed) }
    }

    /// `F_FULLFSYNC`, because `fsync` only hands the data to the drive, and `F_BARRIERFSYNC` only orders the writes to
    /// one drive, while the journal that says that the end was orderly can be on another. A volume can refuse it with
    /// any error, so every failure falls back to `fsync`, and only that one counts: transfers to SMB, exFAT and FUSE
    /// volumes must still be continued.
    private func bringToDisk(_ descriptor: Int32) -> Bool {
        func succeeds(_ call: SyncCall) -> Bool {
            while call(descriptor) == -1 {
                if errno != EINTR { return false }
            }
            return true
        }
        if let fullSyncCall, succeeds(fullSyncCall) { return true }
        return succeeds(syncCall)
    }
}

/// At file scope, because inside the class `write` is the method.
private func systemWrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    write(descriptor, bytes, count)
}

#if canImport(Darwin)
    private let systemFullSync: FileSink.SyncCall? = { fcntl($0, F_FULLFSYNC) }
#else
    /// Linux has only `fsync`, which reports a failure once, so it must not be called a second time after one.
    private let systemFullSync: FileSink.SyncCall? = nil
#endif

private func systemSync(_ descriptor: Int32) -> Int32 {
    fsync(descriptor)
}
