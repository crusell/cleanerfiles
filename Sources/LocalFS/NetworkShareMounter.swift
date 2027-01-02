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
        /// Where the shares of the connections are mounted, without mounting them or showing anything. A connection
        /// whose share is not mounted, or that has no share name, is left out.
        func mountPoints(of connections: [ConnectionSpec]) async -> [ConnectionID: VFSPath]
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
                // NetFS refuses "DOMAIN;user" (macOS 27.2.1).
                shareAddress(connection, share), connection.user?.replacing(";", with: "\\"))
            // With EEXIST the share is mounted already.
            if status == 0 || status == EEXIST, let first = mountPoints.first { return try vfsPath(first.utf8) }
            if status == EEXIST, let path = try await mountPoint(of: connection, share) { return path }
            throw mountError(status, share: share)
        }

        public func mountPoints(of connections: [ConnectionSpec]) async -> [ConnectionID: VFSPath] {
            let wanted = connections.compactMap { connection -> (ConnectionSpec, String)? in
                guard (try? connection.validate()) != nil, case .smb(let options) = connection.options,
                    !options.share.isEmpty
                else { return nil }
                return (connection, options.share)
            }
            guard !wanted.isEmpty else { return [:] }
            let wait = Wait<[ConnectionID: VFSPath]>()
            return
                (try? await wait.value {
                    lookups.submit { [system] in
                        let volumes = system.mountedShares()
                        var found: [ConnectionID: VFSPath] = [:]
                        for (connection, share) in wanted {
                            found[connection.id] = volumes.first { isShare($0.address, connection, share) }?.path
                        }
                        wait.end(.success(found))
                    }
                }) ?? [:]
        }

        private func mountPoint(of connection: ConnectionSpec, _ share: String) async throws -> VFSPath? {
            guard !share.isEmpty else { return nil }
            // A volume whose server does not answer can block the lookup.
            let wait = Wait<VFSPath?>()
            return try await wait.value {
                lookups.submit { [system] in
                    let volume = system.mountedShares().first { isShare($0.address, connection, share) }
                    wait.end(.success(volume?.path))
                }
            }
        }
    }

    /// What the mounter needs from macOS. The calls can block.
    protocol ShareSystem: Sendable {
        /// The network volumes that this user has mounted, with the address that would mount each one again.
        func mountedShares() -> [(path: VFSPath, address: URL)]

        /// When `status` is 0, `completion` is called once on `queue`, but never after `cancel`, which must be called on
        /// `queue` too. With any other status `completion` is not called.
        func mount(
            _ address: URL, user: String?, on queue: DispatchQueue,
            completion: @escaping @Sendable (_ status: Int32, _ mountPoints: [String]) -> Void
        ) -> (status: Int32, cancel: @Sendable () -> Void)
    }

    /// A wait for a call that nothing can stop. It ends exactly once: with the result, or at once when the task is
    /// cancelled.
    private final class Wait<Value: Sendable>: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Value, any Error>?
            var isOver = false
        }

        private let state = Mutex(State())

        var isOver: Bool { state.withLock { $0.isOver } }

        /// `start` is not called when the task is cancelled already.
        func value(
            _ start: () -> Void, onCancel: @escaping @Sendable () -> Void = {}
        ) async throws -> Value {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let isOver = state.withLock { state in
                        if !state.isOver { state.continuation = continuation }
                        return state.isOver
                    }
                    if isOver { continuation.resume(throwing: VFSError.cancelled) } else { start() }
                }
            } onCancel: {
                end(.failure(VFSError.cancelled))
                onCancel()
            }
        }

        func end(_ result: Result<Value, any Error>) {
            let continuation = state.withLock { state in
                state.isOver = true
                return state.continuation.take()
            }
            continuation?.resume(with: result)
        }
    }

    /// One call of `ShareSystem.mount`.
    private final class MountRequest: Sendable {
        private let system: any ShareSystem
        private let wait = Wait<(status: Int32, mountPoints: [String])>()
        private let cancel = Mutex<(@Sendable () -> Void)?>(nil)
        /// Serial, so that a cancel cannot meet a completion that is running.
        private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.localfs.mount")

        init(_ system: any ShareSystem) {
            self.system = system
        }

        func run(_ address: URL, _ user: String?) async throws -> (status: Int32, mountPoints: [String]) {
            try await wait.value {
                queue.async { [self] in start(address, user) }
            } onCancel: { [self] in
                queue.async { [self] in cancel.withLock { $0.take() }?() }
            }
        }

        private func start(_ address: URL, _ user: String?) {
            guard !wait.isOver else { return }
            let (status, cancel) = system.mount(address, user: user, on: queue) { [self] status, mountPoints in
                self.cancel.withLock { $0 = nil }
                wait.end(.success((status, mountPoints)))
            }
            if status == 0 {
                self.cancel.withLock { $0 = cancel }
            } else {
                wait.end(.success((status, [])))
            }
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
        // A volume can also be a folder of a share. That is not the share.
        let path = parts.path.split(separator: "/")
        return host.trimmingCharacters(in: ["[", "]"]).lowercased() == connection.host.lowercased()
            && parts.port ?? 445 == Int(connection.port ?? 445)
            && path.map { $0.lowercased() } == [share.lowercased()]
            && (connection.user.map(comparableUser) ?? parts.user.map(comparableUser)) == parts.user.map(comparableUser)
    }

    /// Windows does not tell cases apart. An address separates the domain with ";", people write "\\".
    private func comparableUser(_ user: String) -> String {
        user.lowercased().replacing("\\", with: ";")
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
