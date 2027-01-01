import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window over a server and a local folder, whose engine waits for the answers of the test.
@MainActor
private final class PromisedItem {
    let double = JobEngineDouble()
    let transfers: TransferQueueModel
    let item: Location
    let url = URL(filePath: "/target/renamed 2.txt")
    let id = UUID()
    /// nil once it has been closed.
    var window: WindowModel?
    private let commands: FileCommandsModel

    init() throws {
        let server = FileSystemID.connection(UUID())
        item = try location("a.txt", in: server)
        transfers = TransferQueueModel(engine: double.engine)
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: Location(fileSystem: server, path: .root))),
            second: PaneModel(tab: TabModel(location: try location("right"))), transfers: transfers)
        self.window = window
        commands = window.fileCommands
    }

    var specs: [JobSpec] { double.requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }

    /// What the other app is told: nil when the file is there.
    func fulfil() -> Task<CocoaError?, Never> {
        Task { [commands, item, url] in
            do throws(CocoaError) { try await commands.fulfilPromise(of: item, at: url) } catch { return error }
            return nil
        }
    }

    func job(_ state: JobState, done: Int = 1, skipped: Int = 0, revision: UInt64 = 1) -> Job {
        var job = transferJob(id, state, revision: revision)
        job.counters.itemsDone = done
        job.counters.itemsSkipped = skipped
        return job
    }

    /// The engine takes the job, and it runs.
    func take() async throws {
        try await double.nextSubmit().reply(.jobID(id))
        try await double.next(.listJobs).reply(.jobs([job(.running, done: 0, revision: 0)]))
        try await until { self.transfers.job(self.id) != nil }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_FilePromises {
    @Test("A promise is one copy job to the folder and the name that the other app gives, from the window of the drag")
    func job() async throws {
        let fixture = try PromisedItem()
        let fulfilled = fixture.fulfil()
        try await fixture.take()
        #expect(
            fixture.specs == [
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: fixture.item, newName: name("renamed 2.txt"))],
                        destinationDirectory: try location("target")),
                    conflictPolicy: .ask, origin: .dragAndDrop, destinationIsHeld: true)
            ])
        #expect(fixture.transfers.origin(of: fixture.id) == fixture.window?.id)
        try await fixture.transfers.load([fixture.job(.completed)], from: fixture.double)
        #expect(await fulfilled.value == nil)
    }

    @Test(
        "Anything but a file that is there is an error for the other app",
        arguments: [
            (JobState.completedWithErrors, 1, 0, CocoaError.Code.fileWriteUnknown), (.failed, 0, 0, .fileWriteUnknown),
            (.cancelled, 0, 0, .userCancelled), (.completed, 0, 1, .userCancelled),
        ])
    func failure(state: JobState, done: Int, skipped: Int, code: CocoaError.Code) async throws {
        let fixture = try PromisedItem()
        let fulfilled = fixture.fulfil()
        try await fixture.take()
        try await fixture.transfers.load([fixture.job(state, done: done, skipped: skipped)], from: fixture.double)
        #expect(await fulfilled.value?.code == code)
    }

    @Test("A folder is there also when something in it was skipped")
    func skippedInside() async throws {
        let fixture = try PromisedItem()
        let fulfilled = fixture.fulfil()
        try await fixture.take()
        try await fixture.transfers.load([fixture.job(.completed, done: 3, skipped: 1)], from: fixture.double)
        #expect(await fulfilled.value == nil)
    }

    @Test("While the job waits or asks, the promise stays open", arguments: [JobState.paused, .waitingForConnection])
    func staysOpen(state: JobState) async throws {
        let fixture = try PromisedItem()
        let ends = Recorder<Bool>()
        let fulfilled = fixture.fulfil()
        let watch = Task {
            _ = await fulfilled.value
            ends.append(true)
        }
        try await fixture.take()
        try await fixture.transfers.load([fixture.job(state, done: 0)], from: fixture.double)
        try await fixture.double.settle()
        #expect(ends.values.isEmpty)
        try await fixture.transfers.load([fixture.job(.completed, revision: 2)], from: fixture.double)
        await watch.value
    }

    @Test("A job that has ended before its submit returns fulfils the promise too", arguments: [true, false])
    func endsFirst(isDone: Bool) async throws {
        let fixture = try PromisedItem()
        let fulfilled = fixture.fulfil()
        let submit = try await fixture.double.nextSubmit()
        try await fixture.transfers.load(
            [fixture.job(isDone ? .completed : .failed, done: isDone ? 1 : 0)], from: fixture.double)
        submit.reply(.jobID(fixture.id))
        #expect(await (fulfilled.value == nil) == isDone)
    }

    @Test("A job that the engine refuses is an error")
    func refused() async throws {
        let fixture = try PromisedItem()
        let fulfilled = fixture.fulfil()
        try await fixture.double.nextSubmit().fail(.insufficientSpace)
        #expect(await fulfilled.value?.code == .fileWriteUnknown)
    }

    @Test("A job that leaves the queue before anybody knows its end is an error")
    func removed() async throws {
        let fixture = try PromisedItem()
        let fulfilled = fixture.fulfil()
        try await fixture.take()
        try await fixture.transfers.load([], from: fixture.double)
        #expect(await fulfilled.value?.code == .fileWriteUnknown)
    }

    @Test(
        "It goes on when the window of the drag is closed, before or after the other app asks",
        arguments: [true, false])
    func closedWindow(closesBefore: Bool) async throws {
        let fixture = try PromisedItem()
        let window = fixture.window?.id
        if closesBefore { fixture.window = nil }
        let fulfilled = fixture.fulfil()
        try await fixture.take()
        fixture.window = nil
        // Without one, a question goes to the front window, as it does for a window that has gone.
        #expect(fixture.transfers.origin(of: fixture.id) == (closesBefore ? nil : window))
        try await fixture.transfers.load([fixture.job(.completed)], from: fixture.double)
        #expect(await fulfilled.value == nil)
    }
}
