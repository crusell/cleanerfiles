#if DEBUG
    import Diagnostics
    import EngineClient
    import EngineProtocol
    import Foundation
    import Synchronization
    import VFS

    /// The scenario `serve`: carries out the commands of a test on `RemoteFileSystem`, so that the conformance checks
    /// can run in the test process. It decides nothing itself.
    final class Server: Sendable {
        private let client: EngineClient
        private let relay: Relay
        private let running = Mutex<[RequestID: Task<Void, Never>]>([:])

        init(_ client: EngineClient, relay: Relay) {
            self.client = client
            self.relay = relay
        }

        /// Returns when standard input ends. Reading blocks, so it has a thread of its own.
        func run() async throws {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(
                        with: Result {
                            // Nobody can answer a question after this.
                            defer { self.relay.end() }
                            while let line = readLine() {
                                self.start(try JSONDecoder().decode(ProbeCommand.self, from: Data(line.utf8)))
                            }
                        })
                }
            }
        }

        private func start(_ command: ProbeCommand) {
            if case .answer(let id, let answer) = command.call { return relay.answer(id, with: answer) }
            // A task that finishes at once waits for this lock before it removes itself.
            running.withLock { running in
                running[command.id] = Task {
                    let reply: Reply
                    do {
                        reply = try await self.reply(to: command)
                    } catch let error as VFSError {
                        reply = .failure(error)
                    } catch {
                        // The proxy throws only VFSError, so this fails the check.
                        reply = .failure(.other(domain: "EngineProbe", code: 0, message: String(describing: error)))
                    }
                    self.running.withLock { $0[command.id] = nil }
                    // Fails only when the test has gone, and then the input ends too.
                    try? Reporter.line(ProbeAnswer(id: command.id, content: .reply(reply)))
                }
            }
        }

        private func reply(to command: ProbeCommand) async throws -> Reply {
            switch command.call {
            case .connect(let spec):
                return try await client.send(.connect(spec, certificatePin: nil))
            case .list(let location):
                for try await batch in proxy(location.fileSystem).list(location.path) {
                    try Reporter.line(ProbeAnswer(id: command.id, content: .batch(batch)))
                }
                return .done
            case .stat(let location, let followSymlinks):
                return .entry(try await proxy(location.fileSystem).stat(location.path, followSymlinks: followSymlinks))
            case .capabilities(let location):
                return .capabilities(try await proxy(location.fileSystem).capabilities(at: location.path))
            case .makeName(let fileSystem, let text):
                return .name(try await proxy(fileSystem).makeName(text))
            case .openRead(let location):
                await (try proxy(location.fileSystem).openRead(location.path, offset: 0)).close()
                return .done
            case .openWrite(let location):
                // With a size, which legacy SCP needs.
                let options = WriteOptions(mode: .create, expectedSize: 0)
                await (try proxy(location.fileSystem).openWrite(location.path, options: options)).abort()
                return .done
            case .cancel(let id):
                running.withLock { $0[id] }?.cancel()
                return .done
            case .disconnect(let connection):
                return try await client.send(.disconnect(connection))
            case .answer:
                return .done  // `start` has handled it
            }
        }

        private func proxy(_ id: FileSystemID) -> RemoteFileSystem {
            RemoteFileSystem(id: id, client: client)
        }
    }

    /// Gives the questions of the engine to the test, and waits for its answers.
    final class Relay: EngineRequestHandler {
        private struct State {
            var waiting: [RequestID: CheckedContinuation<ProbeUserAnswer?, Never>] = [:]
            var hasEnded = false
        }

        private let state = Mutex(State())

        func needCredential(_ request: CredentialRequest) async -> CredentialReply {
            guard case .secret(let bytes) = await ask(.needCredential(request)) else { return .cancelled }
            return .secret(Secret(bytes: bytes))
        }

        func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision {
            guard case .hostKey(let decision) = await ask(.confirmHostKey(request)) else { return .cancel }
            return decision
        }

        func confirmCertificate(_ request: CertificateRequest) async -> CertificateDecision {
            guard case .certificate(let decision) = await ask(.confirmCertificate(request)) else { return .cancel }
            return decision
        }

        /// An answer to a question that nobody waits for any more is dropped.
        func answer(_ id: RequestID, with answer: ProbeUserAnswer?) {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(returning: answer)
        }

        /// The test is over: every question gets no answer.
        func end() {
            let waiting = state.withLock { state in
                state.hasEnded = true
                defer { state.waiting = [:] }
                return state.waiting
            }
            for continuation in waiting.values { continuation.resume(returning: nil) }
        }

        /// nil when the question is void or the test is over.
        private func ask(_ question: EngineRequest) async -> ProbeUserAnswer? {
            let id = RequestID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let isVoid = state.withLock { state in
                        // Read inside the lock: a cancellation that comes later finds the continuation.
                        if state.hasEnded || Task.isCancelled { return true }
                        state.waiting[id] = continuation
                        return false
                    }
                    guard !isVoid else { return continuation.resume(returning: nil) }
                    do {
                        try Reporter.line(ProbeAnswer(id: id, content: .question(question)))
                    } catch {
                        answer(id, with: nil)  // the test has gone
                    }
                }
            } onCancel: {
                answer(id, with: nil)
            }
        }
    }
#endif
