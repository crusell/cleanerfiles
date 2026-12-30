#if os(macOS)
    import Foundation
    import TestSupport
    import Testing

    @Suite(
        .tags(.unit, .vfs), .timeLimit(.minutes(5)),
        .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd")))
    struct Unit_VFS_LoopbackSSHServer {
        private struct BodyFailure: Error {}

        @Test func sftpLogsInAndSessionsStartInTheTree() async throws {
            try await LoopbackSSHServer.run { server in
                try Data("seed".utf8).write(to: URL(filePath: "\(server.tree)/seed.txt"))
                let output = try await Self.batch(server, "pwd\nls\n")
                #expect(output.contains("Remote working directory: \(server.tree)\n"), "\(output)")
                #expect(output.contains("seed.txt"), "\(output)")

                let known = try await Self.run(
                    "/usr/bin/ssh-keygen", ["-l", "-f", "\(server.root)/client_known_hosts"], home: server.root)
                #expect(known.output.contains(server.hostKeyFingerprint), "\(known.output)")

                for key in [server.keyPath, server.plainKeyPath] {
                    let attributes = try FileManager.default.attributesOfItem(atPath: key)
                    #expect(attributes[.posixPermissions] as? Int == 0o600)
                }
                let root = try FileManager.default.attributesOfItem(atPath: server.root)
                #expect(root[.posixPermissions] as? Int == 0o700)
                // The passphrase opens the first key, and nothing else does.
                let opened = try await Self.run(
                    "/usr/bin/ssh-keygen", ["-y", "-P", server.passphrase, "-f", server.keyPath], home: server.root)
                #expect(opened.status == 0)
                let refused = try await Self.run(
                    "/usr/bin/ssh-keygen", ["-y", "-P", "", "-f", server.keyPath], home: server.root)
                #expect(refused.status != 0)
            }
        }

        @Test func delayIsAddedToEveryRoundTrip() async throws {
            try await LoopbackSSHServer.run(delay: .milliseconds(100)) { server in
                let start = ContinuousClock.now
                _ = try await Self.batch(server, "ls\n")
                // Only a lower bound: a loaded machine can take any time.
                #expect(ContinuousClock.now - start >= .milliseconds(300))
            }
        }

        @Test func endingTheSFTPSessionsLeavesTheListener() async throws {
            try await LoopbackSSHServer.run { server in
                let session = try Session(server, configuration: Self.configuration(for: server))
                defer { session.kill() }
                try await session.send("pwd\n", until: "Remote working directory:")

                try await server.endSFTPSessions()

                // `sftp` notices at its next command that needs the server, and ends because it is in batch mode.
                session.write("ls\n")
                try await waitUntil { !session.isRunning }
                #expect(session.status != 0)
                _ = try await Self.batch(server, "pwd\n")
            }
        }

        @Test func nothingIsLeftAfterRun() async throws {
            let left = try await Self.leftovers { _ in }
            try await Self.expectGone(left)
        }

        @Test func nothingIsLeftAfterABodyThatThrows() async throws {
            let left = try await Self.leftovers { _ in throw BodyFailure() }
            try await Self.expectGone(left)
        }

        @Test func nothingIsLeftAfterACancelledBody() async throws {
            let (ready, continuation) = AsyncStream.makeStream(of: Void.self)
            let task = Task {
                try await Self.leftovers { _ in
                    continuation.yield()
                    try await Task.sleep(for: .seconds(600))
                }
            }
            for await _ in ready { break }
            task.cancel()
            try await Self.expectGone(try await task.value)
        }

        // MARK: Helpers

        private struct Leftovers {
            var root: String
            var processes: Set<pid_t>
        }

        /// Runs a server with an open sftp session, then `body`, and returns what was there while it ran.
        private static func leftovers(
            _ body: @escaping @Sendable (LoopbackSSHServer) async throws -> Void
        ) async throws -> Leftovers {
            let (seen, continuation) = AsyncStream.makeStream(of: Leftovers.self)
            do {
                try await LoopbackSSHServer.run { server in
                    let session = try Session(server, configuration: configuration(for: server))
                    try await session.send("pwd\n", until: "Remote working directory:")
                    let processes = try await server.processes()
                    // The listener and at least the session processes.
                    #expect(processes.count >= 3, "\(processes)")
                    continuation.yield(Leftovers(root: server.root, processes: processes))
                    try await body(server)
                }
            } catch is BodyFailure {
            } catch is CancellationError {
            }
            continuation.finish()
            return try #require(await seen.first { _ in true })
        }

        private static func expectGone(_ left: Leftovers) async throws {
            let listed = try await run("/bin/ps", ["-axww", "-o", "pid=,args="], home: "/")
            let lines = listed.output.split(separator: "\n")
            let alive = Set(lines.compactMap { pid_t($0.split(separator: " ").first ?? "") })
            #expect(left.processes.isDisjoint(with: alive))
            #expect(lines.filter { $0.contains(left.root) } == [])
            #expect(!FileManager.default.fileExists(atPath: left.root))
        }

        private static func configuration(for server: LoopbackSSHServer) throws -> String {
            let path = "\(server.root)/client_config"
            try """
            Host *
              IdentityFile \(server.plainKeyPath)
              IdentitiesOnly yes
              IdentityAgent none
              UserKnownHostsFile \(server.root)/client_known_hosts
              GlobalKnownHostsFile /dev/null
              StrictHostKeyChecking accept-new
              BatchMode yes
              ControlMaster no
              ControlPath none

            """.write(toFile: path, atomically: true, encoding: .utf8)
            return path
        }

        private static func arguments(_ server: LoopbackSSHServer, configuration: String) -> [String] {
            ["-F", configuration, "-P", String(server.port), "-b", "-", "\(server.user)@\(server.host)"]
        }

        /// The standard output of `sftp` in batch mode.
        private static func batch(_ server: LoopbackSSHServer, _ commands: String) async throws -> String {
            let result = try await run(
                "/usr/bin/sftp", arguments(server, configuration: configuration(for: server)), input: commands,
                home: server.root)
            #expect(result.status == 0, "\(result.output)")
            return result.output
        }

        private static func run(
            _ program: String, _ arguments: [String], input: String = "", home: String
        ) async throws -> (status: Int32, output: String) {
            let process = Process()
            let (standardInput, standardOutput) = (Pipe(), Pipe())
            process.executableURL = URL(filePath: program)
            process.arguments = arguments
            process.environment = ["HOME": home, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
            process.standardInput = standardInput
            process.standardOutput = standardOutput
            process.standardError = standardOutput
            let ended = try startAndWatch(process)
            defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            try standardInput.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try standardInput.fileHandleForWriting.close()
            let reading = standardOutput.fileHandleForReading
            let pid = process.processIdentifier
            let data = try await withDeadline(.seconds(60)) {
                try await withTaskCancellationHandler {
                    try await onDedicatedThread {
                        let data = reading.readDataToEndOfFile()
                        ended.wait()
                        return data
                    }
                } onCancel: {
                    _ = kill(pid, SIGKILL)
                }
            }
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }

        /// An `sftp` that stays connected and takes its commands one at a time.
        private final class Session: Sendable {
            private let process = Process()
            private let input = Pipe()
            private let output = Pipe()
            private let ended: DispatchSemaphore

            var isRunning: Bool { process.isRunning }
            var status: Int32 { process.terminationStatus }

            /// Does nothing if `sftp` has ended already.
            func write(_ command: String) {
                try? input.fileHandleForWriting.write(contentsOf: Data(command.utf8))
            }

            init(_ server: LoopbackSSHServer, configuration: String) throws {
                process.executableURL = URL(filePath: "/usr/bin/sftp")
                process.arguments = Unit_VFS_LoopbackSSHServer.arguments(server, configuration: configuration)
                process.environment = ["HOME": server.root, "PATH": "/usr/bin:/bin", "LC_ALL": "C"]
                process.standardInput = input
                process.standardOutput = output
                process.standardError = output
                // A write after the end of `sftp` must fail instead of ending the test process with SIGPIPE.
                _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                ended = try startAndWatch(process)
            }

            func send(_ command: String, until answer: String) async throws {
                write(command)
                let reading = output.fileHandleForReading
                let pid = process.processIdentifier
                try await withDeadline(.seconds(60)) {
                    try await withTaskCancellationHandler {
                        try await onDedicatedThread {
                            var text = ""
                            while !text.contains(answer) {
                                let data = reading.availableData
                                guard !data.isEmpty else { throw BodyFailure() }
                                text += String(decoding: data, as: UTF8.self)
                            }
                        }
                    } onCancel: {
                        _ = Foundation.kill(pid, SIGKILL)
                    }
                }
            }

            func kill() {
                if process.isRunning { _ = Foundation.kill(process.processIdentifier, SIGKILL) }
                ended.wait()
                ended.signal()
            }
        }
    }
#endif
