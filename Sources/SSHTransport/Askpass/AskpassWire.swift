import Foundation

/// What `cfm-askpass` and the engine say to each other (protocols.md section 3.3). A frame is a 4-byte big-endian
/// length and that many bytes. The request holds token, prompt and hint, separated by NUL, which none of them can
/// contain. The reply is the answer. To refuse, the engine closes the socket without a reply.
enum AskpassWire {
    static let longestRequest = 8 * 1024
    static let longestReply = 4 * 1024

    static func request(token: Data, prompt: AskpassPrompt) -> Data {
        var request = token + [0] + prompt.text
        if let hint = prompt.hint { request += [0] + hint }
        return request
    }

    static func parse(_ request: Data) -> (token: Data, prompt: AskpassPrompt)? {
        let parts = request.split(separator: 0, omittingEmptySubsequences: false).map { Data($0) }
        guard (2...3).contains(parts.count) else { return nil }
        return (parts[0], AskpassPrompt(text: parts[1], hint: parts.count == 3 ? parts[2] : nil))
    }
}

/// One end of a connection, with blocking calls.
struct AskpassSocket {
    let descriptor: Int32

    /// Makes the socket private to this process, and a write to a peer that has gone an error instead of a signal.
    init(_ descriptor: Int32) {
        self.descriptor = descriptor
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    static func make() -> AskpassSocket? {
        #if canImport(Darwin)
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
            let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        return descriptor < 0 ? nil : AskpassSocket(descriptor)
    }

    /// Calls `body` with the address of `path`; nil when the path is too long for one.
    static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let fits = withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            guard path.utf8.count < bytes.count else { return false }
            bytes.copyBytes(from: path.utf8)
            return true
        }
        guard fits else { return nil }
        return withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// nil when the system does not tell, for example because the peer has gone.
    var peerProcessID: pid_t? {
        #if canImport(Darwin)
            var peer = pid_t()
            var size = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0 else { return nil }
        #else
            // The fields of `ucred`, which glibc declares only with _GNU_SOURCE, and Swift does not define that.
            var credentials = (pid: pid_t(), user: uid_t(), group: gid_t())
            var size = socklen_t(MemoryLayout.size(ofValue: credentials))
            guard getsockopt(descriptor, SOL_SOCKET, SO_PEERCRED, &credentials, &size) == 0 else { return nil }
            let peer = credentials.pid
        #endif
        // To `getpgid`, 0 would mean this process.
        return peer > 0 ? peer : nil
    }

    func send(_ content: UnsafeRawBufferPointer) -> Bool {
        withUnsafeBytes(of: UInt32(content.count).bigEndian, sendAll) && sendAll(content)
    }

    /// nil when the peer closes the connection before the end of a frame, or announces more than `limit` bytes.
    func receive(atMost limit: Int) -> Data? {
        guard let header = receiveExactly(4) else { return nil }
        let count = header.reduce(0) { $0 << 8 | Int($1) }
        return count <= limit ? receiveExactly(count) : nil
    }

    /// Returns when either side has ended the connection.
    func waitForEnd() {
        while receiveExactly(1) != nil {}
    }

    /// Wakes a call that waits in another thread, which `close` does not.
    func end() { shutdown(descriptor, Int32(SHUT_RDWR)) }

    private func sendAll(_ bytes: UnsafeRawBufferPointer) -> Bool {
        #if canImport(Darwin)
            let flags: Int32 = 0
        #else
            let flags = Int32(MSG_NOSIGNAL)
        #endif
        var rest = bytes[...]
        while !rest.isEmpty {
            let count = Foundation.send(
                descriptor, UnsafeRawBufferPointer(rebasing: rest).baseAddress, rest.count, flags)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            rest = rest.dropFirst(count)
        }
        return true
    }

    private func receiveExactly(_ count: Int) -> Data? {
        var data = Data(count: count)
        var filled = 0
        while filled < count {
            let received = data.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress! + filled, count - filled, 0) }
            if received < 0, errno == EINTR { continue }
            guard received > 0 else { return nil }
            filled += received
        }
        return data
    }
}
