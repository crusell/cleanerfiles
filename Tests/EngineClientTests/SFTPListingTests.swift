#if DEBUG
    import EngineProtocol
    import Foundation
    import Synchronization
    import TestSupport
    import Testing
    import VFS

    /// SFTP through the engine of the debug bundle, against an `sshd` of this test (docs/testing.md section 12).
    @Suite(.needsDebugBundle, .timeLimit(.minutes(5)))
    struct XPC_Engine_SFTPListing {
        /// What was asked. Never the passphrase.
        private struct Asked: Sendable {
            var hostKeys: [HostKeyRequest] = []
            var credentials: [CredentialRequest] = []
            var certificates = 0
        }

        /// The seed tree: the paths below the root, with the kind and, for a file, the size.
        private static let seed: [String: Item] = [
            "empty.bin": Item(.file, size: 0),
            "hundred.bin": Item(.file, size: 100),
            ".hidden": Item(.file, size: 3),
            "with a space.txt": Item(.file, size: 5),
            "räksmörgås.txt": Item(.file, size: 7),
            "folder": Item(.directory),
            "folder/inner.bin": Item(.file, size: 4_096),
            "nothing": Item(.directory),
            "link": Item(.symlink),
        ]
        private static let linkTarget = "hundred.bin"

        private struct Item: Equatable, Sendable {
            var kind: Entry.Kind
            var size: UInt64?

            init(_ kind: Entry.Kind, size: UInt64? = nil) {
                self.kind = kind
                self.size = size
            }
        }

        @Test func theSeedTreeIsListed() async throws {
            let bundle = try #require(DebugBundle.url)
            try await LoopbackSSHServer.run { server in
                try Self.plant(in: server.tree)
                try await Self.check(server, bundle: bundle)
            }
        }

        private static func check(_ server: LoopbackSSHServer, bundle: URL) async throws {
            let asked = Mutex(Asked())
            let support = Mutex<URL?>(nil)
            let fingerprint = server.hostKeyFingerprint
            let passphrase = Data(server.passphrase.utf8)
            let answering: ProbeSession.Answering = { question in
                switch question {
                case .needCredential(let request):
                    asked.withLock { $0.credentials.append(request) }
                    return request.kind == .keyPassphrase ? .secret(passphrase) : .noSecret
                case .confirmHostKey(let request):
                    asked.withLock { $0.hostKeys.append(request) }
                    return .hostKey(request.fingerprint == fingerprint ? .trust : .cancel)
                case .confirmCertificate:
                    asked.withLock { $0.certificates += 1 }
                    return .certificate(.cancel)
                }
            }

            // The home of `ssh` for a debug engine. Without it the engine would read ~/.ssh/known_hosts.
            let preparing: @Sendable (URL) throws -> Void = { folder in
                try FileManager.default.createDirectory(
                    at: folder.appending(path: "debug-home/.ssh"), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                support.withLock { $0 = folder }
            }

            try await ProbeSession.run(
                in: bundle, deadline: .seconds(200),
                answering: answering,
                preparing: preparing
            ) { session in
                // Needs no connection. Its answer says that the probe runs, so the folder has been prepared.
                _ = try await session.send(.capabilities(Location(fileSystem: .local, path: .root)))
                let folder = try #require(support.withLock { $0 })
                try #require(FileManager.default.fileExists(atPath: folder.appending(path: "debug-home/.ssh").path))

                let spec = spec(of: server)
                _ = try await session.send(.connect(spec))
                let fileSystem = ProbeFileSystem(id: .connection(spec.id), session: session)
                let root = try path(server.tree)

                #expect(try await listing(of: root, in: fileSystem) == seed)
                let link = try await fileSystem.stat(root.appending("link"), followSymlinks: false)
                #expect(link.kind == .symlink)
                #expect(link.symlinkTarget == linkTarget)
                #expect(try await fileSystem.capabilities(at: root).maxConcurrentOperations == 8)

                try expectKnown(server, in: folder)
                _ = try await session.send(.disconnect(spec.id))
                try await expectNoSSH(of: server)
            }

            let questions = asked.withLock { $0 }
            #expect(questions.hostKeys.count == 1)
            #expect(questions.hostKeys.first?.fingerprint == fingerprint)
            #expect(questions.hostKeys.first?.state == .unknown)
            #expect(!questions.credentials.isEmpty)
            #expect(questions.credentials.allSatisfy { $0.kind == .keyPassphrase })
            #expect(questions.certificates == 0)
            try await expectNoSSH(of: server)
        }

        private static func plant(in tree: String) throws {
            let manager = FileManager.default
            // By name, so that a folder comes before what is in it.
            for (name, item) in seed.sorted(by: { $0.key < $1.key }) {
                let path = "\(tree)/\(name)"
                switch item.kind {
                case .directory:
                    try manager.createDirectory(atPath: path, withIntermediateDirectories: false)
                case .file:
                    let contents = Data(repeating: 0x61, count: Int(item.size ?? 0))
                    try #require(manager.createFile(atPath: path, contents: contents))
                case .symlink:
                    try manager.createSymbolicLink(atPath: path, withDestinationPath: linkTarget)
                case .other:
                    Issue.record("The seed has no such item")
                }
            }
        }

        private static func spec(of server: LoopbackSSHServer) -> ConnectionSpec {
            var options = SFTPOptions()
            options.ssh.authentication = .key
            options.ssh.privateKeyPath = server.keyPath
            options.ssh.useUserConfig = false
            var spec = ConnectionSpec(protocol: .sftp, host: server.host)
            spec.port = server.port
            spec.user = server.user
            spec.options = .sftp(options)
            return spec
        }

        private static func path(_ absolute: String) throws -> VFSPath {
            try VFSPath(components: absolute.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
        }

        /// Everything below `root`, keyed as `seed`. Links are not followed.
        private static func listing(of root: VFSPath, in fileSystem: ProbeFileSystem) async throws -> [String: Item] {
            var found: [String: Item] = [:]
            var folders = [(path: root, prefix: "")]
            while let folder = folders.popLast() {
                for try await batch in fileSystem.list(folder.path) {
                    for entry in batch {
                        let name = folder.prefix + String(decoding: entry.name.raw, as: UTF8.self)
                        #expect(found[name] == nil, "listed twice")
                        found[name] = Item(entry.kind, size: entry.kind == .file ? entry.size : nil)
                        if entry.kind == .directory {
                            folders.append((try folder.path.appending(entry.name), name + "/"))
                        }
                    }
                }
            }
            return found
        }

        /// The key that was trusted is in the known_hosts file of the engine.
        private static func expectKnown(_ server: LoopbackSSHServer, in support: URL) throws {
            let known = try String(contentsOf: support.appending(path: "known_hosts"), encoding: .utf8)
            let publicKey = try String(contentsOfFile: "\(server.root)/host_key.pub", encoding: .utf8)
            let blob = try #require(publicKey.split(whereSeparator: \.isWhitespace).dropFirst().first)
            #expect(known.contains(blob))
        }

        /// Every `ssh` of the test has the path of the key in its arguments, and every connection to the server has a
        /// process below the listener.
        private static func expectNoSSH(of server: LoopbackSSHServer) async throws {
            let end = ContinuousClock.now + .seconds(60)
            while true {
                let clients = try await runningProcesses(under: server.keyPath)
                let connections = try await server.processes().count - 1
                if clients.isEmpty, connections == 0 { return }
                guard .now < end else {
                    Issue.record("\(clients.count) ssh processes and \(connections) server processes are left")
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }
#endif
