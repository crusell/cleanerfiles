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
    /// Returns the answer, or nil to refuse. Its task is cancelled when `ssh` no longer waits, or on `close()`. For a
    /// notice, which has no answer, it returns only then.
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
    /// The process group that may ask; nil when nobody may. Locked while `ssh` is started, so that an early question
    /// waits, on its own thread.
    private let group = Mutex<pid_t?>(nil)
    /// The open connections; nil after `close()`.
    private let connections = Mutex<[Int32: AskpassSocket]?>([:])

    public init(runtimeDirectory: String, peerCheck: AskpassPeerCheck, handler: @escaping Handler) throws(VFSError) {
        let path = "\(runtimeDirectory)/a\(Self.randomHex(digits: 15))"
        socketPath = path
        token = Self.randomHex(digits: 64)
        self.peerCheck = peerCheck
        self.handler = handler

        guard let socket = AskpassSocket.make() else { throw .posix(errno) }
        // Nobody can connect before `listen`, so the mode is right from the first connection on.
        guard let bound = AskpassSocket.withAddress(path, { bind(socket.descriptor, $0, $1) }) else {
            Foundation.close(socket.descriptor)
            throw .nameInvalid(path)
        }
        guard bound == 0, chmod(path, 0o600) == 0, fcntl(socket.descriptor, F_SETFL, O_NONBLOCK) == 0,
            listen(socket.descriptor, 8) == 0
        else {
            let error = VFSError.posix(errno)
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

    /// Runs `launch`, which starts the `ssh` of this attempt. Its `id` is the id of its group too. Only
    /// members of that group are answered. A question that comes while `launch` runs waits for its end.
    @discardableResult
    func admitGroup<Process: Sendable>(
        _ id: (Process) -> pid_t, startedBy launch: () throws(VFSError) -> Process
    ) throws(VFSError) -> Process {
        try group.withLock { (group) throws(VFSError) in
            group = nil
            let process = try launch()
            group = id(process)
            return process
        }
    }

    /// Ends every open question and removes the socket. The token is worthless afterwards. Call it before `ssh` is reaped,
    /// or right after: from then on the id of its group can be given to processes that have nothing to do with it.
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
        // The group before the signature. Both go by the process id of the peer, which can be given to another process
        // once the peer has ended: the kernel makes the audit token when it is asked for, not at `connect`. In this
        // order the process that has the id at the end must be `cfm-askpass`. In the other one, a `cfm-askpass` that a
        // stranger ran could end and leave its id to any program in the group.
        guard isInGroup(socket) else {
            log.warning("Refused an askpass request: the program was not started by the ssh of this attempt")
            return nil
        }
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

    private func isInGroup(_ socket: AskpassSocket) -> Bool {
        guard let group = group.withLock({ $0 }), let peer = socket.peerProcessID else { return false }
        return getpgid(peer) == group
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

    private static func randomHex(digits: Int) -> String {
        (0..<digits).map { _ in String(Int.random(in: 0..<16), radix: 16) }.joined()
    }
}
