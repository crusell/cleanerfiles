import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

private let chunk = 16
private let content = bytes(5 * chunk + 7, seed: 1)

/// `/from/file` to `/to/file` on another file system, with a first run that ends inside its third chunk.
private func interrupted() async throws -> (setup: ItemCopySetup, destination: InMemoryFileSystem) {
    let source = try await fromAndTo()
    try await source.put(content, at: "from/file")
    let destination = try await fromAndTo(far)
    let first = ItemCopySetup(
        source: source, try path("from/file"), destination: failing(destination, after: 2 * chunk + 3),
        try path("to/file"))
    await #expect(throws: VFSError.connectionLost) { _ = try await first.run(chunkSize: chunk) }
    var next = first.again()
    next.destination = destination
    return (next, destination)
}

private func failing(_ fileSystem: InMemoryFileSystem, after bytes: Int) -> FaultyFileSystem {
    FaultyFileSystem(fileSystem, faults: [.failWrite(afterBytes: UInt64(bytes), with: .connectionLost)])
}

/// Copies within itself without a word of progress, as a clone does.
private struct Cloning: FileSystem {
    let wrapped: InMemoryFileSystem

    var id: FileSystemID { wrapped.id }
    func capabilities(at path: VFSPath) async throws -> Capabilities { try await wrapped.capabilities(at: path) }
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> { wrapped.list(directory) }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await wrapped.stat(path, followSymlinks: followSymlinks)
    }
    func makeName(_ display: String) async throws -> FileName { try await wrapped.makeName(display) }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await wrapped.openRead(path, offset: offset)
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await wrapped.openWrite(path, options: options)
    }
    func createDirectory(_ path: VFSPath) async throws { try await wrapped.createDirectory(path) }
    func remove(_ path: VFSPath) async throws { try await wrapped.remove(path) }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await wrapped.rename(from, to: to, overwrite: overwrite)
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await wrapped.setAttributes(path, changes)
    }
    func copyWithinFileSystem(_ from: VFSPath, to: VFSPath, progress: (@Sendable (UInt64) -> Void)?) async throws {
        try await wrapped.copyWithinFileSystem(from, to: to, progress: nil)
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Transfer_SchedulerRunControl {
    private enum Event: Equatable {
        case held(isHolding: Bool)
        case returned(stop: RunControl.Stop?)
    }

    /// A run whose performer holds on a thread of its own, as the copyfile callback does.
    private final class Holder: Sendable {
        let events: AsyncStream<Event>
        private let report: AsyncStream<Event>.Continuation
        private let current = Mutex<RunControl?>(nil)
        var control: RunControl { current.withLock { $0! } }

        init(
            duringOnHold: @escaping @Sendable (RunControl) -> Void = { _ in },
            now: @escaping @Sendable () -> Duration = { .zero }
        ) {
            (events, report) = AsyncStream.makeStream()
            let control = RunControl(speedLimit: nil, now: now) { [weak self] in
                guard let self else { return }
                report.yield(.held(isHolding: self.control.isHolding))
                duringOnHold(self.control)
            }
            current.withLock { $0 = control }
        }

        func hold() {
            Thread.detachNewThread { [self] in
                control.holdWhilePaused()
                report.yield(.returned(stop: control.stop))
            }
        }
    }

    @Test(arguments: [RunControl.Stop.pause, .cancel])
    func willWriteThrowsAfterAStop(stop: RunControl.Stop) async throws {
        let control = RunControl(speedLimit: nil)
        try await control.willWrite(1)
        control.request(stop)
        #expect(control.stop == stop)
        await #expect(throws: CancellationError.self) { try await control.willWrite(1) }
    }

    @Test(arguments: [RunControl.Stop.pause, .cancel])
    func willWriteNoticesAStopWhileItWaitsForTheLimit(stop: RunControl.Stop) async {
        let time = ManualClock()
        let control = RunControl(speedLimit: SpeedLimit(bytesPerSecond: 1, clock: time.engineClock))
        let write = Task { try await control.willWrite(256 * 1024) }
        await time.waitForSleepers(1)
        control.request(stop)
        time.advance(by: .seconds(1))
        await #expect(throws: CancellationError.self) { try await write.value }
    }

    /// The wait is over at the same moment: the chunk must still not be written.
    @Test func willWriteLooksForAStopAfterTheWait() async {
        let time = ManualClock()
        let control = RunControl(speedLimit: SpeedLimit(bytesPerSecond: 1, clock: time.engineClock))
        let write = Task { try await control.willWrite(1) }
        await time.waitForSleepers(1)
        control.request(.pause)
        time.advance(by: .seconds(1))
        await #expect(throws: CancellationError.self) { try await write.value }
    }

    @Test func willWriteThrowsInACancelledTask() async {
        let control = RunControl(speedLimit: nil)
        let write = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await control.willWrite(1)
        }
        await #expect(throws: CancellationError.self) { try await write.value }
    }

    @Test func cancelReplacesPauseAndNotTheReverse() {
        let control = RunControl(speedLimit: nil)
        control.request(.pause)
        control.request(.cancel)
        #expect(control.stop == .cancel)
        control.request(.pause)
        #expect(control.stop == .cancel)
    }

    @Test func resumeTakesBackAPauseAndNotACancel() async throws {
        let control = RunControl(speedLimit: nil)
        control.request(.pause)
        control.resume()
        #expect(control.stop == nil)
        try await control.willWrite(1)
        control.request(.cancel)
        control.resume()
        #expect(control.stop == .cancel)
    }

    @Test(arguments: [nil, RunControl.Stop.cancel])
    func holdReturnsAtOnceWithoutAPause(stop: RunControl.Stop?) {
        let control = RunControl(speedLimit: nil, onHold: { Issue.record("held without a pause") })
        if let stop { control.request(stop) }
        control.holdWhilePaused()
        #expect(!control.isHolding)
        #expect(!control.hasHeld)
    }

    @Test func holdsUntilResumeAndCanHoldAgain() async {
        let holder = Holder()
        let control = holder.control
        var events = holder.events.makeAsyncIterator()
        for _ in 0..<2 {
            control.request(.pause)
            holder.hold()
            #expect(await events.next() == .held(isHolding: true))
            #expect(control.isHolding)
            #expect(control.hasHeld)
            control.resume()
            #expect(!control.isHolding)
            // Had it not waited, it would have seen the pause.
            #expect(await events.next() == .returned(stop: nil))
        }
        #expect(control.hasHeld)
    }

    @Test func cancelEndsAHold() async {
        let holder = Holder()
        var events = holder.events.makeAsyncIterator()
        holder.control.request(.pause)
        holder.hold()
        #expect(await events.next() == .held(isHolding: true))
        holder.control.request(.cancel)
        #expect(!holder.control.isHolding)
        #expect(await events.next() == .returned(stop: .cancel))
    }

    /// The queue hears of every hold: a pause that follows a resume at once starts a new one.
    @Test func aResumeBeforeTheThreadWaitsIsNotLost() async {
        let holder = Holder {
            $0.resume()
            $0.request(.pause)
        }
        var events = holder.events.makeAsyncIterator()
        holder.control.request(.pause)
        holder.hold()
        #expect(await events.next() == .held(isHolding: true))
        #expect(await events.next() == .returned(stop: .pause))
    }

    @Test func bytesDoneIsWhatThePerformerSet() {
        let control = RunControl(speedLimit: nil)
        #expect(control.bytesDone == 0)
        control.bytesDone = 7
        #expect(control.bytesDone == 7)
    }

    // MARK: Bytes

    @Test func writtenAndCopiedBytesAreCounted() {
        let control = RunControl(speedLimit: nil)
        control.begin(bytesDone: 10, reached: 30)
        #expect(control.furthestByte == 30)
        #expect(control.newBytes == 0)
        control.didWrite(15)
        #expect(control.bytesDone == 25)
        #expect(control.streamedBytes == 15)
        #expect(control.newBytes == 0)
        control.didWrite(15)
        #expect(control.furthestByte == 40)
        #expect(control.newBytes == 10)
        // A clone, or the size after a sparse file.
        control.bytesDone = 100
        #expect(control.streamedBytes == 30)
        #expect(control.furthestByte == 40)
        // A restart.
        control.bytesDone = 0
        control.didCopy(upTo: 20)
        control.didCopy(upTo: 50)
        control.didCopy(upTo: 45)
        #expect(control.bytesDone == 45)
        #expect(control.streamedBytes == 80)
        #expect(control.furthestByte == 50)

        control.isStreaming = true
        control.isVerifying = true
        control.begin(bytesDone: 5, reached: 7)
        #expect(control.bytesDone == 5)
        #expect(control.streamedBytes == 0)
        #expect(control.furthestByte == 7)
        #expect(!control.isStreaming)
        #expect(!control.isVerifying)
        #expect(control.idleSince == nil)
    }

    @Test func aResumedCopyStreamsOnlyWhatWasMissing() async throws {
        let (setup, _) = try await interrupted()
        setup.control.begin(bytesDone: 0, reached: UInt64(2 * chunk))
        _ = try await setup.run(chunkSize: chunk)
        #expect(setup.control.streamedBytes == UInt64(content.count - (2 * chunk + 3)))
        #expect(setup.control.newBytes == UInt64(content.count - 2 * chunk))
        #expect(setup.control.bytesDone == UInt64(content.count))
    }

    @Test func aMismatchIsStreamedTwiceAndNewOnce() async throws {
        let source = try await fromAndTo()
        try await source.put(content, at: "from/file")
        let destination = try await fromAndTo(far)
        var recorded = RecordingFileSystem(destination)
        let damaged = Mutex(false)
        let damage: @Sendable (RecordingFileSystem.Call) async throws -> Void = { call in
            guard call.operation == .checksum, !damaged.withLock({ $0 }) else { return }
            damaged.withLock { $0 = true }
            try await destination.writeFile(
                call.paths[0], bytes(content.count, seed: 9), options: WriteOptions(mode: .truncate))
        }
        recorded.before = damage
        var setup = ItemCopySetup(source: source, try path("from/file"), destination: recorded, try path("to/file"))
        setup.asks = { $0.verification = .checksum }
        _ = try await setup.run(chunkSize: chunk)
        #expect(damaged.withLock { $0 })
        #expect(setup.control.streamedBytes == UInt64(2 * content.count))
        #expect(setup.control.newBytes == UInt64(content.count))
    }

    @Test func aRestartThatGetsNoFurtherHasNoNewBytes() async throws {
        let source = try await fromAndTo()
        try await source.put(content, at: "from/file")
        let setup = ItemCopySetup(
            source: source, try path("from/file"), destination: failing(try await fromAndTo(far), after: 2 * chunk + 3),
            try path("to/file"))
        setup.control.begin(bytesDone: 0, reached: UInt64(3 * chunk))
        await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
        #expect(setup.control.streamedBytes == UInt64(2 * chunk))
        #expect(setup.control.newBytes == 0)
        #expect(setup.control.furthestByte == UInt64(3 * chunk))
    }

    @Test func aResumedCopyThatStopsShortOfTheFurthestPointHasNoNewBytes() async throws {
        var (setup, destination) = try await interrupted()
        setup.destination = failing(destination, after: chunk)
        setup.control.begin(bytesDone: 0, reached: UInt64(4 * chunk))
        await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
        #expect(setup.control.bytesDone == UInt64(3 * chunk + 3))
        #expect(setup.control.streamedBytes == UInt64(chunk))
        #expect(setup.control.newBytes == 0)
    }

    @Test(arguments: [false, true])
    func aCopyByTheFileSystem(reports: Bool) async throws {
        let memory = try await fromAndTo(partSize: chunk)
        try await memory.put(content, at: "from/file")
        let fileSystem: any FileSystem = reports ? memory : Cloning(wrapped: memory)
        let setup = ItemCopySetup(
            source: fileSystem, try path("from/file"), destination: fileSystem, try path("to/file"))
        #expect(try await setup.run(chunkSize: chunk).wasServerSide)
        let moved = reports ? UInt64(content.count) : 0
        #expect(setup.control.bytesDone == UInt64(content.count))
        #expect(setup.control.streamedBytes == moved)
        #expect(setup.control.newBytes == moved)
    }

    // MARK: Idle time

    @Test func theIdleTimeStartsAnewWithEveryStepAndNotWhileItHolds() async throws {
        let time = ManualClock()
        let holder = Holder(now: time.engineClock.now)
        let control = holder.control
        #expect(control.idleSince == nil)
        time.advance(by: .seconds(1))
        control.isStreaming = true
        #expect(control.idleSince == .seconds(1))
        time.advance(by: .seconds(1))
        // It is streaming already.
        control.isStreaming = true
        #expect(control.idleSince == .seconds(1))
        try await control.willWrite(1)
        #expect(control.idleSince == .seconds(2))
        time.advance(by: .seconds(1))
        control.didWrite(1)
        #expect(control.idleSince == .seconds(3))

        var events = holder.events.makeAsyncIterator()
        control.request(.pause)
        holder.hold()
        #expect(await events.next() == .held(isHolding: true))
        #expect(control.idleSince == nil)
        time.advance(by: .seconds(60))
        control.resume()
        #expect(await events.next() == .returned(stop: nil))
        try await control.willWrite(1)
        #expect(control.idleSince == .seconds(63))

        control.isStreaming = false
        #expect(control.idleSince == nil)
    }

    @Test func thereIsNoIdleTimeWhileTheSpeedLimitMakesAChunkWait() async throws {
        let time = ManualClock()
        let control = RunControl(
            speedLimit: SpeedLimit(bytesPerSecond: 1, clock: time.engineClock), now: time.engineClock.now)
        control.isStreaming = true
        let write = Task { try await control.willWrite(1) }
        await time.waitForSleepers(1)
        #expect(control.idleSince == nil)
        time.advance(by: .seconds(1))
        try await write.value
        #expect(control.idleSince == .seconds(1))
    }

    @Test func whatFollowsTheLastByteIsNotWatched() async throws {
        var (setup, destination) = try await interrupted()
        let time = ManualClock()
        let control = RunControl(speedLimit: nil, now: time.engineClock.now)
        setup.control = control
        let seen = Recorder<String>()
        var source = RecordingFileSystem(setup.source)
        source.before = { call in
            if call.operation == .openRead { seen.append("openRead \(control.idleSince != nil)") }
            // The look before the first byte, and the one of `checkResumed`.
            if call.operation == .stat { seen.append("stat \(control.idleSince != nil)") }
        }
        var recorded = RecordingFileSystem(destination)
        recorded.before = { call in
            guard call.operation == .finish else { return }
            time.advance(by: .seconds(600))
            seen.append("finish \(control.idleSince != nil)")
        }
        setup.source = source
        setup.destination = recorded
        _ = try await setup.run(chunkSize: chunk)
        #expect(seen.values.contains("openRead true"))
        #expect(seen.values.filter { $0.hasPrefix("stat") }.count >= 2)
        #expect(!seen.values.contains("stat true"))
        #expect(seen.values.contains("finish false"))
        #expect(!control.isStreaming)
    }

    @Test func nothingIsStreamingAfterAFailedCopy() async throws {
        let source = try await fromAndTo()
        try await source.put(content, at: "from/file")
        let setup = ItemCopySetup(
            source: source, try path("from/file"), destination: failing(try await fromAndTo(far), after: chunk),
            try path("to/file"))
        await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
        #expect(!setup.control.isStreaming)
    }
}
