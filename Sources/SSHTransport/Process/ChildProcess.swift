import Dispatch
import Foundation
import Synchronization
import VFS

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Between closing its input and SIGTERM, and between SIGTERM and SIGKILL (protocols.md section 2.4).
private let grace = DispatchTimeInterval.milliseconds(500)

/// A program with pipes on its standard streams, in a session of its own (protocols.md section 3.2). When it ends, what
/// is left of its process group is killed. When the last reference goes, it is terminated.
///
/// A mux client passes its descriptors to the `ssh` master, so the pipes can stay open in another process after the
/// child has ended. Nothing here waits for end of file, except a `read` until `terminate()` or `close()`.
final class ChildProcess: Sendable {
    struct Exit: Sendable, Equatable {
        /// The exit status, or 255 when a signal ended the child.
        let status: Int32
        let signal: Int32?
    }

    enum Stream: Sendable { case pipe, null }

    /// Also the id of its session and process group.
    let pid: pid_t
    private let supervisor: Supervisor

    /// `arguments[0]` is the absolute path of the program. The environment is the whole one. Neither may be logged: the
    /// environment holds the askpass token.
    convenience init(
        _ arguments: [String], environment: [String: String], input: Stream = .pipe, output: Stream = .pipe
    ) throws(VFSError) {
        try self.init(arguments.map { Array($0.utf8) }, environment: environment, input: input, output: output)
    }

    /// As above, with arguments as bytes, each of which reaches the program unchanged.
    init(
        _ arguments: [[UInt8]], environment: [String: String], input: Stream = .pipe, output: Stream = .pipe
    ) throws(VFSError) {
        var ours: [Int32] = []
        var theirs: [Int32] = []
        defer { for descriptor in theirs { Foundation.close(descriptor) } }
        do throws(VFSError) {
            func end(_ stream: Stream, childReads: Bool) throws(VFSError) -> PipeEnd.Descriptors? {
                guard stream == .pipe else {
                    theirs.append(try openNull())
                    return nil
                }
                let pipe = try makePipe()
                theirs.append(childReads ? pipe.reader : pipe.writer)
                let data = childReads ? pipe.writer : pipe.reader
                ours.append(data)
                let wake = try makePipe()
                ours += [wake.reader, wake.writer]
                return .init(data: data, wake: wake)
            }
            let inputEnd = try end(input, childReads: true)
            let outputEnd = try end(output, childReads: false)
            let error = try makePipe()
            theirs.append(error.writer)
            ours.append(error.reader)

            pid = try spawn(
                arguments, environment: environment, input: theirs[0], output: theirs[1], error: theirs[2])
            supervisor = Supervisor(
                pid: pid, input: inputEnd.map { PipeEnd($0, label: "ssh.child.input") },
                output: outputEnd.map { PipeEnd($0, label: "ssh.child.output") }, error: error.reader)
        } catch {
            for descriptor in ours { Foundation.close(descriptor) }
            throw error
        }
        // The thread keeps the supervisor alive, not this object.
        Thread.detachNewThread { [supervisor] in supervisor.reap() }
    }

    deinit { supervisor.terminate() }

    /// Returns when all bytes are in the pipe. Throws `.connectionLost` when the child no longer reads or after
    /// `terminate()` or `close()`, and `.cancelled` when the task was cancelled, which also terminates the child.
    func write(_ data: Data) async throws(VFSError) {
        try await terminatingOnCancel { [input = supervisor.input] in
            await input?.write(data) ?? .failure(.connectionLost)
        }
    }

    /// At most `count` bytes, which must be positive, and at most 256 KiB; nil at end of file. The pipe is read only
    /// here, so a child whose output nobody asks for has to wait. After the child has ended, reading goes on to the end
    /// of file. Throws `.connectionLost` after `terminate()` or `close()`, and `.cancelled` when the task was
    /// cancelled, which also terminates the child.
    func read(upTo count: Int) async throws(VFSError) -> Data? {
        try await terminatingOnCancel { [output = supervisor.output] in
            await output?.read(upTo: count) ?? .success(nil)
        }
    }

    /// The last 16 KiB of standard error. Complete once `exit` is set.
    var errorOutput: Data { supervisor.errors.tail }

    /// Of all of standard error so far, not only of the end that is kept.
    var errorOutputLength: Int { supervisor.errors.length }

    var exit: Exit? { supervisor.exit }

    /// Waits for the end of the child even when the task is cancelled: use `terminate()` to bring it about.
    func waitForExit() async -> Exit { await supervisor.waitForExit() }

    /// SIGTERM to the process group, SIGKILL after 500 ms. Returns at once; more calls do nothing. Calls of `read` and
    /// `write` that wait return at once, whoever holds the pipes.
    func terminate() { supervisor.terminate() }

    /// Cancel the task when the child has ended in time. It succeeds only when the time was up.
    func terminate(after limit: Duration) -> Task<Void, any Error> {
        Task {
            try await Task.sleep(for: limit)
            terminate()
        }
    }

