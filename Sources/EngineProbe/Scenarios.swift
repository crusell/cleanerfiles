#if DEBUG
    import AppCore
    import Credentials
    import EngineClient
    import EngineProtocol
    import Foundation
    import VFS
    import XPC

    struct ProbeFailure: Error, CustomStringConvertible {
        let description: String
    }

    enum Scenarios {
        static func run(_ arguments: Arguments) async throws {
            let hello = Hello(
                sshAuthSock: ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"],
                supportDirectory: arguments.support, cacheDirectory: arguments.cache, settings: EngineSettings())
            switch arguments.scenario {
            case .hello:
                try await session(hello, closes: 1)
            case .uncheckedHello:
                try uncheckedHello(hello)
            case .sessions(let count, let hold):
                // The first connection is only released, the second is closed twice and each other one once.
                for index in 0..<count {
                    try await session(hello, closes: index == 0 ? 0 : index == 1 ? 2 : 1)
                }
                try await stay(hold)
            case .list(let files):
                let spec = DebugConnection.spec(fileCount: files)
                let first = try VFSPath.root.appending(DebugConnection.fileName(0))
                try await browse(hello, connecting: spec, directory: .root, stat: first)
            case .local(let path):
                let directory = try location(path).path
                try await browse(hello, connecting: nil, directory: directory, stat: directory)
            case .cancelList:
                try await cancelList(hello)
            case .endListing(let hold):
                try await session(hello, closes: 1)
                try await endListing(hello)
                try await stay(hold)
            case .relaunch(let hold):
                try await Relaunch(hello).run(hold: hold)
            case .prompts:
                try await Prompts.run(hello)
            case .serve:
                let relay = Relay()
                let client = EngineClient(hello: hello, handler: relay)
                defer { client.close() }
                try await Server(client, relay: relay).run()
            case .submit(let copy):
                try await Jobs.submit(hello, from: copy.source, to: copy.destination)
            case .coalesce(let copy, let jobs):
                try await Jobs.coalesce(hello, from: copy.source, to: copy.destination, jobs: jobs)
            case .crashTransfer(let copy, let hold):
                try await Jobs.crash(hello, from: copy.source, to: copy.destination, hold: hold)
            case .shutdown(let copy):
                try await Jobs.shutDown(hello, from: copy.source, to: copy.destination)
            case .measure(let path):
                try await Jobs.measure(hello, path: path)
            case .cancelMeasure:
                try await cancelMeasure(hello)
            case .listJobs(let jobs, let sources):
                try await Jobs.list(hello, jobs: jobs, sources: sources)
            case .syncPlan:
                try await Sync.plan(hello)
            case .keychain(let account):
                try Reporter.line("keychain", ["message": await KeychainCheck.lookUp(account)])
            }
        }

        static func client(_ hello: Hello) -> EngineClient {
            EngineClient(hello: hello, handler: RefusingHandler())
        }

        /// A folder on this Mac.
        static func location(_ path: String) throws -> Location {
            let absolute = URL(filePath: path).standardizedFileURL.path(percentEncoded: false)
            let components = absolute.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
            return Location(fileSystem: .local, path: try VFSPath(components: components))
        }

        /// Opens a session and releases it when it returns.
        private static func session(_ hello: Hello, closes: Int) async throws {
            let start = ContinuousClock.now
            let client = try await connect(hello)
            try report(try await engine(of: client), since: start)
            for _ in 0..<closes { client.close() }
        }

        /// Keeps the process alive without a connection, so that a test can see the engine end by itself.
        private static func stay(_ seconds: Double) async throws {
            try Reporter.line("closed", ["time": Date().timeIntervalSince1970])
            try await Task.sleep(for: .seconds(seconds))
        }

        /// Not through `EngineClient`, which has no way to drop its peer requirement. With a session that has none,
        /// a refusal can only come from the engine.
        private static func uncheckedHello(_ hello: Hello) throws {
            let start = ContinuousClock.now
            let session = try XPCSession(xpcService: engineServiceName)
            defer { session.cancel(reason: "done") }
            let message = Message(RequestMessage(id: RequestID(), request: .hello(hello)))
            let reply: Message<Reply> = try session.sendSync(message)
            guard case .hello(let helloReply) = reply.body else {
                throw ProbeFailure(description: "\(reply.body)")
            }
            try report(helloReply, since: start)
        }

        /// Sends a request that every engine can answer, because only a request makes a session.
        static func engine(of client: EngineClient) async throws -> HelloReply {
            _ = try await client.send(.capabilities(Location(fileSystem: .local, path: .root)))
            guard case .running(let reply) = client.status else {
                throw ProbeFailure(description: "\(client.status)")
            }
            return reply
        }

        private static func report(_ reply: HelloReply, since start: ContinuousClock.Instant) throws {
            let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
            try Reporter.line("hello", ["processID": Int(reply.processID), "milliseconds": milliseconds])
        }

        /// Opens the connection `spec`, if there is one.
        private static func connect(_ hello: Hello, _ spec: ConnectionSpec? = nil) async throws -> EngineClient {
            let client = Self.client(hello)
            if let spec { _ = try await client.send(.connect(spec, certificatePin: nil)) }
            return client
        }

        /// Asks for the capabilities and one entry, then lists `directory`, on the Mac when there is no `spec`.
        private static func browse(
            _ hello: Hello, connecting spec: ConnectionSpec?, directory: VFSPath, stat target: VFSPath
        ) async throws {
            let client = try await connect(hello, spec)
            defer { client.close() }
            let fileSystem = RemoteFileSystem(id: spec.map { .connection($0.id) } ?? .local, client: client)
            _ = try await fileSystem.capabilities(at: directory)
            let entry = try await fileSystem.stat(target, followSymlinks: false)
            try Reporter.line("stat", ["name": entry.name.display])

            var batchCount = 0
            for try await batch in fileSystem.list(directory) {
                try Reporter.line("batch", ["entries": batch.count, "first": batch.first?.name.display ?? ""])
                batchCount += 1
            }
            try Reporter.line("list", ["batchCount": batchCount])
        }

        /// Cancels a listing of 100 batches after two of them.
        private static func cancelList(_ hello: Hello) async throws {
            try await cancel(hello, after: 2) { client, root in
                RemoteFileSystem(id: root.fileSystem, client: client).list(root.path)
            }
        }

        /// Cancels the measurement of the same folder at its first progress.
        private static func cancelMeasure(_ hello: Hello) async throws {
            try await cancel(hello, after: 1) { client, root in client.measureTree(root) }
        }

        /// Cancels the task that reads a stream over the 100 batches of a folder after `count` elements, and then reads
        /// twice how many batches the engine has made.
        private static func cancel<Element: Sendable>(
            _ hello: Hello, after count: Int,
            _ stream: (EngineClient, Location) -> AsyncThrowingStream<Element, any Error>
        ) async throws {
            let spec = DebugConnection.spec(.init(fileCount: 100_000, batchDelayMilliseconds: 50))
            let client = try await connect(hello, spec)
            defer { client.close() }
            let fileSystem = RemoteFileSystem(id: .connection(spec.id), client: client)
            let counter = try VFSPath.root.appending(DebugConnection.batchCounterName)
            let elements = stream(client, Location(fileSystem: fileSystem.id, path: .root))

            let (arrivals, sink) = AsyncStream.makeStream(of: Void.self)
            let consumer = Task {
                defer { sink.finish() }
                var received = 0
                do {
                    for try await _ in elements {
                        received += 1
                        sink.yield()
                    }
                } catch VFSError.cancelled {
                }
                return received
            }
            for await _ in arrivals.prefix(count) {}
            let start = ContinuousClock.now
            consumer.cancel()
            let received = try await consumer.value
            let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)

            // No wait before the first reading: it travels behind `cancelRequest`, and the engine takes requests in
            // the order in which they arrive.
            let first = try await fileSystem.stat(counter, followSymlinks: false).size
            try await Task.sleep(for: .seconds(1))
            let later = try await fileSystem.stat(counter, followSymlinks: false).size
            guard let first, let later else { throw ProbeFailure(description: "The counter has no size.") }
            try Reporter.line(
                "cancelled",
                ["milliseconds": milliseconds, "batchCount": received, "counter": first, "counterLater": later])
        }

        /// Ends a connection in each way that is possible with a listing under way. The long listings take 10 s.
        private static func endListing(_ hello: Hello) async throws {
            let long = DebugConnection.spec(.init(fileCount: 100_000, batchDelayMilliseconds: 100))
            let short = DebugConnection.spec(.init(fileCount: 3_000, batchDelayMilliseconds: 100))

            let client = try await connect(hello, long)
            var received = 0
            do {
                for try await _ in RemoteFileSystem(id: .connection(long.id), client: client).list(.root) {
                    received += 1
                    client.close()
                }
                throw ProbeFailure(description: "The listing of a closed client ended without an error.")
            } catch VFSError.cancelled {
                try Reporter.line("ended", ["name": "closed", "batchCount": received])
            }

            // The session's own handler ends this stream, and so it releases the session.
            received = 0
            for try await _ in try await listingWithoutClient(hello, short) { received += 1 }
            try Reporter.line("ended", ["name": "read", "batchCount": received])

            received = 0
            for try await _ in try await listingWithoutClient(hello, long) {
                received += 1
                break
            }
            try Reporter.line("ended", ["name": "dropped", "batchCount": received])
        }

        /// Only the stream holds the session when this returns.
        private static func listingWithoutClient(
            _ hello: Hello, _ spec: ConnectionSpec
        ) async throws -> AsyncThrowingStream<[Entry], any Error> {
            RemoteFileSystem(id: .connection(spec.id), client: try await connect(hello, spec)).list(.root)
        }
    }
#endif
