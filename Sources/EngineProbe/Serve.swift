#if DEBUG
    import EngineClient
    import EngineProtocol
    import Foundation
    import Synchronization
    import VFS

    /// The scenario `serve`: carries out the commands of a test on `RemoteFileSystem`, so that the conformance checks
    /// can run in the test process. It decides nothing itself.
    final class Server: Sendable {
        private let client: EngineClient
        private let running = Mutex<[RequestID: Task<Void, Never>]>([:])

        init(_ client: EngineClient) {
            self.client = client
        }

        /// Returns when standard input ends. Reading blocks, so it has a thread of its own.
        func run() async throws {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(
                        with: Result {
                            while let line = readLine() {
                                self.start(try JSONDecoder().decode(ProbeCommand.self, from: Data(line.utf8)))
                            }
                        })
                }
            }
        }

        private func start(_ command: ProbeCommand) {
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
                await (try proxy(location.fileSystem).openWrite(location.path, options: WriteOptions(mode: .create)))
                    .abort()
                return .done
            case .cancel(let id):
                running.withLock { $0[id] }?.cancel()
                return .done
            }
        }

        private func proxy(_ id: FileSystemID) -> RemoteFileSystem {
            RemoteFileSystem(id: id, client: client)
        }
    }
#endif