    /// Closes standard input, gives the child 500 ms to end, then `terminate()`. Returns when it has ended, also when
    /// the task is cancelled. Calls of `read` and `write` that wait return at once, so read what is wanted before.
    func close() async -> Exit { await supervisor.close() }

    private func terminatingOnCancel<T: Sendable>(
        _ transfer: @Sendable () async -> Result<T, VFSError>
    ) async throws(VFSError) -> T {
        let result = await withTaskCancellationHandler(operation: transfer) { [supervisor] in supervisor.terminate() }
        if Task.isCancelled {
            // The cancellation may have come after the handler was gone.
            supervisor.terminate()
            throw .cancelled
        }
        return try result.get()
    }
}

/// What has to live until the child has ended, whether or not anybody still holds the `ChildProcess`.
private final class Supervisor: Sendable {
    private struct State {
        var isTerminated = false
        /// From then on the process id may belong to somebody else, so nothing is signalled any more.
        var isReaped = false
        var exit: ChildProcess.Exit?
        var waiting: [CheckedContinuation<ChildProcess.Exit, Never>] = []
    }

    let input: PipeEnd?
    let output: PipeEnd?
    let errors: ErrorTail
    private let pid: pid_t
    private let state = Mutex(State())
    /// For standard error and the timers. Nothing on it waits.
    private let queue = DispatchQueue(label: "ssh.child")

    init(pid: pid_t, input: PipeEnd?, output: PipeEnd?, error: Int32) {
        self.pid = pid
        self.input = input
        self.output = output
        errors = ErrorTail(error, queue: queue)
    }

    var exit: ChildProcess.Exit? { state.withLock { $0.exit } }

    /// Blocks its thread until the child has ended, and reports that.
    func reap() {
        // Without reaping: until `waitpid` the dead leader keeps its id, and so the group's, from being used again.
        var info = siginfo_t()
        var result: Int32
        repeat { result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) } while result < 0 && errno == EINTR
        let exit = state.withLock { state in
            state.isReaped = true
            // Somebody else has reaped the child, so the id is no longer ours to signal.
            guard result == 0 else { return ChildProcess.Exit(status: 255, signal: nil) }
            kill(-pid, SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            let signal = status & 0x7F
            return signal == 0 ? .init(status: status >> 8 & 0xFF, signal: nil) : .init(status: 255, signal: signal)
        }
        // Nobody reads it any more, even if another process holds the other end.
        input?.shut()
        queue.sync { errors.finish() }
        let waiting = state.withLock { state in
            state.exit = exit
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume(returning: exit) }
    }

    func waitForExit() async -> ChildProcess.Exit {
        await withCheckedContinuation { continuation in
            let exit = state.withLock { state in
                if state.exit == nil { state.waiting.append(continuation) }
                return state.exit
            }
            if let exit { continuation.resume(returning: exit) }
        }
    }

    func terminate() {
        let isFirst = state.withLock { state in
            guard !state.isTerminated else { return false }
            state.isTerminated = true
            if !state.isReaped { kill(-pid, SIGTERM) }
            return true
        }
        guard isFirst else { return }
        input?.shut()
        output?.shut()
        queue.asyncAfter(deadline: .now() + grace) { [weak self] in
            guard let self else { return }
            state.withLock { if !$0.isReaped { kill(-pid, SIGKILL) } }
        }
    }

    func close() async -> ChildProcess.Exit {
        input?.shut()
        // Open until the child has ended, because it may still write, and SIGPIPE would replace its status.
        output?.interrupt()
        queue.asyncAfter(deadline: .now() + grace) { [weak self] in self?.terminate() }
        let exit = await waitForExit()
        output?.shut()
        return exit
    }
}

/// Our end of a pipe. All calls on its descriptors are made on one serial queue, which may wait for the other end, so
/// that the cooperative pool never does. Only the wake pipe's writer is closed elsewhere, which ends such a wait.
private final class PipeEnd: Sendable {
    struct Descriptors {
        let data: Int32
        let wake: PipeDescriptors
    }

    private struct State {
        var isInterrupted = false
        var isShut = false
    }

    private let descriptor: Int32
    private let wake: PipeDescriptors
    private let queue: DispatchQueue
    private let state = Mutex(State())

    init(_ descriptors: Descriptors, label: String) {
        descriptor = descriptors.data
        wake = descriptors.wake
        queue = DispatchQueue(label: label)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        #if canImport(Darwin)
            _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        #endif
    }

