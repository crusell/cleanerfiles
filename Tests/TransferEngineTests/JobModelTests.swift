import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private let place = Location(fileSystem: .local, path: .root)

private func date(_ seconds: TimeInterval) -> Date {
    Date(timeIntervalSinceReferenceDate: seconds)
}

private func newJob() -> TransferJob {
    TransferJob(
        id: JobID(), spec: JobSpec(operation: .copy(sources: [], destinationDirectory: place)), queuePosition: 1,
        groupID: nil, createdAt: date(0))
}

private func newItem(
    _ id: JobItemID, of job: TransferJob, size: UInt64, state: JobItem.State = .pending
) -> TransferItem {
    TransferItem(
        item: JobItem(
            id: id, jobID: job.job.id, kind: .file, action: .copy, source: place, destination: place, size: size,
            bytesDone: 0, state: state, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
            wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil))
}

/// Written independently of the model: what the counters must say about these items.
private func recount(_ items: [TransferItem], expansionComplete: Bool) -> JobCounters {
    var counters = JobCounters(
        expansionComplete: expansionComplete, itemsTotal: 0, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0,
        bytesTotal: 0, bytesDone: 0, pendingDecisions: 0)
    for entry in items {
        counters.itemsTotal += 1
        counters.bytesTotal += entry.item.size
        counters.bytesDone += entry.item.bytesDone
        if entry.item.state == .done { counters.itemsDone += 1 }
        if entry.item.state == .failed { counters.itemsFailed += 1 }
        if entry.item.state == .skipped { counters.itemsSkipped += 1 }
        if entry.item.state == .needsDecision { counters.pendingDecisions += 1 }
    }
    return counters
}

@Suite(.tags(.unit))
struct Unit_Transfer_JobModel {
    @Test func priorityClassFollowsTheOperationAndNotTheOrigin() {
        let snapshot = Snapshot(size: 1, modified: nil, etag: nil)
        // transfers.md section 2.1.
        let table: [(JobSpec.Operation, JobPriorityClass)] = [
            (.fetchToCache(source: place, purpose: .preview), .interactive),
            (
                .uploadEditedFile(
                    cachedFile: "/cache/a", destination: place, baseline: snapshot, ifRemoteChanged: .ask),
                .interactive
            ),
            (.syncExecution(plan: SyncPlanID(), overrides: []), .sync),
            (.copy(sources: [], destinationDirectory: place), .user),
            (.move(sources: [], destinationDirectory: place), .user),
            (.delete(targets: []), .user),
            (.trash(targets: []), .user),
            (.renameBatch(directory: place, renames: []), .user),
            (.makeDirectory(at: place), .user),
            (.createFile(at: place), .user),
            (.createSymlink(links: []), .user),
            (.setAttributes(targets: [], changes: AttributeChanges()), .user),
        ]
        let origins: [JobSpec.Origin] = [.user, .dragAndDrop, .shareExtension, .sync, .remoteEdit, .preview, .undo]
        var checks = 0
        for (operation, expected) in table {
            for origin in origins {
                let spec = JobSpec(operation: operation, origin: origin)
                #expect(spec.priorityClass == expected, "\(operation) from \(origin)")
                checks += 1
            }
        }
        #expect(checks == 84)
        #expect(table.count { $0.1 == .interactive } == 2)
        #expect(table.count { $0.1 == .sync } == 1)
        #expect(table.count { $0.1 == .user } == 9)
    }

