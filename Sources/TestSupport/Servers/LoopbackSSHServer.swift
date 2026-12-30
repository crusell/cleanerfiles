#if os(macOS)
    import Foundation

    /// One /usr/sbin/sshd of this Mac, run by the current user for one test, with keys made for it.
    public struct LoopbackSSHServer: Sendable {
        public let host: String
        /// That of the delaying relay if there is a delay.
        public let port: UInt16
        /// The current user.
        public let user: String
        /// The test's own folder, mode 0700, short path.
        public let root: String
        /// A private key, mode 0600, encrypted with `passphrase`.
        public let keyPath: String
        /// Another accepted key, without a passphrase.
        public let plainKeyPath: String
        /// Random for each server.
        public let passphrase: String
        /// "SHA256:..." as `ssh-keygen -l` prints it.
        public let hostKeyFingerprint: String
        /// The absolute, symlink-free path of an empty folder for seed files. Sessions start here.
        public let tree: String

        private let listener: pid_t

        /// Ends the sftp servers of the sessions that are open now; the SSH connections stay.
        public func endSFTPSessions() async throws {
            let listener = listener
            try await onDedicatedThread {
                // `internal-sftp` runs in a child of the session process and names itself so.
                let table = try Self.processTable()
                let descendants = Self.descendants(of: listener, in: table)
                let servers = table.filter {
                    descendants.contains($0.pid) && $0.arguments.hasSuffix("@internal-sftp")
                }
                try Self.terminate(Set(servers.map(\.pid)))
            }
        }

        /// The listener and the processes that it started, as they are now.
        package func processes() async throws -> Set<pid_t> {
            let listener = listener
            return try await onDedicatedThread {
                Self.descendants(of: listener, in: try Self.processTable()).union([listener])
            }
        }

        /// `delay` is the added round trip. Everything has ended and `root` is gone when this returns or throws.
        public static func run<Result: Sendable>(
            delay: Duration = .zero, _ body: (LoopbackSSHServer) async throws -> Result
        ) async throws -> Result {
            // Neither of the two threads is cancelled with the test, so starting and ending are never left half done.
            let (server, relay) = try await onDedicatedThread { try start(delay: delay) }
            let result: Swift.Result<Result, any Error>
            do {
                result = .success(try await body(server))
            } catch {
                result = .failure(error)
            }
            let ended = await Swift.Result {
                try await onDedicatedThread { try end(listener: server.listener, root: server.root, relay: relay) }
            }
            let value = try result.get()
            try ended.get()
            return value
        }

        // MARK: Start

        private struct Failure: Error, CustomStringConvertible {
            let description: String
        }

        private static func start(delay: Duration) throws -> (LoopbackSSHServer, DelayingRelay?) {
            // Below /private/tmp because the paths of control sockets must be short.
            var template = Array("/private/tmp/cfm-sshd-XXXXXXXX".utf8CString)
            guard let made = template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress!) }) else {
                throw Failure(description: "mkdtemp failed with errno \(errno)")
            }
            let root = String(cString: made)
            var listener: pid_t?
            do {
                let manager = FileManager.default
                let tree = "\(root)/tree"
                for folder in [tree, "\(root)/home"] {
                    try manager.createDirectory(atPath: folder, withIntermediateDirectories: false)
                }
                let passphrase = UUID().uuidString
                for (name, secret) in [("host_key", ""), ("key", passphrase), ("plain_key", "")] {
                    let file = "\(root)/\(name)"
                    _ = try keygen(["-q", "-t", "ed25519", "-N", secret, "-C", "", "-f", file], root: root)
                }
                let accepted = try ["key", "plain_key"].map {
                    try String(contentsOfFile: "\(root)/\($0).pub", encoding: .utf8)
                }
                try accepted.joined().write(toFile: "\(root)/authorized_keys", atomically: true, encoding: .utf8)
                let fields = try keygen(["-l", "-E", "sha256", "-f", "\(root)/host_key.pub"], root: root)
                    .split(separator: " ")
                guard fields.count > 1 else { throw Failure(description: "ssh-keygen -l printed no fingerprint") }

                let (pid, port) = try listen(root: root, tree: tree)
                listener = pid
                let relay = delay > .zero ? try DelayingRelay(to: port, delay: delay) : nil
                let server = LoopbackSSHServer(
                    host: "127.0.0.1", port: relay?.port ?? port, user: NSUserName(), root: root,
                    keyPath: "\(root)/key", plainKeyPath: "\(root)/plain_key", passphrase: passphrase,
                    hostKeyFingerprint: String(fields[1]), tree: tree, listener: pid)
                return (server, relay)
            } catch {
                try? end(listener: listener, root: root, relay: nil)
                throw error
            }
        }

        /// Starts `sshd` on a free port, and on another one if that one is taken in the meantime.
        private static func listen(root: String, tree: String) throws -> (pid_t, UInt16) {
            var log = ""
            for _ in 1...5 {
                let probe = try LoopbackSocket.listen()
                let port = probe.port
                probe.close()
                // StrictModes would refuse the authorised keys because /private/tmp, above them, is writable by all.
                // `root` itself is closed to everyone else.
                try """
                ListenAddress 127.0.0.1
                Port \(port)
                PidFile none
                HostKey \(root)/host_key

                AllowUsers \(NSUserName())
                PermitRootLogin no
                PubkeyAuthentication yes
                AuthenticationMethods publickey
                AuthorizedKeysFile \(root)/authorized_keys
                StrictModes no
                PasswordAuthentication no
                KbdInteractiveAuthentication no
                UsePAM no

                PermitUserRC no
                PermitUserEnvironment no
                # No login shell and no start-up file of the user runs, and no session sees the real home.
                Subsystem sftp internal-sftp -d \(tree)
                ForceCommand internal-sftp -d \(tree)

                UseDNS no
                PerSourcePenalties no
                MaxStartups 1000:30:1000
                MaxSessions 1000

                """.write(toFile: "\(root)/sshd_config", atomically: true, encoding: .utf8)

                let logPath = "\(root)/sshd.log"
                guard FileManager.default.createFile(atPath: logPath, contents: nil) else {
                    throw Failure(description: "The log of sshd cannot be created")
                }
                let process = Process()
                process.executableURL = URL(filePath: "/usr/sbin/sshd")
                process.arguments = ["-D", "-e", "-f", "\(root)/sshd_config"]
                process.environment = ["HOME": "\(root)/home", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = try FileHandle(forWritingTo: URL(filePath: logPath))
                try process.run()

                // Its own line, because another process could be what answers on the port.
                let deadline = ContinuousClock.now + .seconds(60)
                while process.isRunning, ContinuousClock.now < deadline {
                    log = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
                    if log.contains("Server listening on 127.0.0.1 port \(port)"), answers(port: port) {
                        return (process.processIdentifier, port)
                    }
                    waitOnThisThread(until: .now + .milliseconds(20))
                }
                log = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
                let exited = !process.isRunning
                try end(listener: process.processIdentifier, root: nil, relay: nil)
                guard exited, log.contains("Cannot bind any address") else { break }
            }
            throw Failure(description: "sshd did not start: \(log)")
        }

        private static func answers(port: UInt16) -> Bool {
            let deadline = ContinuousClock.now + .seconds(30)
            guard let socket = try? LoopbackSocket.connect(port: port, deadline: deadline) else { return false }
            defer { socket.close() }
            return (try? socket.readLine(deadline: deadline))?.starts(with: "SSH-".utf8) == true
        }

        private static func keygen(_ arguments: [String], root: String) throws -> String {
            try output(of: "/usr/bin/ssh-keygen", arguments, environment: ["HOME": "\(root)/home"])
        }

        // MARK: End

        /// Ends the listener, everything below it and everything with `root` in its arguments, then removes `root`.
        private static func end(listener: pid_t?, root: String?, relay: DelayingRelay?) throws {
            defer {
                relay?.stop()
                if let root { try? FileManager.default.removeItem(atPath: root) }
            }
            var found: Set<pid_t> = []
            // Each process is stopped as it is found, so that none can start another one or leave its parent.
            while true {
                let table = try processTable()
                var now: Set<pid_t> = []
                if let listener, table.contains(where: { $0.pid == listener && $0.parent == getpid() }) {
                    now = descendants(of: listener, in: table).union([listener])
                }
                if let root {
                    now.formUnion(table.filter { $0.arguments.contains(root) && $0.pid != getpid() }.map(\.pid))
                }
                let new = now.subtracting(found)
                if new.isEmpty { break }
                for pid in new { _ = kill(pid, SIGSTOP) }
                found.formUnion(new)
            }
            try terminate(found)
        }

        /// SIGTERM, and SIGKILL for what is still there after a limit. Returns when all of them are gone.
        private static func terminate(_ processes: Set<pid_t>) throws {
            var left = processes
            for signal in [SIGTERM, SIGKILL] {
                for pid in left {
                    _ = kill(pid, signal)
                    _ = kill(pid, SIGCONT)
                }
                let deadline = ContinuousClock.now + .seconds(10)
                while !left.isEmpty, ContinuousClock.now < deadline {
                    left.formIntersection(try processTable().map(\.pid))
                    if !left.isEmpty { waitOnThisThread(until: .now + .milliseconds(20)) }
                }
                if left.isEmpty { return }
            }
            throw Failure(description: "Processes \(left.sorted()) did not end")
        }

        // MARK: Processes

        private struct Entry {
            let pid: pid_t
            let parent: pid_t
            let arguments: String
        }

        private static func processTable() throws -> [Entry] {
            try output(of: "/bin/ps", ["-axww", "-o", "pid=,ppid=,args="], environment: [:])
                .split(separator: "\n").compactMap { line in
                    let fields = line.split(separator: " ", maxSplits: 2)
                    guard fields.count == 3, let pid = pid_t(fields[0]), let parent = pid_t(fields[1]) else {
                        return nil
                    }
                    // `sshd` pads a title that it has set with spaces.
                    let arguments = fields[2].trimmingCharacters(in: .whitespaces)
                    return Entry(pid: pid, parent: parent, arguments: arguments)
                }
        }

        private static func descendants(of ancestor: pid_t, in table: [Entry]) -> Set<pid_t> {
            let children = Dictionary(grouping: table, by: \.parent)
            var found: Set<pid_t> = []
            var next = [ancestor]
            while let parent = next.popLast() {
                for child in children[parent] ?? [] where found.insert(child.pid).inserted {
                    next.append(child.pid)
                }
            }
            return found
        }

        private static func output(
            of program: String, _ arguments: [String], environment: [String: String]
        ) throws -> String {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(filePath: program)
            process.arguments = arguments
            process.environment = environment.merging(["LC_ALL": "C"]) { _, new in new }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            let ended = try startAndWatch(process)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            ended.wait()
            guard process.terminationStatus == 0 else {
                throw Failure(description: "\(program) ended with status \(process.terminationStatus)")
            }
            return String(decoding: data, as: UTF8.self)
        }
    }

    extension Result where Failure == any Error {
        fileprivate init(_ body: () async throws -> Success) async {
            do {
                self = .success(try await body())
            } catch {
                self = .failure(error)
            }
        }
    }
#endif
