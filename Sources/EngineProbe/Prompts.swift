#if DEBUG
    import Diagnostics
    import EngineClient
    import EngineProtocol
    import Foundation
    import Synchronization
    import VFS

    /// The scenario `prompts`: the engine asks while it connects the debug connection.
    enum Prompts {
        static func run(_ hello: Hello) async throws {
            try await answered(hello)
            try await late(hello)
            try await dropped(hello)
        }

        /// `connect` is outstanding all the time, and each answer waits for one more request.
        private static func answered(_ hello: Hello) async throws {
            let handler = Handler()
            let client = EngineClient(hello: hello, handler: handler)
            defer { client.close() }
            handler.beforeAnswer = { _ = try? await Scenarios.engine(of: client) }
            defer { handler.beforeAnswer = {} }
            let spec = DebugConnection.spec(.init(fileCount: 1, prompts: [.credential, .hostKey, .certificate]))
            _ = try await client.send(.connect(spec, certificatePin: nil))
            let file = try VFSPath.root.appending(DebugConnection.fileName(0))
            let entry = try await RemoteFileSystem(id: .connection(spec.id), client: client)
                .stat(file, followSymlinks: false)
            try Reporter.line("connected", ["name": entry.name.display])
        }

        private static func late(_ hello: Hello) async throws {
            let handler = Handler()
            handler.beforeAnswer = { await handler.untilCancelled() }
            defer { handler.beforeAnswer = {} }
            let client = EngineClient(hello: hello, handler: handler)
            defer { client.close() }
            let spec = DebugConnection.spec(.init(prompts: [.credential], promptTimeoutMilliseconds: 500))
            try await connectInVain(spec, client, handler, "late")
        }

        private static func dropped(_ hello: Hello) async throws {
            let handler = Handler()
            let client = EngineClient(hello: hello, handler: handler)
            defer { client.close() }
            let spec = DebugConnection.spec(.init(prompts: [.hostKey]))
            handler.beforeAnswer = {
                _ = try? await client.send(.disconnect(spec.id))
                await handler.untilCancelled()
            }
            defer { handler.beforeAnswer = {} }
            try await connectInVain(spec, client, handler, "dropped")
        }

        /// Reports the error when `requestCancelled` has arrived and the handler has ended too.
        private static func connectInVain(
            _ spec: ConnectionSpec, _ client: EngineClient, _ handler: Handler, _ kind: String
        ) async throws {
            do {
                _ = try await client.send(.connect(spec, certificatePin: nil))
                throw ProbeFailure(description: "\(kind): connected")
            } catch let error as VFSError {
                for await case .event(.requestCancelled) in client.updates { break }
                let wasCancelled = await handler.ends.first { _ in true }
                let isAuthentication = if case .authenticationFailed = error { true } else { false }
                try Reporter.line(
                    kind,
                    [
                        "name": isAuthentication ? "authenticationFailed" : "\(error)",
                        "message": wasCancelled == true ? "handler cancelled" : "handler not cancelled",
                    ])
            }
        }
    }

    /// Gives the answers that open the debug connection.
    private final class Handler: EngineRequestHandler {
        private let action = Mutex<@Sendable () async -> Void>({})

        var beforeAnswer: @Sendable () async -> Void {
            get { action.withLock { $0 } }
            set { action.withLock { $0 = newValue } }
        }

        /// One value for each `untilCancelled`: whether it was cancelled.
        let (ends, sink) = AsyncStream.makeStream(of: Bool.self)

        func untilCancelled() async {
            try? await Task.sleep(for: .seconds(30))
            sink.yield(Task.isCancelled)
        }

        func needCredential(_ request: CredentialRequest) async -> CredentialReply {
            await asked("needCredential")
            return .secret(Secret(bytes: DebugConnection.password.utf8))
        }

        func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision {
            await asked("confirmHostKey")
            return .trust
        }

        func confirmCertificate(_ request: CertificateRequest) async -> CertificateDecision {
            await asked("confirmCertificate")
            return .accept
        }

        private func asked(_ name: String) async {
            try? Reporter.line("asked", ["name": name])
            await beforeAnswer()
        }
    }
#endif
