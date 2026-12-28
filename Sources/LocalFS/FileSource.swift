import Foundation
import Synchronization
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Opens a regular file for reading. Without `O_NONBLOCK`, opening a FIFO would wait for a writer; the flag is cleared
/// again, so that a read waits for its data.
func openFile(_ path: VFSPath) throws -> Int32 {
    let descriptor: Int32
    do {
        descriptor = try posixCall(path) { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
    } catch VFSError.other(_, Int(EOPNOTSUPP), _), VFSError.other(_, Int(ENXIO), _) {
        throw VFSError.unsupported(operation: "openRead")  // a socket, on Darwin and on Linux
    }
    var status = stat()
    let failure: VFSError? =
        if fstat(descriptor, &status) != 0 {
            posixError(errno, path)
        } else {
            switch status.st_mode & S_IFMT {
            case S_IFREG: fcntl(descriptor, F_SETFL, 0) == 0 ? nil : posixError(errno, path)
            case S_IFDIR: .isADirectory(path)
            default: .unsupported(operation: "openRead")
            }
        }
    if let failure {
        close(descriptor)
        throw failure
    }
    return descriptor
}

final class FileSource: ByteSource {
    private struct State {
        var descriptor: Int32  // -1 once closed
        var offset: UInt64

        /// Gives the descriptor away once, for closing.
        mutating func takeDescriptor() -> Int32? {
            defer { descriptor = -1 }
            return descriptor >= 0 ? descriptor : nil
        }
    }

    /// Locked during a read, so there is one at a time and none on a closed descriptor. Only worker threads wait.
    private let state: Mutex<State>
    private let path: VFSPath
    private let queue: BlockingQueue
    private let willBlock: @Sendable (VFSPath) -> Void
    private let access: HeldAccess?

    init(
        descriptor: Int32, offset: UInt64, path: VFSPath, queue: BlockingQueue,
        willBlock: @escaping @Sendable (VFSPath) -> Void, access: HeldAccess?
    ) {
        state = Mutex(State(descriptor: descriptor, offset: offset))
        self.path = path
        self.queue = queue
        self.willBlock = willBlock
        self.access = access
    }

    deinit {
        if let descriptor = state.withLock({ $0.takeDescriptor() }) {
            queue.submit { [access] in
                closeDescriptor(descriptor)
                access?.release()
            }
        }
    }

    /// Cancellation is seen before each read. A read that the volume keeps waiting cannot be interrupted.
    func read(upTo count: Int) async throws -> Data? {
        if Task.isCancelled { throw VFSError.cancelled }
        return try await queue.run { [self] in
            try state.withLock { state in
                // No file is that long, and Linux refuses a read whose end is beyond the largest offset.
                guard let offset = off_t(exactly: state.offset), offset <= off_t.max - off_t(count) else { return nil }
                willBlock(path)
                var data = Data(count: count)
                let (done, code) = data.withUnsafeMutableBytes { buffer in
                    let done = pread(state.descriptor, buffer.baseAddress, buffer.count, offset)
                    return (done, errno)
                }
                guard done >= 0 else { throw posixError(code, path) }
                if done == 0 { return nil }
                state.offset += UInt64(done)
                data.count = done
                return data
            }
        }
    }

    func close() async {
        try? await queue.run { [self] in
            guard let descriptor = state.withLock({ $0.takeDescriptor() }) else { return }
            closeDescriptor(descriptor)
            access?.release()
        }
    }
}

/// At file scope, because inside the types `close` is the method.
private func closeDescriptor(_ descriptor: Int32) {
    close(descriptor)
}
