#if DEBUG
    import EngineProtocol
    import Foundation
    import Synchronization
    import TestSupport
    import Testing
    import VFS

    /// A running `EngineProbe serve`: the test sends it commands and gets the answers by id.
    final class ProbeSession: Sendable {
        struct Ended: Error {
            let status: Int32
        }

        struct UnreadableLine: Error {
            let line: String
        }

        private enum Waiter {
            case reply(TestSupport.Waiter<Result<Reply, any Error>>)
            case listing(AsyncThrowingStream<[Entry], any Error>.Continuation)

            func fail(_ error: any Error) {
                switch self {
                case .reply(let waiter): waiter.resume(returning: .failure(error))
                case .listing(let continuation): continuation.finish(throwing: error)
                }
            }
        }

        private struct State {
            var waiters: [RequestID: Waiter] = [:]
            var end: (any Error)?  // why the probe no longer answers
            var answers: [RequestID: Task<Void, Never>] = [:]  // to questions, as long as they are worked on
        }

        /// The answer to a question of the engine. A secret in it crosses a pipe in clear text, so only secrets that a
        /// test has generated.
        typealias Answering = @Sendable (EngineRequest) async -> ProbeUserAnswer

        /// What the app does while it has no sheets (`PromptCoordinator`).
        static let refusing: Answering = { question in
            switch question {
            case .needCredential: .noSecret
            case .confirmHostKey: .hostKey(.cancel)
            case .confirmCertificate: .certificate(.cancel)
            }
        }

        private let state = Mutex(State())
        private let answering: Answering
        private let input: FileHandle
        /// Keeps the commands in order, and keeps a blocking write away from the concurrency pool.
        private let writer = DispatchQueue(label: "ProbeSession")

        private init(input: FileHandle, answering: @escaping Answering) {
            self.input = input
            self.answering = answering
            // Writing to a probe that has quit must not end the test process.
            _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        /// The probe has quit when this returns or throws. After `deadline` it is stopped, and what waits for it fails.
        /// `preparing` gets the support folder of the probe before it starts.
        static func run(
            in bundle: URL, deadline: Duration = .seconds(100), answering: @escaping Answering = refusing,
            preparing: @escaping @Sendable (URL) throws -> Void = { _ in },
            _ body: (ProbeSession) async throws -> Void
        ) async throws {
            let pipe = Pipe()
            let session = ProbeSession(input: pipe.fileHandleForWriting, answering: answering)
            let probe = Task {
                do {
                    let status = try await onDedicatedThread {
                        try ProbeProcess.run(
                            ["serve"], in: bundle, until: .now + deadline, input: pipe, preparing: preparing,
                            onLine: session.receive
                        ).status
                    }
                    session.end(Ended(status: status))
                    return status
                } catch {
                    session.end(error)
                    throw error
                }
            }
            do {
                try await body(session)
            } catch {
                session.close()
                _ = await probe.result
                throw error
            }
            session.close()
            #expect(try await probe.value == 0, "133 means that releasing or cancelling a session trapped")
        }

        /// A `.failure` reply is thrown as its `VFSError`.
        func send(_ call: ProbeCommand.Call) async throws -> Reply {
            try await cancellableWait(cancelled: .failure(CancellationError())) {
                start(call, id: RequestID(), .reply($0))
            }.get()
        }

        func list(_ directory: Location) -> AsyncThrowingStream<[Entry], any Error> {
            AsyncThrowingStream { continuation in
                let id = RequestID()
                start(.list(directory), id: id, .listing(continuation))
                // Set after sending, so that `cancel` cannot overtake `list`.
                continuation.onTermination = { reason in
                    if case .cancelled = reason { self.write(ProbeCommand(id: RequestID(), call: .cancel(id))) }
                }
            }
        }

        private func start(_ call: ProbeCommand.Call, id: RequestID, _ waiter: Waiter) {
            let end = state.withLock { state in
                if state.end == nil { state.waiters[id] = waiter }
                return state.end
            }
            if let end { waiter.fail(end) } else { write(ProbeCommand(id: id, call: call)) }
        }

        /// A failure means that the probe has quit, and then `end` fails the calls.
        private func write(_ command: ProbeCommand) {
            writer.async { [input] in
                guard let line = try? JSONEncoder().encode(command) else { return }
                try? input.write(contentsOf: line + [UInt8(ascii: "\n")])
            }
        }

        /// The probe quits when its standard input ends.
        private func close() {
            for answer in state.withLock({ Array($0.answers.values) }) { answer.cancel() }
            writer.async { [input] in try? input.close() }
        }

        private func end(_ error: any Error) {
            let waiters = state.withLock { state in
                state.end = error
                for answer in state.answers.values { answer.cancel() }
                defer { state.waiters = [:] }
                return state.waiters
            }
            for waiter in waiters.values { waiter.fail(error) }
        }

        @Sendable private func receive(_ line: Data) throws {
            guard let answer = try? JSONDecoder().decode(ProbeAnswer.self, from: line) else {
                throw UnreadableLine(line: String(decoding: line, as: UTF8.self))
            }
            // Nobody waits for the answers to `cancel`.
            switch answer.content {
            case .question(let question):
                state.withLock { state in
                    // A task that finishes at once waits for this lock before it removes itself.
                    state.answers[answer.id] = Task {
                        let reply = await self.answering(question)
                        self.write(ProbeCommand(id: RequestID(), call: .answer(answer.id, reply)))
                        self.state.withLock { $0.answers[answer.id] = nil }
                    }
                }
            case .batch(let entries):
                if case .listing(let continuation)? = state.withLock({ $0.waiters[answer.id] }) {
                    continuation.yield(entries)
                }
            case .reply(let reply):
                guard let waiter = state.withLock({ $0.waiters.removeValue(forKey: answer.id) }) else { return }
                switch (waiter, reply) {
                case (_, .failure(let error)): waiter.fail(error)
                case (.reply(let waiter), _): waiter.resume(returning: .success(reply))
                case (.listing(let continuation), .done): continuation.finish()
                case (.listing, _): waiter.fail(VFSError.wrongAnswer(reply))
                }
            }
        }
    }

    /// The `RemoteFileSystem` inside the probe. It is only the wire to it and decides nothing itself, so that a check
    /// on it is a check on the proxy.
    struct ProbeFileSystem: FileSystem {
        let id: FileSystemID
        let session: ProbeSession

        func capabilities(at path: VFSPath) async throws -> Capabilities {
            let reply = try await session.send(.capabilities(location(path)))
            guard case .capabilities(let capabilities) = reply else { throw VFSError.wrongAnswer(reply) }
            return capabilities
        }

        func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
            session.list(location(directory))
        }

        func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
            let reply = try await session.send(.stat(location(path), followSymlinks: followSymlinks))
            guard case .entry(let entry) = reply else { throw VFSError.wrongAnswer(reply) }
            return entry
        }

        func makeName(_ display: String) async throws -> FileName {
            let reply = try await session.send(.makeName(id, display))
            guard case .name(let name) = reply else { throw VFSError.wrongAnswer(reply) }
            return name
        }

        // The proxy must refuse these two. An answer without an error says that it did not, and is wrong too.

        func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
            throw VFSError.wrongAnswer(try await session.send(.openRead(location(path))))
        }

        func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
            throw VFSError.wrongAnswer(try await session.send(.openWrite(location(path))))
        }

        // The probe has no command for these. `Unit_Engine_RemoteFileSystem` covers them.

        func createDirectory(_ path: VFSPath) async throws {
            throw VFSError.unsupported(operation: "createDirectory")
        }

        func remove(_ path: VFSPath) async throws {
            throw VFSError.unsupported(operation: "remove")
        }

        func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
            throw VFSError.unsupported(operation: "rename")
        }

        func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
            throw VFSError.unsupported(operation: "setAttributes")
        }

        private func location(_ path: VFSPath) -> Location {
            Location(fileSystem: id, path: path)
        }
    }

    extension VFSError {
        fileprivate static func wrongAnswer(_ reply: Reply) -> VFSError {
            .protocolViolation(detail: "The probe answered \(reply)")
        }
    }
#endif
