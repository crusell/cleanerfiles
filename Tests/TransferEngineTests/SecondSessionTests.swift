import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// A session that does one thing at a time, as the control connection of FTP. What overlaps fails and is recorded.
private struct ExclusiveSession: FileSystem {
    private final class Line: Sendable {
        private let isBusy = Mutex(false)
        let overlaps: Recorder<String>

        init(_ overlaps: Recorder<String>) { self.overlaps = overlaps }

        func begin(_ what: String) throws {
            let isFree = isBusy.withLock { isBusy in
                defer { isBusy = true }
                return !isBusy
            }
            if isFree { return }
            overlaps.append(what)
            throw VFSError.protocolViolation(detail: "two operations on one session")
        }

        func end() { isBusy.withLock { $0 = false } }
    }

    private struct Source: ByteSource {
        let wrapped: any ByteSource
        let line: Line

        func read(upTo count: Int) async throws -> Data? { try await wrapped.read(upTo: count) }
        func close() async {
            await wrapped.close()
            line.end()
        }
    }

    private struct Sink: ByteSink {
        let wrapped: any ByteSink
        let line: Line

        func write(_ data: Data) async throws { try await wrapped.write(data) }
        func finish() async throws {
            try await wrapped.finish()
            line.end()
        }
        func abort() async {
            await wrapped.abort()
            line.end()
        }
    }

    private let wrapped: any FileSystem
    private let line: Line

    init(_ wrapped: any FileSystem, overlaps: Recorder<String>) {
        self.wrapped = wrapped
        line = Line(overlaps)
    }

    var id: FileSystemID { wrapped.id }

    private func alone<Result: Sendable>(
        _ what: String, _ operation: () async throws -> Result
    ) async throws -> Result {
        try line.begin(what)
        defer { line.end() }
        // Lets another one come in between.
        await Task.yield()
        return try await operation()
    }

    // These two need no answer of the server.
    func capabilities(at path: VFSPath) async throws -> Capabilities { try await wrapped.capabilities(at: path) }
    func makeName(_ display: String) async throws -> FileName { try await wrapped.makeName(display) }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> { wrapped.list(directory) }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await alone("stat") { try await wrapped.stat(path, followSymlinks: followSymlinks) }
    }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try line.begin("openRead")
        do { return Source(wrapped: try await wrapped.openRead(path, offset: offset), line: line) } catch {
            line.end()
            throw error
        }
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try line.begin("openWrite")
        do { return Sink(wrapped: try await wrapped.openWrite(path, options: options), line: line) } catch {
            line.end()
            throw error
        }
    }
    func createDirectory(_ path: VFSPath) async throws {
        try await alone("createDirectory") { try await wrapped.createDirectory(path) }
    }
    func remove(_ path: VFSPath) async throws { try await alone("remove") { try await wrapped.remove(path) } }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await alone("rename") { try await wrapped.rename(from, to: to, overwrite: overwrite) }
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await alone("setAttributes") { try await wrapped.setAttributes(path, changes) }
    }
    func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await alone("freeSpace") { try await wrapped.freeSpace(at: path) }
    }
}

extension TestQueue {
    /// No transfer slot of `fileSystem` is taken, and none was given back twice.
    fileprivate func hasAllSlots(of fileSystem: FileSystemID, sourceLocation: SourceLocation = #_sourceLocation) async {
        let ledger = await queue.ledger
        #expect(ledger.hasTransferSlots(on: fileSystem, limit: 1), sourceLocation: sourceLocation)
        #expect(!ledger.hasTransferSlots(on: fileSystem, limit: 0), sourceLocation: sourceLocation)
        #expect(sessions.usage(of: fileSystem).open == 0, sourceLocation: sourceLocation)
    }
}

