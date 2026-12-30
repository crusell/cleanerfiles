#if DEBUG
    import EngineClient
    import EngineProtocol
    import Foundation
    import SQLite3
    import VFS

    /// The scenarios of the transfer queue. A copy goes into a folder of the destination with the name of the source.
    enum Jobs {
        /// From here on a job is certainly under way.
        private static let itemsUnderWay = 100

        /// Copies the folder and reports each state of the job as it comes.
        static func submit(_ hello: Hello, from source: String, to destination: String) async throws {
            let client = Scenarios.client(hello)
            defer { client.close() }
            try Reporter.line("hello", ["processID": Int(try await Scenarios.engine(of: client).processID)])
            let id = try await client.submit(copy(source, to: destination))
            for await case .event(.jobStateChanged(let change)) in client.updates where change.jobID == id {
                try Reporter.line("jobStateChanged", values(change))
                if change.state.isTerminal { break }
            }
            try report("finished", try await find(id, of: client))
        }

        // MARK: Events

        /// Copies the folder, or `count` of its subfolders with a job for each, and reports every event with the time at
        /// which it was read. Nothing is written before the end, because that would slow the reader.
        static func coalesce(_ hello: Hello, from source: String, to destination: String, jobs count: Int) async throws
        {
            var hello = hello
            hello.settings.runningItems = 8
            var sources = [source]
            if count > 1 {
                let names = try FileManager.default.contentsOfDirectory(atPath: source).sorted()
                guard names.count >= count else { throw ProbeFailure(description: "The source has too few folders.") }
                sources = names.prefix(count).map { "\(source)/\($0)" }
            }
            let client = Scenarios.client(hello)
            defer { client.close() }
            let engine = try await Scenarios.engine(of: client)

            let start = ContinuousClock.now
            let reader = Task {
                var updates: [(time: Duration, update: EngineUpdate)] = []
                for await update in client.updates { updates.append((.now - start, update)) }
                return updates
            }
            let timer = Task {
                var stall = Duration.zero
                while !Task.isCancelled {
                    let due = ContinuousClock.now + .milliseconds(20)
                    try? await Task.sleep(until: due, tolerance: .zero)
                    if !Task.isCancelled { stall = max(stall, .now - due) }
                }
                return stall
            }

            var ids: [JobID] = []
            for source in sources { ids.append(try await client.submit(copy(source, to: destination))) }
            // Asks the engine and not the events, so that a lost event ends the run and is seen in the output.
            var jobs = try await client.jobs()
            while !jobs.allSatisfy(\.state.isTerminal) {
                try await Task.sleep(for: .milliseconds(500))
                jobs = try await client.jobs()
            }
            // For what the engine might still send after the last event of a job.
            try await Task.sleep(for: .seconds(1))
            timer.cancel()
            client.close()  // ends the updates, after those that are still to be read

            try Reporter.line("hello", ["processID": Int(engine.processID)])
            for id in ids { try Reporter.line("submitted", ["job": id.uuidString]) }
            for (time, update) in await reader.value {
                guard case .event(let event) = update else { continue }
                let milliseconds = time / .milliseconds(1)
                switch event {
                case .jobProgress(let progress):
                    try Reporter.line(
                        "jobProgress",
                        [
                            "job": progress.jobID.uuidString, "milliseconds": milliseconds,
                            "itemsDone": progress.itemsDone, "itemsTotal": progress.itemsTotal,
                            "bytesDone": progress.bytesDone, "bytesTotal": progress.bytesTotal,
                        ])
                case .jobStateChanged(let change):
                    try Reporter.line(
                        "jobStateChanged", values(change).merging(["milliseconds": milliseconds]) { $1 })
                default:
                    try Reporter.line("otherEvent", ["name": "\(event)", "milliseconds": milliseconds])
                }
            }
            for job in jobs { try report("listed", job) }
            try Reporter.line("stall", ["milliseconds": await timer.value / .milliseconds(1)])
        }

        // MARK: The end of the engine

        /// The caller kills the engine after the hello line, which comes when the job is under way. `hold` lets the
        /// engine get old enough that launchd starts the next one at once.
        static func crash(_ hello: Hello, from source: String, to destination: String, hold: Double) async throws {
            let client = Scenarios.client(hello)
            defer { client.close() }
            let first = try await Scenarios.engine(of: client)
            try await Task.sleep(for: .seconds(hold))

            var updates = client.updates.makeAsyncIterator()
            let id = try await client.submit(copy(source, to: destination))
            let itemsDone = try await waitUntilUnderWay(id, &updates)
            try Reporter.line("hello", ["processID": Int(first.processID), "itemsDone": itemsDone])

            while let update = await updates.next(), update != .status(.interrupted) {}
            let start = ContinuousClock.now
            let restored = try await find(id, of: client)
            let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
            let second = try await Scenarios.engine(of: client)
            try report("relaunched", restored, ["processID": Int(second.processID), "milliseconds": milliseconds])
            try report("finished", try await waitUntilEnded(id, client))
        }

        /// Quits like the app while a job is under way, and starts again with the setting that interrupted transfers
        /// wait for the user.
        static func shutDown(_ hello: Hello, from source: String, to destination: String) async throws {
            var hello = hello
            hello.settings.resumesInterruptedTransfers = false
            let client = Scenarios.client(hello)
            defer { client.close() }
            let first = try await Scenarios.engine(of: client).processID
            var updates = client.updates.makeAsyncIterator()
            let id = try await client.submit(copy(source, to: destination))
            _ = try await waitUntilUnderWay(id, &updates)

            let start = ContinuousClock.now
            _ = try await client.send(.prepareShutdown)
            let milliseconds = (ContinuousClock.now - start) / .milliseconds(1)
            // Before the session is closed: after that the engine ends the queue by itself.
            let hasEnded = try hasEndedInOrder(hello.supportDirectory)
            try Reporter.line(
                "shutdown", ["processID": Int(first), "milliseconds": milliseconds, "hasEndedInOrder": hasEnded])
            client.close()
            let end = ContinuousClock.now + .seconds(15)
            while kill(first, 0) == 0 {
                guard .now < end else { throw ProbeFailure(description: "The engine did not end.") }
                try await Task.sleep(for: .milliseconds(50))
            }

            // launchd can hold this engine until 10 s after the start of the first one. The client waits for 15 s.
            let next = Scenarios.client(hello)
            defer { next.close() }
            let restored = try await find(id, of: next)
            try report("restored", restored, ["processID": Int(try await Scenarios.engine(of: next).processID)])
            _ = try await next.send(.resume(id))
            try report("finished", try await waitUntilEnded(id, next))
        }

        /// Whether everything is in the file of the journal, and it has the mark of an orderly end.
        private static func hasEndedInOrder(_ supportDirectory: String) throws -> Bool {
            let path = supportDirectory + "/Transfers/journal.sqlite"
            let log = try? FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int
            guard log ?? 0 == 0 else { return false }
            var database: OpaquePointer?
            var statement: OpaquePointer?
            defer {
                sqlite3_finalize(statement)
                sqlite3_close(database)
            }
            // Not only for reading, because such a connection would leave its files behind.
            guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                sqlite3_prepare_v2(database, "SELECT clean_shutdown FROM meta", -1, &statement, nil) == SQLITE_OK,
                sqlite3_step(statement) == SQLITE_ROW
            else { throw ProbeFailure(description: "The journal could not be read.") }
            return sqlite3_column_int(statement, 0) == 1
        }

        // MARK: Measurements

        static func measure(_ hello: Hello, path: String) async throws {
            let client = Scenarios.client(hello)
            defer { client.close() }
            for try await size in client.measureTree(try Scenarios.location(path)) {
                try Reporter.line("size", ["bytes": size.bytes, "items": size.items])
            }
        }

        /// How long `listJobs` takes with `count` jobs of `sources` sources each, and how large its reply is. The jobs
        /// are on a connection that is not open, so they wait and touch no file.
        static func list(_ hello: Hello, jobs count: Int, sources: Int) async throws {
            let client = Scenarios.client(hello)
            defer { client.close() }
            let remote = FileSystemID.connection(ConnectionID())
            let folder = try VFSPath.root.appending("source")
            let operation = JobSpec.Operation.copy(
                sources: try (0..<sources).map {
                    SourceRef(
                        location: Location(fileSystem: remote, path: try folder.appending(DebugConnection.fileName($0)))
                    )
                },
                destinationDirectory: Location(fileSystem: remote, path: try VFSPath.root.appending("destination")))
            for _ in 0..<count { _ = try await client.submit(JobSpec(operation: operation)) }

            var times: [Double] = []
            var jobs: [Job] = []
            for _ in 0..<5 {
                let start = ContinuousClock.now
                jobs = try await client.jobs()
                times.append((ContinuousClock.now - start) / .milliseconds(1))
            }
            try Reporter.line(
                "jobs",
                [
                    "entries": jobs.count, "sources": sources, "milliseconds": times.sorted()[2],
                    "bytes": try JSONEncoder().encode(Reply.jobs(jobs)).count,
                ])
        }

        // MARK: Helpers

        private static func copy(_ source: String, to destination: String) throws -> JobSpec {
            JobSpec(
                operation: .copy(
                    sources: [SourceRef(location: try Scenarios.location(source))],
                    destinationDirectory: try Scenarios.location(destination)))
        }

        /// Returns the number of items that are done then.
        private static func waitUntilUnderWay(
            _ id: JobID, _ updates: inout AsyncStream<EngineUpdate>.Iterator
        ) async throws -> Int {
            while let update = await updates.next() {
                switch update {
                case .event(.jobProgress(let progress)) where progress.jobID == id:
                    if progress.itemsDone >= itemsUnderWay { return progress.itemsDone }
                case .event(.jobStateChanged(let change)) where change.jobID == id && change.state.isTerminal:
                    throw ProbeFailure(description: "The job ended before it was seen under way: \(change.state)")
                default: break
                }
            }
            throw ProbeFailure(description: "The events have ended.")
        }

        private static func waitUntilEnded(_ id: JobID, _ client: EngineClient) async throws -> Job {
            while true {
                let job = try await find(id, of: client)
                if job.state.isTerminal { return job }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        private static func find(_ id: JobID, of client: EngineClient) async throws -> Job {
            guard let job = try await client.jobs().first(where: { $0.id == id }) else {
                throw ProbeFailure(description: "The job is not in the queue.")
            }
            return job
        }

        private static func values(_ change: JobStateChange) -> [String: Any] {
            values(change.jobID, change.state, change.pauseReason, change.counters)
        }

        private static func report(_ kind: String, _ job: Job, _ others: [String: Any] = [:]) throws {
            try Reporter.line(
                kind, values(job.id, job.state, job.pauseReason, job.counters).merging(others) { $1 })
        }

        private static func values(
            _ id: JobID, _ state: JobState, _ pauseReason: JobPauseReason?, _ counters: JobCounters
        ) -> [String: Any] {
            var values: [String: Any] = [
                "job": id.uuidString, "state": state.rawValue, "itemsDone": counters.itemsDone,
                "itemsTotal": counters.itemsTotal, "bytesDone": counters.bytesDone, "bytesTotal": counters.bytesTotal,
            ]
            values["pauseReason"] = pauseReason?.rawValue
            return values
        }
    }
#endif