    @Test func aNewJobIsQueuedWithNothingCounted() {
        let spec = JobSpec(operation: .syncExecution(plan: SyncPlanID(), overrides: []))
        let id = JobID()
        let group = UUID()
        let job = TransferJob(id: id, spec: spec, queuePosition: 7, groupID: group, createdAt: date(1))
        #expect(
            job.job
                == Job(
                    id: id, spec: spec, priorityClass: .sync, queuePosition: 7, groupID: group, state: .queued,
                    pauseReason: nil, counters: recount([], expansionComplete: false), createdAt: date(1),
                    startedAt: nil, finishedAt: nil, summary: nil))
        #expect(job.rememberedChoices.isEmpty)
    }

    @Test func countersFollowTheItems() throws {
        var job = newJob()
        var first = newItem(1, of: job, size: 100)
        var second = newItem(2, of: job, size: 50)
        let unreadable = newItem(3, of: job, size: 0, state: .failed)
        job.add(first)
        job.add(second)
        job.add(unreadable)

        try job.move(&first, to: .running)
        job.setBytesDone(60, of: &first)
        try job.move(&first, to: .failed)
        try job.move(&second, to: .needsDecision)
        #expect(
            job.job.counters
                == JobCounters(
                    expansionComplete: false, itemsTotal: 3, itemsDone: 0, itemsFailed: 2, itemsSkipped: 0,
                    bytesTotal: 150, bytesDone: 60, pendingDecisions: 1))

        // Retry, and the item starts again from zero.
        try job.move(&first, to: .pending)
        #expect(job.job.counters.itemsFailed == 1)
        #expect(job.job.counters.bytesDone == 60)
        job.setBytesDone(0, of: &first)
        try job.move(&first, to: .running)
        job.setBytesDone(100, of: &first)
        try job.move(&first, to: .done)
        try job.move(&second, to: .skipped)
        #expect(first.item.state == .done)
        #expect(first.item.bytesDone == 100)
        #expect(
            job.job.counters
                == JobCounters(
                    expansionComplete: false, itemsTotal: 3, itemsDone: 1, itemsFailed: 1, itemsSkipped: 1,
                    bytesTotal: 150, bytesDone: 100, pendingDecisions: 0))
    }

    @Test func totalsAreEstimatesUntilExpansionEnds() {
        var job = newJob()
        #expect(job.job.counters.totalsAreEstimates)
        job.add(newItem(1, of: job, size: 1))
        #expect(job.job.counters.totalsAreEstimates)
        job.finishExpansion()
        #expect(!job.job.counters.totalsAreEstimates)
    }

    @Test func aRejectedMoveChangesNothing() {
        var job = newJob()
        var item = newItem(1, of: job, size: 10)
        job.add(item)
        let jobBefore = job
        let itemBefore = item
        #expect(throws: TransitionError.job(from: .queued, to: .completed)) {
            try job.move(to: .completed, at: date(1))
        }
        #expect(throws: TransitionError.item(from: .pending, to: .done)) {
            try job.move(&item, to: .done)
        }
        #expect(job == jobBefore)
        #expect(item == itemBefore)
    }

    @Test func pauseReasonIsSetOnlyWhilePaused() throws {
        var job = newJob()
        try job.move(to: .running, at: date(1))
        #expect(job.job.pauseReason == nil)
        try job.move(to: .paused, at: date(2))
        #expect(job.job.pauseReason == .user)
        try job.move(to: .queued, at: date(3))
        #expect(job.job.pauseReason == nil)
        try job.move(to: .running, at: date(4))
        try job.move(to: .paused, at: date(5), pauseReason: .destinationFull)
        #expect(job.job.pauseReason == .destinationFull)
        try job.move(to: .cancelled, at: date(6))
        #expect(job.job.pauseReason == nil)
    }

    @Test(arguments: [JobState.completed, .completedWithErrors, .failed, .cancelled])
    func startAndFinishTimes(terminal: JobState) throws {
        var job = newJob()
        try job.move(to: .running, at: date(1))
        #expect(job.job.startedAt == date(1))
        #expect(job.job.finishedAt == nil)
        try job.move(to: terminal, at: date(2))
        #expect(job.job.finishedAt == date(2))
        guard terminal == .completedWithErrors || terminal == .failed else { return }

        try job.move(to: .queued, at: date(3))  // Retry
        #expect(job.job.finishedAt == nil)
        #expect(job.job.startedAt == date(1))
        try job.move(to: .running, at: date(4))
        #expect(job.job.startedAt == date(1))
    }

    @Test func countersMatchARecountUnderAnyAcceptedSequence() throws {
        var takenItemArrows: Set<String> = []
        var takenJobArrows: Set<String> = []
        var sawDone = false
        var sawFailed = false
        var sawSkipped = false
        var sawPendingDecision = false
        var retryLoweredFailed = false
        var bytesWentDown = false
        var addedFailed = false

        for seed in UInt64(0)..<500 {
            var random = SeededGenerator(seed: seed)
            var job = newJob()
            var items: [TransferItem] = []
            var expansionComplete = false

            func add() {
                let failed = Int.random(in: 0..<8, using: &random) == 0
                let item = newItem(
                    JobItemID(items.count + 1), of: job, size: .random(in: 0...1000, using: &random),
                    state: failed ? .failed : .pending)
                addedFailed = addedFailed || failed
                job.add(item)
                items.append(item)
            }

            func setBytesDone() {
                let index = Int.random(in: items.indices, using: &random)
                let bytes = UInt64.random(in: 0...items[index].item.size, using: &random)
                let before = job.job.counters.bytesDone
                job.setBytesDone(bytes, of: &items[index])
                bytesWentDown = bytesWentDown || job.job.counters.bytesDone < before
            }

            for step in 0..<200 {
                let context: Comment = "seed \(seed), step \(step)"
                switch step < 5 ? 0 : Int.random(in: 0..<5, using: &random) {
                case 0:
                    add()
                case 1:
                    let movable = items.indices.filter { !items[$0].item.state.nextStates.isEmpty }
                    guard let index = movable.randomElement(using: &random) else {
                        add()
                        break
                    }
                    let from = items[index].item.state
                    // A Set has a different order in every process, so a seed would not reproduce.
                    let exits = from.nextStates.sorted { $0.rawValue < $1.rawValue }
                    let to = try #require(exits.randomElement(using: &random), context)
                    let failedBefore = job.job.counters.itemsFailed
                    #expect(throws: Never.self, context) { try job.move(&items[index], to: to) }
                    try #require(items[index].item.state == to, context)
                    takenItemArrows.insert("\(from) > \(to)")
                    if from == .failed, job.job.counters.itemsFailed < failedBefore { retryLoweredFailed = true }
                case 2:
                    setBytesDone()
                case 3:
                    let from = job.job.state
                    let exits = from.nextStates.sorted { $0.rawValue < $1.rawValue }
                    guard let to = exits.randomElement(using: &random) else {
                        setBytesDone()
                        break
                    }
                    #expect(throws: Never.self, context) { try job.move(to: to, at: date(TimeInterval(step))) }
                    try #require(job.job.state == to, context)
                    takenJobArrows.insert("\(from) > \(to)")
                default:
                    job.finishExpansion()
                    expansionComplete = true
                }

                let counters = job.job.counters
                try #require(counters == recount(items, expansionComplete: expansionComplete), context)
                let settled =
                    counters.itemsDone + counters.itemsFailed + counters.itemsSkipped + counters.pendingDecisions
                try #require(settled <= counters.itemsTotal, context)
                sawDone = sawDone || counters.itemsDone > 0
                sawFailed = sawFailed || counters.itemsFailed > 0
                sawSkipped = sawSkipped || counters.itemsSkipped > 0
                sawPendingDecision = sawPendingDecision || counters.pendingDecisions > 0
            }
        }

        // The sequences reached everything that they are meant to prove.
        #expect(takenItemArrows == Set(drawnItemArrows.map { "\($0.from) > \($0.to)" }))
        #expect(takenItemArrows.count == 23)
        #expect(takenJobArrows == Set(drawnJobArrows.map { "\($0.from) > \($0.to)" }))
        #expect(takenJobArrows.count == 14)
        #expect(sawDone)
        #expect(sawFailed)
        #expect(sawSkipped)
        #expect(sawPendingDecision)
        #expect(retryLoweredFailed)
        #expect(bytesWentDown)
        #expect(addedFailed)
    }
}
