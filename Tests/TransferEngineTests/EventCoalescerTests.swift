import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine

private func progress(_ job: JobID, bytes: UInt64) -> JobProgress {
    JobProgress(
        jobID: job, bytesDone: bytes, bytesTotal: 1 << 40, itemsDone: 0, itemsTotal: 1,
        totalsAreEstimates: false, bytesPerSecond: nil, secondsLeft: nil, runningItems: [])
}

private func change(_ job: JobID, _ state: JobState) -> JobStateChange {
    JobStateChange(
        jobID: job, state: state, pauseReason: nil,
        counters: JobCounters(
            expansionComplete: true, itemsTotal: 1, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0,
            bytesTotal: 0, bytesDone: 0, pendingDecisions: 0),
        changedDirectories: [], summary: nil)
}

/// Steps a simulated time and calls `due` at `nextDue`, as the queue will.
private struct Driver {
    var coalescer = EventCoalescer()
    var now: Duration = .zero
    var sent: [(at: Duration, event: EngineEvent)] = []

    mutating func advance(to time: Duration) {
        while let next = coalescer.nextDue, next <= time {
            now = max(now, next)
            record(coalescer.due(at: now))
        }
        now = time
    }

    mutating func offer(_ value: JobProgress) { record(coalescer.offer(value, at: now)) }
    mutating func change(_ value: JobStateChange) { record(coalescer.stateChanged(value, at: now)) }

    mutating func record(_ events: [EngineEvent]) {
        sent += events.map { (now, $0) }
    }

    func progress(of job: JobID) -> [(at: Duration, value: JobProgress)] {
        sent.compactMap {
            guard case .jobProgress(let value) = $0.event, value.jobID == job else { return nil }
            return ($0.at, value)
        }
    }
}

/// No half-open window of 1 s holds more than 10.
private func withinLimit(_ times: [Duration]) -> Bool {
    times.indices.allSatisfy { index in
        index + 10 >= times.count || times[index + 10] - times[index] >= .seconds(1)
    }
}

@Suite(.tags(.unit))
struct Unit_Engine_EventCoalescer {
    @Test(arguments: [1, 50])
    func aThousandUpdatesPerSecondAreLimitedPerJob(jobs: Int) {
        let ids = (0..<jobs).map { _ in UUID() }
        var driver = Driver()
        for step in 1...3_000 {
            driver.advance(to: .milliseconds(step))
            for id in ids { driver.offer(progress(id, bytes: UInt64(step))) }
        }
        driver.advance(to: .seconds(5))

        for id in ids {
            let sent = driver.progress(of: id)
            #expect(withinLimit(sent.map(\.at)))
            #expect(sent.count >= 30)
            #expect(sent.last?.value.bytesDone == 3_000)
        }
        // Nothing but the jobs' own events: there is none for the aggregate.
        #expect(ids.reduce(0) { $0 + driver.progress(of: $1).count } == driver.sent.count)
        #expect(driver.coalescer.nextDue == nil)
    }

    @Test func stateChangesAreNeverDroppedOrReordered() {
        let ids = (0..<3).map { _ in UUID() }
        let states: [JobState] = [.running, .paused, .queued, .running, .waitingForConnection, .failed, .queued]
        var driver = Driver()
        var expected: [JobStateChange] = []
        for step in 1...2_100 {
            driver.advance(to: .milliseconds(step))
            let id = ids[step % ids.count]
            driver.offer(progress(id, bytes: UInt64(step)))
            if step % 7 == 0 {
                let next = change(id, states[(step / 7) % states.count])
                expected.append(next)
                driver.change(next)
                #expect(driver.sent.last?.event == .jobStateChanged(next))
            }
        }
        driver.advance(to: .seconds(5))

        let changes = driver.sent.compactMap {
            if case .jobStateChanged(let value) = $0.event { value } else { nil }
        }
        #expect(changes == expected)
        for id in ids { #expect(withinLimit(driver.progress(of: id).map(\.at))) }
    }

    @Test func keptProgressGoesBeforeAChangeIfTheLimitAllows() {
        let id = UUID()
        var coalescer = EventCoalescer()
        _ = coalescer.offer(progress(id, bytes: 1), at: .zero)
        _ = coalescer.offer(progress(id, bytes: 2), at: .milliseconds(50))
        let paused = change(id, .paused)
        #expect(
            coalescer.stateChanged(paused, at: .milliseconds(100))
                == [.jobProgress(progress(id, bytes: 2)), .jobStateChanged(paused)])

        _ = coalescer.offer(progress(id, bytes: 3), at: .milliseconds(150))
        #expect(coalescer.stateChanged(paused, at: .milliseconds(160)) == [.jobStateChanged(paused)])
        #expect(coalescer.nextDue == .milliseconds(200))
        #expect(coalescer.due(at: .milliseconds(200)) == [.jobProgress(progress(id, bytes: 3))])
    }

