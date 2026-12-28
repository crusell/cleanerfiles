#if DEBUG
    import EngineClient
    import EngineProtocol
    import Foundation
    import VFS
    import XPC

    private struct ProbeFailure: Error, CustomStringConvertible {
        let description: String
    }

    enum Scenarios {
        static func run(_ arguments: Arguments) async throws {
            let hello = Hello(
                sshAuthSock: ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"],
                supportDirectory: arguments.support, cacheDirectory: arguments.cache, settings: EngineSettings())
            switch arguments.scenario {
            case .hello:
                try await session(hello, cancels: 1)
            case .uncheckedHello:
                try await uncheckedHello(hello)
            case .sessions(let count, let hold):
                // The first connection is only released, the second is cancelled twice and each other one once.
                for index in 0..<count {
                    try await session(hello, cancels: index == 0 ? 0 : index == 1 ? 2 : 1)
                }
                try Reporter.line("closed", ["time": Date().timeIntervalSince1970])
                try await Task.sleep(for: .seconds(hold))
            case .list(let files):
                let spec = DebugConnection.spec(fileCount: files)
                let root = Location(fileSystem: .connection(spec.id), path: .root)
                let first = try VFSPath.root.appending(DebugConnection.fileName(0))
                try await browse(
                    hello, connecting: spec, directory: root,
                    stat: Location(fileSystem: root.fileSystem, path: first))
            case .local(let path):
                let absolute = URL(filePath: path).standardizedFileURL.path(percentEncoded: false)
                let components = absolute.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
                let directory = Location(fileSystem: .local, path: try VFSPath(components: components))
                try await browse(hello, connecting: nil, directory: directory, stat: directory)
            }
        }

        /// Opens a connection, says hello and releases the connection when it returns.
        private static func session(_ hello: Hello, cancels: Int) async throws {
            let start = ContinuousClock.now
            let connection = try EngineConnection()
            try report(try await connection.hello(hello), since: start)
            for _ in 0..<cancels { connection.cancel() }
        }

        /// Not through `EngineClient`, which has no way to drop its peer requirement. With a session that has none,
        /// a refusal can only come from the engine.
        private static func uncheckedHello(_ hello: Hello) async throws {
            let start = ContinuousClock.now
            let session = try XPCSession(xpcService: engineServiceName)
            defer { session.cancel(reason: "done") }
            let message = Message(RequestMessage(id: RequestID(), request: .hello(hello)))
            let reply: Reply = try await withCheckedThrowingContinuation { continuation in
                do {
                    try session.send(message) { (result: Result<Message<Reply>, any Error>) in
                        continuation.resume(with: result.map(\.body))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            guard case .hello(let helloReply) = reply else { throw ProbeFailure(description: "\(reply)") }
            try report(helloReply, since: start)
        }

        private static func report(_ reply: HelloReply, since start: ContinuousClock.Instant) throws {
            let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
            try Reporter.line("hello", ["processID": Int(reply.processID), "milliseconds": milliseconds])
        }

        /// Asks for the capabilities and one entry, then lists `directory`.
        private static func browse(
            _ hello: Hello, connecting spec: ConnectionSpec?, directory: Location, stat target: Location
        ) async throws {
            let (events, sink) = AsyncStream.makeStream(of: EngineEvent.self)
            let connection = try EngineConnection(
                onEvent: { sink.yield($0) }, onInterruption: { sink.finish() })
            // Also keeps the connection until the last batch is here, after the last request.
            defer { connection.cancel() }
            _ = try await connection.hello(hello)

            if let spec {
                let reply = try await send(.connect(spec, certificatePin: nil), on: connection)
                guard case .done = reply else { throw ProbeFailure(description: "connect: \(reply)") }
            }

            let capabilities = try await send(.capabilities(directory), on: connection)
            guard case .capabilities = capabilities else {
                throw ProbeFailure(description: "capabilities: \(capabilities)")
            }

            let stat = try await send(.stat(target, followSymlinks: false), on: connection)
            guard case .entry(let entry) = stat else { throw ProbeFailure(description: "stat: \(stat)") }
            try Reporter.line("stat", ["name": entry.name.display])

            let id = RequestID()
            let list = try await send(.list(directory, cursor: nil), id: id, on: connection)
            guard case .list(let batchCount) = list else { throw ProbeFailure(description: "list: \(list)") }
            // The reply can overtake the last batches.
            var received = 0
            if batchCount > 0 {
                for await case .listingBatch(let batch) in events where batch.requestID == id {
                    try Reporter.line(
                        "batch", ["entries": batch.entries.count, "first": batch.entries.first?.name.display ?? ""])
                    received += 1
                    if received == batchCount { break }
                }
            }
            guard received == batchCount else {
                throw ProbeFailure(description: "The engine went away after \(received) of \(batchCount) batches.")
            }
            try Reporter.line("list", ["batchCount": batchCount])
        }

        /// A `.failure` reply is thrown.
        private static func send(
            _ request: Request, id: RequestID = RequestID(), on connection: EngineConnection
        ) async throws -> Reply {
            let reply = try await connection.send(request, id: id)
            if case .failure(let error) = reply { throw error }
            return reply
        }
    }
#endif
