import Foundation
import Synchronization

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Runs blocking work on its own thread, so that it never occupies the cooperative pool.
package func onDedicatedThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        Thread.detachNewThread { continuation.resume(with: Result(catching: body)) }
    }
}

/// A plain TCP socket on 127.0.0.1. Blocking: call it from onDedicatedThread, from one thread at a time.
package final class LoopbackSocket: Sendable {
    package enum Failure: Error, Equatable {
        case timedOut, closed, reset
        case system(Int32)

        fileprivate init(code: Int32) {
            switch code {
            // ECONNABORTED: the client was gone before accept.
            case ECONNRESET, EPIPE, ECONNABORTED: self = .reset
            default: self = .system(code)
            }
        }
    }

    private struct State {
        var descriptor: Int32?  // nil once closed
        var buffer: [UInt8] = []  // received, but not yet returned by read or readLine
    }

    /// The local port.
    package let port: UInt16
    private let state: Mutex<State>

    /// Takes over `descriptor`.
    private init(descriptor: Int32, port: UInt16) {
        self.port = port
        state = Mutex(State(descriptor: descriptor))
    }

    deinit { close() }

    /// Listens on 127.0.0.1, on a port that the kernel chooses.
    package static func listen() throws -> LoopbackSocket {
        let socket = try bound()
        try socket.withDescriptor { try check(startListening($0)) }
        return socket
    }

    package static func connect(port: UInt16, deadline: ContinuousClock.Instant) throws -> LoopbackSocket {
        let socket = try bound()
        let connected = try socket.withDescriptor { descriptor in
            if startConnecting(descriptor, port: port) == 0 { return true }
            // An interrupted connect goes on in the background, like one that does not block.
            guard errno == EINPROGRESS || errno == EINTR else { throw Failure(code: errno) }
            return false
        }
        if !connected {
            try waitForEvent(POLLOUT, on: socket.withDescriptor { $0 }, until: deadline)
            let code = try socket.withDescriptor { try pendingError($0) }
            guard code == 0 else { throw Failure(code: code) }
        }
        return socket
    }

    package func accept(deadline: ContinuousClock.Instant) throws -> LoopbackSocket {
        let descriptor = Int32(try perform(whenReady: POLLIN, deadline: deadline) { Int(acceptConnection($0)) })
        let socket = LoopbackSocket(descriptor: descriptor, port: port)
        try makeNonBlocking(descriptor)
        // This fails on macOS when the client has already gone. The next read or write reports that.
        _ = setOptions(descriptor)
        return socket
    }

    /// Returns what is available, at least one byte. Empty at an orderly end.
    package func read(deadline: ContinuousClock.Instant) throws -> [UInt8] {
        let buffered = state.withLock { state in
            defer { state.buffer = [] }
            return state.buffer
        }
        return buffered.isEmpty ? try receive(deadline: deadline) : buffered
    }

    /// Returns at least one byte and at most `count` or 64 KiB. Empty at an orderly end.
    /// No more than that is taken from the kernel, so a slow reader slows the peer down.
    package func read(upTo count: Int, deadline: ContinuousClock.Instant) throws -> [UInt8] {
        let buffered = state.withLock { state in
            let part = Array(state.buffer.prefix(count))
            state.buffer.removeFirst(part.count)
            return part
        }
        return buffered.isEmpty ? try receive(upTo: min(count, 65536), deadline: deadline) : buffered
    }

    /// Returns a line up to and including LF. Throws `.closed` when the connection ends first.
    package func readLine(deadline: ContinuousClock.Instant) throws -> [UInt8] {
        while true {
            let line: [UInt8]? = state.withLock { state in
                guard let end = state.buffer.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
                defer { state.buffer.removeSubrange(...end) }
                return Array(state.buffer[...end])
            }
            if let line { return line }
            let bytes = try receive(deadline: deadline)
            guard !bytes.isEmpty else { throw Failure.closed }
            state.withLock { $0.buffer += bytes }
            // A peer that never stops sending must not get past the deadline.
            if !bytes.contains(UInt8(ascii: "\n")), ContinuousClock.now >= deadline { throw Failure.timedOut }
        }
    }

    package func write(_ bytes: [UInt8], deadline: ContinuousClock.Instant) throws {
        var rest = bytes[...]
        repeat {
            let count = try perform(whenReady: POLLOUT, deadline: deadline) { sendBytes($0, rest) }
            rest = rest.dropFirst(count)
            if !rest.isEmpty, ContinuousClock.now >= deadline { throw Failure.timedOut }
        } while !rest.isEmpty
    }

    /// Closes the connection in order. Safe to call twice.
    package func close() {
        guard let descriptor = takeDescriptor() else { return }
        closeDescriptor(descriptor)
    }

    /// Closes the connection so that the peer sees a reset.
    package func abort() {
        guard let descriptor = takeDescriptor() else { return }
        discardOnClose(descriptor)
        closeDescriptor(descriptor)
    }

    // MARK: - Descriptor

    private static func bound() throws -> LoopbackSocket {
        let descriptor = openStreamSocket()
        try check(descriptor)
        do {
            try makeNonBlocking(descriptor)
            try check(setOptions(descriptor))
            return LoopbackSocket(descriptor: descriptor, port: try bindToLoopback(descriptor))
        } catch {
            closeDescriptor(descriptor)
            throw error
        }
    }

    private func takeDescriptor() -> Int32? {
        state.withLock { state in
            defer { state = State(descriptor: nil) }
            return state.descriptor
        }
    }

    /// Runs one call that does not block, so that the descriptor cannot be closed and reused in the meantime.
    private func withDescriptor<T: Sendable>(_ call: (Int32) throws -> T) throws -> T {
        try state.withLock { state in
            guard let descriptor = state.descriptor else { throw Failure.closed }
            return try call(descriptor)
        }
    }

    private func receive(upTo limit: Int = 4096, deadline: ContinuousClock.Instant) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: limit)
        let count = try perform(whenReady: POLLIN, deadline: deadline) { recv($0, &bytes, bytes.count, 0) }
        return Array(bytes.prefix(count))
    }

    /// Waits for `event`, then makes `call`, which returns a negative number and sets `errno` when it fails.
    private func perform(
        whenReady event: Int32, deadline: ContinuousClock.Instant, _ call: (Int32) -> Int
    ) throws -> Int {
        while true {
            // The lock is not held while waiting.
            try waitForEvent(event, on: withDescriptor { $0 }, until: deadline)
            let (result, code) = try withDescriptor { descriptor in
                let result = call(descriptor)
                return (result, result < 0 ? errno : 0)
            }
            if result >= 0 { return result }
            guard code == EAGAIN || code == EINTR else { throw Failure(code: code) }
            if ContinuousClock.now >= deadline { throw Failure.timedOut }
        }
    }
}

