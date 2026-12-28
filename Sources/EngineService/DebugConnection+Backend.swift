#if DEBUG
    import EngineProtocol
    import Foundation
    import InMemoryFS
    import VFS

    extension BackendRegistry {
        /// False when `spec` is an ordinary connection.
        func connectDebugConnection(_ spec: ConnectionSpec, prompts: PromptBroker) async throws -> Bool {
            guard let setup = DebugConnection.setup(of: spec) else { return false }
            try await ask(setup, for: spec, prompts)
            var capabilities = Capabilities.inMemoryDefault
            capabilities.readOnly = setup.isReadOnly
            // The engine forwards the batches of a backend as they are, so this is the size the app sees.
            let fileSystem = InMemoryFileSystem(
                id: .connection(spec.id), capabilities: capabilities, listBatchSize: 1_000)
            let writable = fileSystem.view(capabilities: .inMemoryDefault)
            for index in 0..<setup.fileCount {
                let path = try VFSPath.root.appending(DebugConnection.fileName(index))
                try await writable.openWrite(path, options: WriteOptions(mode: .create)).finish()
            }
            try await add(setup.tree, to: .root, of: writable)
            try Task.checkCancellation()
            register(DebugFileSystem(fileSystem, batchDelay: .milliseconds(setup.batchDelayMilliseconds)))
            return true
        }

        /// Asks what a real backend would ask, and accepts only the answers in `DebugConnection`.
        private func ask(
            _ setup: DebugConnection.Setup, for spec: ConnectionSpec, _ prompts: PromptBroker
        ) async throws {
            let timeout =
                setup.promptTimeoutMilliseconds.map { Duration.milliseconds($0) } ?? PromptBroker.defaultTimeout
            for prompt in setup.prompts {
                switch prompt {
                case .credential:
                    let request = CredentialRequest(
                        kind: .password, fileSystem: .connection(spec.id), prompt: "Password:")
                    let secret = try await prompts.needCredential(request, timeout: timeout)
                    guard secret.withUnsafeBytes({ $0.elementsEqual(DebugConnection.password.utf8) }) else {
                        throw VFSError.authenticationFailed(reason: "The password is wrong.")
                    }
                case .hostKey:
                    let request = HostKeyRequest(
                        connection: spec.id, host: spec.host, port: 22, keyType: "ssh-ed25519",
                        fingerprint: "SHA256:debug",
                        state: .unknown)
                    guard try await prompts.confirmHostKey(request, timeout: timeout) == .trust else {
                        throw VFSError.hostKeyRejected
                    }
                case .certificate:
                    let request = CertificateRequest(
                        connection: spec.id, host: spec.host, port: 443, chain: [], problem: .untrustedIssuer)
                    guard try await prompts.confirmCertificate(request, timeout: timeout) == .accept else {
                        throw VFSError.certificateRejected(reason: "The certificate was not accepted.")
                    }
                }
            }
        }

        private func add(
            _ nodes: [DebugConnection.Node], to directory: VFSPath, of fileSystem: InMemoryFileSystem
        ) async throws {
            for node in nodes {
                switch node {
                case .file(let name, let size):
                    let path = try directory.appending(name)
                    let sink = try await fileSystem.openWrite(path, options: WriteOptions(mode: .create))
                    try await sink.write(Data(count: size))
                    try await sink.finish()
                case .directory(let name, let children):
                    let path = try directory.appending(name)
                    try await fileSystem.createDirectory(path)
                    try await add(children, to: path, of: fileSystem)
                case .symlink(let name, let target):
                    try await fileSystem.createSymlink(at: directory.appending(name), target: target)
                case .deniedDirectory(let name):
                    let path = try directory.appending(name)
                    try await fileSystem.createDirectory(path)
                    await fileSystem.deny(path)
                }
            }
        }
    }
#endif