    func read(upTo count: Int) async -> Result<Data?, VFSError> {
        precondition(count > 0)
        return await onQueue { [self] in
            let size = min(count, 256 << 10)
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 1)
            defer { buffer.deallocate() }
            return transfer(waitingFor: POLLIN) { Foundation.read(descriptor, buffer.baseAddress, size) }
                .map { $0 == 0 ? nil : Data(buffer.prefix($0)) }
        }
    }

    func write(_ data: Data) async -> Result<Void, VFSError> {
        await onQueue { [self] in
            data.withUnsafeBytes { bytes in
                var rest = bytes[...]
                while !rest.isEmpty {
                    let bytes = UnsafeRawBufferPointer(rebasing: rest)
                    switch transfer(waitingFor: POLLOUT, { writeWithoutSignal(bytes) }) {
                    case .success(let count): rest = rest.dropFirst(count)
                    case .failure(let error): return .failure(error)
                    }
                }
                return .success(())
            }
        }
    }

    /// Ends the call that waits, and all later ones, with `.connectionLost`. The descriptor stays open.
    func interrupt() {
        state.withLock { state in
            guard !state.isInterrupted else { return }
            state.isInterrupted = true
            Foundation.close(wake.writer)
        }
    }

    /// `interrupt()`, and closes the pipe as soon as no call uses it.
    func shut() {
        interrupt()
        let isFirst = state.withLock { state in
            defer { state.isShut = true }
            return !state.isShut
        }
        guard isFirst else { return }
        queue.async { [descriptor, wake] in
            Foundation.close(descriptor)
            Foundation.close(wake.reader)
        }
    }

    private func onQueue<T: Sendable>(
        _ body: @escaping @Sendable () -> Result<T, VFSError>
    ) async -> Result<T, VFSError> {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }

    /// Repeats a `read` or `write` until it has moved something or met the end of file.
    private func transfer(waitingFor event: Int32, _ call: () -> Int) -> Result<Int, VFSError> {
        while !state.withLock({ $0.isInterrupted }) {
            let count = call()
            if count >= 0 { return .success(count) }
            switch errno {
            case EINTR: continue
            case EAGAIN:
                var descriptors = [
                    pollfd(fd: descriptor, events: Int16(event), revents: 0),
                    pollfd(fd: wake.reader, events: Int16(POLLIN), revents: 0),
                ]
                poll(&descriptors, 2, -1)
            case EPIPE: return .failure(.connectionLost)
            case let code: return .failure(.posix(code))
            }
        }
        return .failure(.connectionLost)
    }

    /// Without a reader, EPIPE and no SIGPIPE. The handler of the whole process stays as it is.
    private func writeWithoutSignal(_ bytes: UnsafeRawBufferPointer) -> Int {
        #if canImport(Darwin)
            return Foundation.write(descriptor, bytes.baseAddress, bytes.count)  // F_SETNOSIGPIPE is set
        #else
            var pipeSignal = sigset_t()
            sigemptyset(&pipeSignal)
            sigaddset(&pipeSignal, SIGPIPE)
            var previous = sigset_t()
            pthread_sigmask(SIG_BLOCK, &pipeSignal, &previous)
            let count = Foundation.write(descriptor, bytes.baseAddress, bytes.count)
            let code = errno
            if count < 0, code == EPIPE {
                // The signal waits for this thread, and would arrive as soon as it is no longer blocked.
                var now = timespec()
                while sigtimedwait(&pipeSignal, nil, &now) < 0, errno == EINTR {}
            }
            pthread_sigmask(SIG_SETMASK, &previous, nil)
            errno = code
            return count
        #endif
    }
}

/// Reads standard error as it comes, so that the child never waits for it, and keeps the end of it.
private final class ErrorTail: Sendable {
    private static let limit = 16 << 10
    /// A pipe holds no more than this.
    private static let pipeCapacity = 64 << 10

    // @unchecked: a source may be used from any thread, but Dispatch on Linux does not declare it.
    private struct Source: @unchecked Sendable { let source: any DispatchSourceRead }

    private let descriptor: Int32
    private let source: Source
    private let kept = Mutex((tail: Data(), length: 0))

    init(_ descriptor: Int32, queue: DispatchQueue) {
        self.descriptor = descriptor
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        self.source = Source(source: source)
        source.setCancelHandler { Foundation.close(descriptor) }
        source.setEventHandler { [weak self] in _ = self?.readSome() }
        source.activate()
    }

    var tail: Data { kept.withLock { $0.tail } }
    var length: Int { kept.withLock { $0.length } }

    /// Call it on the queue when the child has ended. Takes what is in the pipe and does not wait for end of file,
    /// because another process may hold the pipe, and may go on writing.
    func finish() {
        var count = 0
        while count < Self.pipeCapacity {
            let more = readSome()
            if more == 0 { break }
            count += more
        }
        source.source.cancel()
    }

    /// 0 when there is nothing.
    private func readSome() -> Int {
        guard !source.source.isCancelled else { return 0 }
        return withUnsafeTemporaryAllocation(byteCount: Self.limit, alignment: 1) { buffer in
            let count = Foundation.read(descriptor, buffer.baseAddress, buffer.count)
            if count == 0 { source.source.cancel() }
            guard count > 0 else { return 0 }
            kept.withLock { kept in
                kept.tail = Data((kept.tail + buffer.prefix(count)).suffix(Self.limit))
                kept.length += count
            }
            return count
        }
    }
}

private func openNull() throws(VFSError) -> Int32 {
    let descriptor = open("/dev/null", O_RDWR | O_CLOEXEC)
    guard descriptor >= 0 else { throw .posix(errno) }
    return descriptor
}
