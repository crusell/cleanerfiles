import Diagnostics
import Dispatch
import Foundation
import Synchronization
import VFS

private let log = Log(.sshTransport)

/// A question of `ssh`, byte for byte. A server can choose parts of the text, so it need not be UTF-8.
public struct AskpassPrompt: Sendable, Equatable {
    public var text: Data
    /// `SSH_ASKPASS_PROMPT`; nil when `ssh` did not set it.
    public var hint: Data?

    public init(text: Data, hint: Data?) {
        self.text = text
        self.hint = hint
    }
}

/// Takes the questions of the `ssh` processes of one connection attempt (security.md section 5.6). Socket and token
/// belong to that attempt: when authentication has ended, call `close()`, and nothing is answered any more.
public final class AskpassServer: Sendable {
    /// Returns the answer, or nil to refuse. Its task is cancelled when `ssh` no longer waits, or on `close()`.
    public typealias Handler = @Sendable (AskpassPrompt) async -> Secret?

    /// For `CFM_ASKPASS_SOCKET`.
    public let socketPath: String
    /// For `CFM_ASKPASS_TOKEN`. A secret: it must not be logged.
    public let token: String

    private let peerCheck: AskpassPeerCheck
    private let handler: Handler
    private let listener: Listener
    // @unchecked: a source may be used from any thread, but Dispatch on Linux does not declare it.
    private struct Listener: @unchecked Sendable { let source: any DispatchSourceRead }
    /// The open connections; nil after `close()`.
    private let connections = Mutex<[Int32: AskpassSocket]?>([:])

    public init(runtimeDirectory: String, peerCheck: AskpassPeerCheck, handler: @escaping Handler) throws(VFSError) {
        let path = "\(runtimeDirectory)/a\(Self.randomHex(bytes: 8).prefix(15))"
        socketPath = path
        token = Self.randomHex(bytes: 32)
        self.peerCheck = peerCheck
        self.handler = handler

        guard let socket = AskpassSocket.make() else { throw Self.error() }
        // Nobody can connect before `listen`, so the mode is right from the first connection on.
        guard let bound = AskpassSocket.withAddress(path, { bind(socket.descriptor, $0, $1) }) else {
            Foundation.close(socket.descriptor)
            throw .nameInvalid(path)
        }
        guard bound == 0, chmod(path, 0o600) == 0, fcntl(socket.descriptor, F_SETFL, O_NONBLOCK) == 0,
            listen(socket.descriptor, 8) == 0
        else {
            let error = Self.error()
            Foundation.close(socket.descriptor)
            if bound == 0 { unlink(path) }
            throw error
        }
        let source = DispatchSource.makeReadSource(
            fileDescriptor: socket.descriptor, queue: DispatchQueue(label: "askpass"))
        listener = Listener(source: source)
        source.setCancelHandler { Foundation.close(socket.descriptor) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let descriptor = accept(socket.descriptor, nil, nil)
            if descriptor >= 0 {
                serve(AskpassSocket(descriptor))
            } else if ![EAGAIN, EINTR, ECONNABORTED].contains(errno) {
                // Without a free descriptor the connection would stay in the queue and call this again at once.
                log.warning("Could not accept an askpass connection: \(.public(String(cString: strerror(errno))))")
                close()
            }
        }
        source.activate()
    }

    deinit { close() }

    /// Ends every open question and removes the socket. The token is worthless afterwards.
    public func close() {
        let open = connections.withLock { connections in
            defer { connections = nil }
            // In the lock, because a descriptor is closed only after it has left the dictionary.
            for socket in (connections ?? [:]).values { socket.end() }
            return connections != nil
        }
        guard open else { return }
        listener.source.cancel()
        unlink(socketPath)
    }

    /// On a thread of its own, which waits until the connection ends.
    private func serve(_ socket: AskpassSocket) {
        // An accepted socket is non-blocking like its listener on macOS.
        _ = fcntl(socket.descriptor, F_SETFL, 0)
        let isOpen = connections.withLock { connections in
            connections?[socket.descriptor] = socket
            return connections != nil
        }
        guard isOpen else {
            Foundation.close(socket.descriptor)
            return
        }
        Thread.detachNewThread { [self] in
            if let prompt = authenticatedPrompt(socket) {
                let finished = DispatchSemaphore(value: 0)
                let task = Task {
                    Self.reply(await handler(prompt), on: socket)
                    socket.end()
                    finished.signal()
                }
                socket.waitForEnd()
                task.cancel()
                finished.wait()
            }
            _ = connections.withLock { $0?.removeValue(forKey: socket.descriptor) }
            Foundation.close(socket.descriptor)
        }
    }

    private func authenticatedPrompt(_ socket: AskpassSocket) -> AskpassPrompt? {
        guard peerCheck.accepts(socket.descriptor) else {
            log.warning("Refused an askpass request: the program is not cfm-askpass")
            return nil
        }
        guard let request = socket.receive(atMost: AskpassWire.longestRequest).flatMap(AskpassWire.parse) else {
            log.warning("Refused an askpass request: it is malformed")
            return nil
        }
        guard Self.isEqual(request.token, Data(token.utf8)) else {
            log.warning("Refused an askpass request: the token is wrong")
            return nil
        }
        return request.prompt
    }

    /// Not inlined and not async, so that the secret is released, and so erased, before the connection ends.
    @inline(never)
    private static func reply(_ answer: consuming Secret?, on socket: AskpassSocket) {
        _ = answer?.withUnsafeBytes(socket.send)
    }

    /// Takes the same time wherever the first difference is.
    private static func isEqual(_ first: Data, _ second: Data) -> Bool {
        first.count == second.count && zip(first, second).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func randomHex(bytes: Int) -> String {
        (0..<bytes).map { _ in
            let byte = UInt8.random(in: .min ... .max)
            return String(byte >> 4, radix: 16) + String(byte & 15, radix: 16)
        }.joined()
    }

    private static func error() -> VFSError {
        .other(domain: "POSIX", code: Int(errno), message: String(cString: strerror(errno)))
    }
}