// MARK: - System calls

// These are outside the class because its methods hide the C functions of the same name (accept, close, connect and
// listen). That also needs no `Darwin.` or `Glibc.` prefix.

/// Blocks this thread until `instant`, never shorter.
func waitOnThisThread(until instant: ContinuousClock.Instant) {
    while ContinuousClock.now < instant { _ = poll(nil, 0, milliseconds(until: instant)) }
}

/// The time left, rounded up, so that a wait never ends early. 0 when `deadline` has passed.
private func milliseconds(until deadline: ContinuousClock.Instant) -> Int32 {
    let left = max(.zero, min(deadline - .now, .seconds(3600))).components
    return Int32(left.seconds * 1000 + (left.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000)
}

/// Returns when `event`, an error or a hang-up is reported; the next call on the descriptor tells which.
private func waitForEvent(_ event: Int32, on descriptor: Int32, until deadline: ContinuousClock.Instant) throws {
    var entry = pollfd(fd: descriptor, events: Int16(event), revents: 0)
    while true {
        let result = poll(&entry, 1, milliseconds(until: deadline))
        if result > 0 { return }
        if result < 0, errno != EINTR { throw LoopbackSocket.Failure(code: errno) }
        if ContinuousClock.now >= deadline { throw LoopbackSocket.Failure.timedOut }
    }
}

private func check(_ result: Int32) throws {
    guard result >= 0 else { throw LoopbackSocket.Failure(code: errno) }
}

private func openStreamSocket() -> Int32 {
    #if canImport(Glibc)
        socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    #else
        socket(AF_INET, SOCK_STREAM, 0)
    #endif
}

/// Also keeps the descriptor out of child processes, which would otherwise hold the connection open.
private func makeNonBlocking(_ descriptor: Int32) throws {
    try check(fcntl(descriptor, F_SETFL, O_NONBLOCK))
    try check(fcntl(descriptor, F_SETFD, FD_CLOEXEC))
}

/// Sends each fragment at once and, on macOS, turns SIGPIPE off. Returns -1 on failure.
private func setOptions(_ descriptor: Int32) -> Int32 {
    var on: Int32 = 1
    let size = socklen_t(MemoryLayout<Int32>.size)
    #if canImport(Darwin)
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, size) == 0 else { return -1 }
    #endif
    return setsockopt(descriptor, Int32(IPPROTO_TCP), TCP_NODELAY, &on, size)
}

private func discardOnClose(_ descriptor: Int32) {
    var option = linger(l_onoff: 1, l_linger: 0)
    _ = setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &option, socklen_t(MemoryLayout<linger>.size))
}

private func pendingError(_ descriptor: Int32) throws -> Int32 {
    var code: Int32 = 0
    var size = socklen_t(MemoryLayout<Int32>.size)
    try check(getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &code, &size))
    return code
}

/// Calls `body` with the address 127.0.0.1:`port`.
private func withLoopbackAddress(port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    var address = sockaddr_in()
    #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
    return withUnsafePointer(to: address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
}

/// Binds to a port that the kernel chooses and returns it.
private func bindToLoopback(_ descriptor: Int32) throws -> UInt16 {
    try check(withLoopbackAddress(port: 0) { bind(descriptor, $0, $1) })
    var address = sockaddr_in()
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    try check(
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) }
        })
    return UInt16(bigEndian: address.sin_port)
}

private func startListening(_ descriptor: Int32) -> Int32 { listen(descriptor, 8) }

private func startConnecting(_ descriptor: Int32, port: UInt16) -> Int32 {
    withLoopbackAddress(port: port) { connect(descriptor, $0, $1) }
}

private func acceptConnection(_ descriptor: Int32) -> Int32 { accept(descriptor, nil, nil) }

/// MSG_NOSIGNAL also covers a macOS connection on which SO_NOSIGPIPE could not be set.
private func sendBytes(_ descriptor: Int32, _ bytes: ArraySlice<UInt8>) -> Int {
    bytes.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
}

private func closeDescriptor(_ descriptor: Int32) { _ = close(descriptor) }
