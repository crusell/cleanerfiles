#if canImport(Darwin)
    import Dispatch
    import Foundation
    import Synchronization
    import VFS

    /// Opens SMB connections (`local-files.md` section 12.1). A protocol, so that `AppCore` can be tested without macOS
    /// mounting anything.
    public protocol ShareMounter: Sendable {
        /// Returns the mount point, also when the share was already mounted. macOS can show its windows for the password
        /// and for the share meanwhile. Ends with `cancelled` as soon as the task is cancelled.
        func mount(_ connection: ConnectionSpec) async throws -> VFSPath
    }

    /// Only for the app process, and only after an action of the user: a mount can show a window.
    public struct NetworkShareMounter: ShareMounter {
        private let system: any ShareSystem
        private let lookups = BlockingQueue()

        public init() {
            self.init(system: NetFSShareSystem())
        }

        init(system: any ShareSystem) {
            self.system = system
        }

        public func mount(_ connection: ConnectionSpec) async throws -> VFSPath {
            try connection.validate()
            guard case .smb(let options) = connection.options else { throw VFSError.unsupported(operation: "mount") }
            let share = options.share
            if let path = try await mountPoint(of: connection, share) { return path }

            let (status, mountPoints) = try await MountRequest(system).run(
                shareAddress(connection, share), connection.user)
            if status == 0, let first = mountPoints.first { return try vfsPath(first.utf8) }
            if status == EEXIST, let path = try await mountPoint(of: connection, share) { return path }
            throw mountError(status, share: share)
        }

        private func mountPoint(of connection: ConnectionSpec, _ share: String) async throws -> VFSPath? {
            guard !share.isEmpty else { return nil }
            return try await lookups.run { [system] in
                system.mountedShares().first { isShare($0.address, connection, share) }?.path
            }
        }
    }

    /// What the mounter needs from macOS. The calls can block.
    protocol ShareSystem: Sendable {
        /// The network volumes, with the address that would mount each one again.
        func mountedShares() -> [(path: VFSPath, address: URL)]

        /// When `status` is 0, `completion` is called once on `queue`, but never after `cancel`, which must be called on
        /// `queue` too. With any other status `completion` is not called.
        func mount(
            _ address: URL, user: String?, on queue: DispatchQueue,
            completion: @escaping @Sendable (_ status: Int32, _ mountPoints: [String]) -> Void
        ) -> (status: Int32, cancel: @Sendable () -> Void)
    }

    /// One wait for macOS, which ends exactly once.
    private final class MountRequest: Sendable {
        typealias Outcome = (status: Int32, mountPoints: [String])

        private struct State {
            var continuation: CheckedContinuation<Outcome, any Error>?
            var isOver = false
            var cancel: (@Sendable () -> Void)?
        }

        private let system: any ShareSystem
        private let state = Mutex(State())
        /// Serial, so that a cancel cannot meet a completion that is running.
        private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.localfs.mount")

        init(_ system: any ShareSystem) {
            self.system = system
        }

        func run(_ address: URL, _ user: String?) async throws -> Outcome {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let isOver = state.withLock { state in
                        if !state.isOver { state.continuation = continuation }
                        return state.isOver
                    }
                    if isOver { return continuation.resume(throwing: VFSError.cancelled) }
                    queue.async { [self] in start(address, user) }
                }
            } onCancel: {
                end(.failure(VFSError.cancelled))
                queue.async { [self] in state.withLock { $0.cancel.take() }?() }
            }
        }

        private func start(_ address: URL, _ user: String?) {
            guard !state.withLock({ $0.isOver }) else { return }
            let (status, cancel) = system.mount(address, user: user, on: queue) { [self] status, mountPoints in
                state.withLock { $0.cancel = nil }
                end(.success((status, mountPoints)))
            }
            if status == 0 {
                state.withLock { $0.cancel = cancel }
            } else {
                end(.success((status, [])))
            }
        }

        private func end(_ result: Result<Outcome, any Error>) {
            let continuation = state.withLock { state in
                state.isOver = true
                return state.continuation.take()
            }
            continuation?.resume(with: result)
        }
    }

    /// Without the user, who is a separate argument. Never with a password.
    func shareAddress(_ connection: ConnectionSpec, _ share: String) -> URL {
        let host = connection.host.contains(":") ? "[\(connection.host)]" : connection.host
        let port = connection.port.map { ":\($0)" } ?? ""
        let unreserved = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        // A valid connection has nothing else that needs an escape.
        return URL(string: "smb://\(host)\(port)/\(share.addingPercentEncoding(withAllowedCharacters: unreserved)!)")!
    }

    private func isShare(_ address: URL, _ connection: ConnectionSpec, _ share: String) -> Bool {
        guard let parts = URLComponents(url: address, resolvingAgainstBaseURL: false),
            parts.scheme?.lowercased() == "smb", let host = parts.host
        else { return false }
        let name = parts.path.split(separator: "/").first ?? ""
        return host.trimmingCharacters(in: ["[", "]"]).lowercased() == connection.host.lowercased()
            && parts.port ?? 445 == Int(connection.port ?? 445)
            && name.lowercased() == share.lowercased()
            && (connection.user == nil || parts.user == connection.user)
    }

    /// The table of `local-files.md` section 12.1.
    func mountError(_ status: Int32, share: String) -> VFSError {
        let path = (try? VFSPath.root.appending(share)) ?? .root
        return switch status {
        case -128: .cancelled
        case EAUTH: .authenticationFailed(reason: "The server did not accept the user name or the password.")
        case -5045, -5046: .authenticationFailed(reason: "The password must be changed first.")
        case -5999: .authenticationFailed(reason: "The account is restricted.")
        case -5997: .authenticationFailed(reason: "The server offers no sign-in method that macOS supports.")
        case -6004: .authenticationFailed(reason: "The server does not accept guests.")
        case EACCES, EPERM: .permissionDenied(path)
        case ENOENT, -5998, -6003: .notFound(path)
        case EHOSTUNREACH, EHOSTDOWN, ENETUNREACH:
            .other(domain: "network", code: Int(status), message: posixMessage(status))
        case ECONNREFUSED: .connectionRefused
        case ETIMEDOUT: .timedOut
        case -5996: .unsupported(operation: "mount")
        case EEXIST: .alreadyExists(path)
        default: .other(domain: "NetFS", code: Int(status), message: "macOS could not mount the share.")
        }
    }
#endif