    @Test func anUnchangedValueIsNotSent() {
        let id = UUID()
        var coalescer = EventCoalescer()
        #expect(coalescer.offer(progress(id, bytes: 1), at: .zero).count == 1)
        #expect(coalescer.offer(progress(id, bytes: 1), at: .milliseconds(10)).isEmpty)
        #expect(coalescer.nextDue == nil)
        #expect(coalescer.offer(progress(id, bytes: 1), at: .seconds(3_600)).isEmpty)
    }

    @Test func aValueEqualToTheLastSentDropsTheKeptOne() {
        let id = UUID()
        var coalescer = EventCoalescer()
        _ = coalescer.offer(progress(id, bytes: 1), at: .zero)
        _ = coalescer.offer(progress(id, bytes: 2), at: .milliseconds(10))
        #expect(coalescer.offer(progress(id, bytes: 1), at: .milliseconds(20)).isEmpty)
        #expect(coalescer.nextDue == nil)
        #expect(coalescer.due(at: .seconds(1)).isEmpty)
    }

    @Test func aLateDueKeepsTheLimitAfterwards() {
        let id = UUID()
        var coalescer = EventCoalescer()
        _ = coalescer.offer(progress(id, bytes: 1), at: .zero)
        _ = coalescer.offer(progress(id, bytes: 2), at: .milliseconds(10))
        #expect(coalescer.due(at: .milliseconds(99)).isEmpty)
        #expect(coalescer.due(at: .milliseconds(750)).count == 1)
        #expect(coalescer.offer(progress(id, bytes: 3), at: .milliseconds(849)).isEmpty)
        #expect(coalescer.nextDue == .milliseconds(850))
    }

    @Test func dueJobsComeInAFixedOrder() {
        let ids = (0..<20).map { _ in UUID() }
        var coalescer = EventCoalescer()
        for id in ids.reversed() {
            _ = coalescer.offer(progress(id, bytes: 1), at: .zero)
            _ = coalescer.offer(progress(id, bytes: 2), at: .zero)
        }
        #expect(coalescer.due(at: .seconds(1)) == ids.sorted().map { .jobProgress(progress($0, bytes: 2)) })
    }

    @Test(arguments: [JobState.completed, .completedWithErrors, .failed, .cancelled])
    func noProgressFollowsATerminalChange(state: JobState) {
        let id = UUID()
        var coalescer = EventCoalescer()
        _ = coalescer.offer(progress(id, bytes: 1), at: .zero)
        _ = coalescer.offer(progress(id, bytes: 2), at: .milliseconds(10))
        let last = change(id, state)
        #expect(coalescer.stateChanged(last, at: .milliseconds(20)) == [.jobStateChanged(last)])
        #expect(coalescer.nextDue == nil)
        #expect(coalescer.due(at: .seconds(1)).isEmpty)
    }

    @Test func theLimitHoldsAcrossARetry() {
        let id = UUID()
        var coalescer = EventCoalescer()
        _ = coalescer.offer(progress(id, bytes: 1), at: .zero)
        _ = coalescer.stateChanged(change(id, .failed), at: .milliseconds(10))
        _ = coalescer.stateChanged(change(id, .queued), at: .milliseconds(20))
        #expect(coalescer.offer(progress(id, bytes: 1), at: .milliseconds(30)).isEmpty)
        #expect(coalescer.nextDue == .milliseconds(100))
        #expect(coalescer.due(at: .milliseconds(100)).count == 1)
        #expect(coalescer.trackedJobs == 1)
    }

    @Test func endedJobsAreForgotten() {
        var coalescer = EventCoalescer()
        for index in 0..<10_000 {
            let id = UUID()
            let now = Duration.microseconds(index)
            _ = coalescer.offer(progress(id, bytes: 1), at: now)
            _ = coalescer.stateChanged(change(id, .completed), at: now)
        }
        #expect(coalescer.trackedJobs > 0)
        _ = coalescer.due(at: .seconds(1))
        #expect(coalescer.trackedJobs == 0)

        _ = coalescer.offer(progress(UUID(), bytes: 1), at: .seconds(2))
        #expect(coalescer.trackedJobs == 1)
    }
}
