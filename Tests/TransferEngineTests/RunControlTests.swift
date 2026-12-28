import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine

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

        init(duringOnHold: @escaping @Sendable (RunControl) -> Void = { _ in }) {
            (events, report) = AsyncStream.makeStream()
            let control = RunControl(speedLimit: nil) { [weak self] in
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
        let control = RunControl(speedLimit: nil) { Issue.record("held without a pause") }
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
}