/// Copies from one folder of a connection to another (transfers.md sections 4.1 and 4.2).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_SecondSession: SchedulerFixtures {
    private func copies(_ count: Int, _ prefix: String = "w") throws -> [PlannedItem] {
        try files(count, prefix, from: far, to: far)
    }

    private func delete(_ name: String) throws -> PlannedItem {
        var item = try file(name, from: far)
        item.action = .delete
        item.destination = nil
        return item
    }

    /// The connection `far` does one thing at a time.
    private func sessions(slots: Int?) -> FakeSessions {
        let sessions = FakeSessions()
        sessions.setStatus(of: far, slots: slots, doesOneThingAtATime: true)
        return sessions
    }

    // MARK: The bytes

    @Test(arguments: [1, 2, 4], [VerificationLevel.size, .readBack])
    func filesArriveWholeThroughTwoSessions(slots: Int, verification: VerificationLevel) async throws {
        let memory = try await fromAndTo(
            far,
            capabilities {
                $0.maxConcurrentOperations = 1
                $0.copyWithinFileSystem = false
            })
        // Small ones, which share a run, and one of several chunks.
        let contents = ["a": bytes(10, seed: 1), "b": bytes(0, seed: 2), "c": bytes(700_000, seed: 3)]
        for (name, content) in contents { try await memory.put(content, at: "from/\(name)") }
        try await memory.put(bytes(20, seed: 4), at: "to/a")
        let overlaps = Recorder<String>()
        let sessions = FakeSessions([memory], makeSession: { ExclusiveSession($0, overlaps: overlaps) })
        sessions.setStatus(of: far, slots: slots, doesOneThingAtATime: true)
        try await withQueue(sessions: sessions, itemPerformer: DataPath()) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: try contents.keys.sorted().map {
                            SourceRef(location: try .at("from/\($0)", on: far))
                        }, destinationDirectory: try .at("to", on: far)),
                    conflictPolicy: .overwrite, verification: verification))
            let ended = try await test.ended(job)
            #expect(ended.job.state == .completed)
            #expect(ended.items.map(\.item.lastError) == [nil, nil, nil])
            #expect(ended.items.allSatisfy { !$0.item.wasServerSide })
            await test.hasAllSlots(of: far)
        }
        #expect(overlaps.values.isEmpty)
        for (name, content) in contents {
            #expect(try await memory.content("to/\(name)") == content)
            #expect(try await memory.content("from/\(name)") == content)
        }
        #expect(try await memory.names(in: "to").sorted() == ["a", "b", "c"])
        let usage = sessions.usage(of: far)
        #expect(usage.seconds > 0)
        #expect(usage.total == 2 * usage.seconds)
    }

    // MARK: Slots

    @Test func twoOfThemRunAtOnceWithFourSlots() async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(runningItems: 8, sessions: sessions(slots: 4), performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: copies(3))
            await performer.started(2)
            #expect(test.sessions.usage(of: far) == .init(open: 4, most: 4, total: 4, seconds: 2))
            #expect(try await test.queue.names(.pending, of: job) == ["w2"])
            #expect(await !test.queue.ledger.hasTransferSlots(on: far, limit: 4))

            performer.release(performer.now.starts[0].id)
            await performer.started(3)
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.most == 2)
            #expect(test.sessions.usage(of: far).most == 4)
            await test.hasAllSlots(of: far)
        }
    }

    @Test func withOneSlotItRunsAlone() async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(runningItems: 8, sessions: sessions(slots: 1), performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: files(1, "before", to: far))
            let job = try await test.queue.submit(spec(), items: copies(1))
            let last = try await test.queue.submit(spec(), items: files(1, "after", to: far))
            await performer.started(1)
            #expect(try await test.queue.names(.pending, of: job) == ["w0"])
            performer.release(performer.now.starts[0].id)
            await performer.started(2)
            #expect(performer.now.starts[1].name == "w0")
            #expect(test.sessions.usage(of: far).open == 2)
            #expect(try await test.queue.names(.pending, of: last) == ["after0"])
            performer.release(performer.now.starts[1].id)
            await performer.started(3)
            #expect(performer.now.starts[2].name == "after0")
            performer.releaseAll()
            for job in [first, job, last] { #expect(try await test.end(of: job).state == .completed) }
            #expect(performer.now.most == 1)
            #expect(test.sessions.status(of: far).transferSlots == 1)
            await test.hasAllSlots(of: far)
        }
    }

    /// `further` is full, so a slot of `far` is kept for the interactive item until a run there has made way.
    @Test(arguments: [1, 2])
    func itDoesNotTakeASlotThatIsKept(slots: Int) async throws {
        let performer = FakePerformer(holds: true, onCancel: .ignores)
        try await withQueue(runningItems: 8, sessions: sessions(slots: slots), performer: performer) { test in
            test.sessions.setStatus(of: further, slots: 1)
            try await test.queue.submit(spec(), items: files(1, "full", to: further))
            await performer.started(1)
            let both = try await test.queue.submit(spec(.interactive), items: files(1, "both", from: far, to: further))
            #expect(await test.queue.stopping == ["full0"])
            let job = try await test.queue.submit(spec(), items: copies(1))
            #expect(try await test.queue.names(.pending, of: job) == ["w0"])

            performer.fail(performer.now.starts[0].id, with: VFSError.unsupported(operation: "test"))
            await performer.started(2)
            #expect(performer.now.starts[1].name == "both0")
            #expect(try await test.queue.names(.pending, of: job) == ["w0"])
            performer.release(performer.now.starts[1].id)
            try await test.end(of: both)
            await performer.wait { $0.starts.contains { $0.name == "w0" } }
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    /// Each way in which a run can end.
    enum Ending: CaseIterable, Sendable { case success, failure, pause, cancel, refusedSecond }

    @Test(arguments: Ending.allCases, [1, 4])
    func itsSlotsAndSessionsAreFreeAfterwards(ending: Ending, slots: Int) async throws {
        let performer = FakePerformer(holds: true)
        let sessions = sessions(slots: slots)
        if ending == .refusedSecond { sessions.failSecondOpening(of: far, with: VFSError.serverBusy()) }
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: copies(1))
            if ending != .refusedSecond { await performer.started(1) }
            switch ending {
            case .success: performer.releaseAll()
            case .failure: performer.fail(performer.now.starts[0].id, with: VFSError.unsupported(operation: "test"))
            case .pause:
                try await test.queue.pause(job)
                await test.passPauseLimit()
            case .cancel: try await test.queue.cancel(job)
            case .refusedSecond:
                let item = try await test.item(of: job, in: .retryWait)
                #expect(item.item.lastError == .serverBusy())
                #expect(performer.now.starts.isEmpty)
                #expect(sessions.usage(of: far) == .init(open: 0, most: 1, total: 1))
            }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            await test.hasAllSlots(of: far)
            guard ending == .refusedSecond else { return }
            await test.passBackOff()
            await performer.started(1)
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    @Test(arguments: [false, true])
    func aStatusThatChangesMeanwhileLeavesNoSlotTaken(before: Bool) async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer) { test in
            test.sessions.setStatus(of: far, doesOneThingAtATime: before)
            let job = try await test.queue.submit(spec(), items: copies(1))
            await performer.started(1)
            test.sessions.setStatus(of: far, doesOneThingAtATime: !before)
            await test.queue.sessionsChanged()
            #expect(await test.queue.ledger.hasTransferSlots(1, on: far, limit: before ? 3 : 2, reserved: 0))
            #expect(await !test.queue.ledger.hasTransferSlots(1, on: far, limit: before ? 2 : 1, reserved: 0))
            performer.releaseAll()
            try await test.end(of: job)
            await test.hasAllSlots(of: far)
        }
    }

    // MARK: Runs that need no second session

    /// A move by rename, and a copy on a connection that can do several things at a time.
    @Test(arguments: [JobItem.Action.moveByRename, .copy])
    func othersHaveOneSession(action: JobItem.Action) async throws {
        let hasTwo = Recorder<Bool>()
        let performer = FakePerformer(holds: true) { hasTwo.append($0.hasTwoSessions) }
        try await withQueue(performer: performer) { test in
            test.sessions.setStatus(of: far, doesOneThingAtATime: action == .moveByRename)
            var item = try copies(1)[0]
            item.action = action
            let job = try await test.queue.submit(spec(), items: [item])
            await performer.started(1)
            #expect(await test.queue.ledger.hasTransferSlots(1, on: far, limit: 2, reserved: 0))
            performer.releaseAll()
            try await test.end(of: job)
            #expect(test.sessions.usage(of: far) == .init(open: 0, most: 1, total: 1))
            #expect(hasTwo.values == [false])
        }
    }

    @Test func thePerformerHearsOfTheSecondSession() async throws {
        let hasTwo = Recorder<Bool>()
        try await withQueue(
            sessions: sessions(slots: 1), performer: FakePerformer { hasTwo.append($0.hasTwoSessions) }
        ) { test in
            try await test.end(of: test.queue.submit(spec(), items: copies(1)))
            #expect(hasTwo.values == [true])
        }
    }

    // MARK: Pre-emption

    @Test(arguments: [1, 2])
    func aRunWithTwoSlotsMakesWay(slots: Int) async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(sessions: sessions(slots: slots), performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: copies(1))
            await performer.started(1)
            let interactive = try await test.queue.submit(spec(.interactive), items: files(1, "i", to: far))
            #expect(await test.queue.stopping == ["w0"])
            await test.passPauseLimit()
            await performer.started(2)
            #expect(performer.now.starts[1].name == "i0")
            #expect(try await test.queue.names(.pending, of: job) == ["w0"])
            performer.releaseAll()
            for job in [interactive, job] { #expect(try await test.end(of: job).state == .completed) }
            await test.hasAllSlots(of: far)
        }
    }

    /// (runs with one slot, whether the last ones can resume, those that are stopped)
    @Test(arguments: [
        (2, 0, []), (3, 0, ["u2"]), (4, 0, ["u2", "u3"]), (4, 2, ["u2", "u3"]), (4, 3, []), (3, 3, []),
    ])
    func anInteractiveCopyWithinStopsAsManyAsItNeedsOrNone(
        running: Int, deletes: Int, stopped: [String]
    ) async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(runningItems: 8, sessions: sessions(slots: 4), performer: performer) { test in
            // The deletions cannot resume. Each in a job of its own, because they would share a run.
            for number in 0..<running {
                let item = number < deletes ? try delete("u\(number)") : try file("u\(number)", to: far)
                try await test.queue.submit(spec(), items: [item])
            }
            #expect(await test.queue.wait { $0.runs.count == running })
            try await test.queue.submit(spec(.interactive), items: copies(1))
            #expect(await test.queue.stopping == stopped)
            guard running == 2 || !stopped.isEmpty else { return }
            if !stopped.isEmpty { await test.passPauseLimit(of: stopped.count) }
            await performer.wait { $0.starts.contains { $0.name == "w0" } }
            #expect(test.sessions.usage(of: far).most <= 4)
        }
    }

    @Test func oneRunWithTwoSlotsIsStoppedRatherThanTwo() async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(runningItems: 8, sessions: sessions(slots: 4), performer: performer) { test in
            try await test.queue.submit(spec(), items: copies(1, "two"))
            try await test.queue.submit(spec(), items: files(2, "one", to: far))
            await performer.started(3)
            try await test.queue.submit(spec(.interactive), items: copies(1))
            #expect(await test.queue.stopping == ["two0"])
        }
    }
}
