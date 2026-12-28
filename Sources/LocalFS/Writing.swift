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

    private struct State {
        var descriptor: Int32  // -1 once ended
        var failure: VFSError?  // of a write, after which the file is incomplete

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
    private let access: HeldAccess?

    /// Takes over the descriptor, and writes from its position on. Tests pass a `write` that fails.
    init(
        descriptor: Int32, options: WriteOptions, path: VFSPath, queue: BlockingQueue,
        access: HeldAccess? = nil, write: @escaping WriteCall = systemWrite
    ) {
        state = Mutex(State(descriptor: descriptor))
        self.options = options
        self.path = path
        self.queue = queue
        self.access = access
        writeCall = write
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
                let attributes = Result { try applyAttributes(to: descriptor) }
                let closed = Result { try check(close(descriptor), path) }
                access?.release()
                try attributes.get()
                try closed.get()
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
            // UTIME_OMIT, which leaves the access time alone. As nanoseconds, it and UTIME_NOW are not times.
            #if canImport(Darwin)
                let omit = -2
            #else
                let omit = (1 << 30) - 2
            #endif
            let nanoseconds = min(max(Int(modified.nanoseconds), 0), 999_999_999)
            let times = [
                timespec(tv_sec: 0, tv_nsec: omit),
                timespec(tv_sec: time_t(modified.seconds), tv_nsec: nanoseconds),
            ]
            try check(futimens(descriptor, times), path)
        }
    }

    /// Keeps what was written, because a paused transfer continues it with `.resume(at:)`.
    func abort() async {
        try? await queue.run { [self] in
            guard let descriptor = state.withLock({ $0.takeDescriptor() }) else { return }
            close(descriptor)
            access?.release()
        }
    }
}

/// At file scope, because inside the class `write` is the method.
private func systemWrite(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    write(descriptor, bytes, count)
}

/// For the result of a call that returns -1 and sets `errno` when it fails.
private func check(_ result: Int32, _ path: VFSPath) throws {
    if result == -1 { throw posixError(errno, path) }
}
