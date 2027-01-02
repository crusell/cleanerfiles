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
        for (operation, expected) in table {
            for origin in origins {
                let spec = JobSpec(operation: operation, origin: origin)
                #expect(spec.priorityClass == expected, "\(operation) from \(origin)")
            }
        }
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

    @Test func aSyncJobHasItsTwoFolders() throws {
        let right = Location(fileSystem: .connection(UUID()), path: try VFSPath.root.appending("r"))
        let sync = SyncSpec(left: place, right: right)
        let spec = JobSpec(operation: .syncExecution(plan: SyncPlanID(), overrides: []))
        let new = TransferJob(
            id: JobID(), spec: spec, queuePosition: 1, groupID: nil, createdAt: date(0), sync: sync)
        #expect(new.job.syncFolders == [place, right])
        var recorded = new.job
        recorded.syncFolders = nil
        let reloaded = TransferJob(journalled: recorded, rememberedChoices: [:], sync: sync)
        #expect(reloaded.job == new.job)
        #expect(newJob().job.syncFolders == nil)
        #expect(TransferJob(journalled: newJob().job, rememberedChoices: [:]).job.syncFolders == nil)
    }

    @Test func movingAJobInTheQueueChangesItsPositionOnly() {
        var job = newJob()
        var expected = job.job
        expected.queuePosition = 9
        job.setQueuePosition(9)
        #expect(job.job == expected)
    }

    @Test func theDetailsOfAnItemReplaceEachOtherAsAWhole() throws {
        let job = newJob()
        let item = newItem(1, of: job, size: 10)
        var details = ItemDetails(item)
        details.tempName = FileName(raw: Data("t".utf8))
        details.step = .replacing
        details.sourceSnapshot = Snapshot(size: 1, modified: nil, etag: nil)
        details.resultPath = try VFSPath.root.appending("r")
        details.wasServerSide = true
        details.previousAttributes = AttributeChanges(locked: true)
        details.warnings = ["w"]
        details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
        var changed = item
        changed.apply(details)
        #expect(changed != item)
        #expect(changed.item.conflict == details.conflict)
        #expect(ItemDetails(changed) == details)
        // Nothing else has changed.
        changed.apply(ItemDetails(item))
        #expect(changed == item)
    }

    @Test func anItemWritesToTheNameThatKeepBothChose() throws {
        let job = newJob()
        var item = newItem(1, of: job, size: 10)
        let folder = try VFSPath.root.appending("folder")
        let destination = Location(fileSystem: .connection(UUID()), path: try folder.appending("a"))
        let withDestination = TransferItem(
            item: JobItem(
                id: 1, jobID: job.job.id, kind: .file, action: .copy, source: place, destination: destination,
                size: 1, bytesDone: 0, state: .pending, lastError: nil, conflict: nil, resultPath: nil,
                resultSnapshot: nil, wasServerSide: false, verification: .notRun, warnings: [],
                previousAttributes: nil))
        #expect(withDestination.target == destination)

        var renamed = ItemDetails(withDestination)
        renamed.resultPath = try folder.appending("a 2")
        item = withDestination
        item.apply(renamed)
        #expect(item.target == Location(fileSystem: destination.fileSystem, path: try folder.appending("a 2")))
    }

    @Test func anItemWithoutADestinationHasNoTarget() throws {
        let job = newJob()
        let trashed = TransferItem(
            item: JobItem(
                id: 1, jobID: job.job.id, kind: .file, action: .trash, source: place, destination: nil, size: 0,
                bytesDone: 0, state: .pending, lastError: nil, conflict: nil,
                resultPath: try VFSPath.root.appending("in the trash"), resultSnapshot: nil, wasServerSide: false,
                verification: .notRun, warnings: [], previousAttributes: nil))
        #expect(trashed.target == nil)
    }

    // A folder that fails in its listing can have children that wait for a decision.
    @Test func anItemThatWaitsForADecisionCanBeFailed() throws {
        var job = newJob()
        var item = newItem(1, of: job, size: 10)
        job.add(item)
        try job.update(&item) { $0.state = .needsDecision }
        try job.fail(&item, with: .cancelled)
        #expect(item.item.state == .failed)
        #expect(item.item.lastError == .cancelled)
        #expect(job.job.counters.pendingDecisions == 0)
        #expect(job.job.counters.itemsFailed == 1)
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
            try job.update(&item) { $0.state = .done }
        }
        #expect(job == jobBefore)
        #expect(item == itemBefore)
    }

    @Test func aJobCannotFinishWhileAnItemWaitsForADecision() throws {
        var job = newJob()
        var item = newItem(1, of: job, size: 10)
        job.add(item)
        try job.move(to: .running, at: date(1))
        try job.update(&item) { $0.state = .needsDecision }
        for outcome: JobState in [.completed, .completedWithErrors, .failed] {
            #expect(throws: TransitionError.undecidedItems) { try job.move(to: outcome, at: date(2)) }
        }
        #expect(job.job.state == .running)
        #expect(job.job.finishedAt == nil)

        var cancelled = job
        try cancelled.move(to: .cancelled, at: date(3))
        try job.update(&item) { $0.state = .skipped }
        try job.move(to: .completed, at: date(3))
    }

    // The sizes come from the server, which can send anything.
    @Test func absurdSizesDoNotStopTheEngine() throws {
        var job = newJob()
        var first = newItem(1, of: job, size: .max)
        job.add(first)
        job.add(newItem(2, of: job, size: .max))
        try job.update(&first) { $0.size = 10 }
        try job.update(&first) { $0.size = .max }
        try job.update(&first) { $0.size = 1 }
        #expect(job.job.counters.bytesTotal == 0)  // 1 + UInt64.max, wrapped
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

    @Test(arguments: [JobState.completed, .completedWithErrors, .failed, .cancelled])
    func theSummaryComesWithATerminalStateAndRetryClearsIt(terminal: JobState) throws {
        let summary = JobSummary(warned: 1, frequentErrors: [], warnings: ["w"])
        var job = newJob()
        try job.move(to: .running, at: date(1), summary: summary)
        #expect(job.job.summary == nil)
        try job.move(to: .paused, at: date(2), summary: summary)
        #expect(job.job.summary == nil)
        try job.move(to: .queued, at: date(3))
        try job.move(to: .running, at: date(4))
        try job.move(to: terminal, at: date(5), summary: summary)
        #expect(job.job.summary == summary)
        guard terminal == .completedWithErrors || terminal == .failed else { return }
        try job.move(to: .queued, at: date(6), summary: summary)  // Retry
        #expect(job.job.summary == nil)
    }

    @Test func retryPutsAFailedItemBackWithItsDetails() throws {
        var job = newJob()
        var item = newItem(1, of: job, size: 10)
        job.add(item)
        try job.update(&item) { $0.state = .running }
        var details = ItemDetails(item)
        details.tempName = FileName(raw: Data("t".utf8))
        details.step = .copied
        details.sourceSnapshot = Snapshot(size: 10, modified: nil, etag: nil)
        details.resultPath = try VFSPath.root.appending("r")
        details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .keepBoth)
        item.apply(details)
        item.attempts = 5
        try job.update(&item) { $0.bytesDone = 4 }
        try job.fail(&item, with: .timedOut)
        #expect(job.job.counters.itemsFailed == 1)

        try job.retry(&item)
        #expect(item.item.state == .pending)
        #expect(item.attempts == 0)
        #expect(item.item.lastError == .timedOut)
        #expect(ItemDetails(item) == details)
        #expect(job.job.counters == recount([item], expansionComplete: false))
    }

    @Test(arguments: JobItem.State.allCases.filter { $0 != .failed })
    func onlyAFailedItemIsRetried(state: JobItem.State) {
        var job = newJob()
        var item = newItem(1, of: job, size: 10, state: state)
        item.attempts = 2
        job.add(item)
        let jobBefore = job
        let itemBefore = item
        #expect(throws: TransitionError.item(from: state, to: .pending)) { try job.retry(&item) }
        #expect(job == jobBefore)
        #expect(item == itemBefore)
    }

    @Test func anItemThatIsDoneLosesItsLastError() throws {
        var job = newJob()
        var item = newItem(1, of: job, size: 10)
        job.add(item)
        try job.update(&item) { $0.state = .running }
        try job.update(&item) { $0.lastError = .connectionLost }
        #expect(item.item.lastError == .connectionLost)
        try job.update(&item) { $0.state = .done }
        #expect(item.item.lastError == nil)
    }

    @Test func countersMatchARecountUnderAnyAcceptedSequence() throws {
        var takenItemArrows: Set<String> = []
        var takenJobArrows: Set<String> = []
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

            func changeBytes(_ context: Comment) {
                let index = Int.random(in: items.indices, using: &random)
                // The size changes when the source did and the item starts again.
                let size = Bool.random(using: &random) ? items[index].item.size : .random(in: 0...1000, using: &random)
                let bytes = UInt64.random(in: 0...size, using: &random)
                let before = job.job.counters.bytesDone
                #expect(throws: Never.self, context) {
                    try job.update(&items[index]) {
                        $0.size = size
                        $0.bytesDone = bytes
                    }
                }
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
                    #expect(throws: Never.self, context) { try job.update(&items[index]) { $0.state = to } }
                    try #require(items[index].item.state == to, context)
                    takenItemArrows.insert("\(from) > \(to)")
                case 2:
                    changeBytes(context)
                case 3:
                    let from = job.job.state
                    let exits = from.nextStates.sorted { $0.rawValue < $1.rawValue }.filter {
                        !$0.isTerminal || $0 == .cancelled || job.job.counters.pendingDecisions == 0
                    }
                    guard let to = exits.randomElement(using: &random) else {
                        changeBytes(context)
                        break
                    }
                    #expect(throws: Never.self, context) { try job.move(to: to, at: date(TimeInterval(step))) }
                    try #require(job.job.state == to, context)
                    takenJobArrows.insert("\(from) > \(to)")
                default:
                    job.finishExpansion()
                    expansionComplete = true
                }

                try #require(
                    job.job.counters == recount(items, expansionComplete: expansionComplete), context)
            }
        }

        // The sequences reached everything that they are meant to prove.
        #expect(takenItemArrows == Set(drawnItemArrows.map { "\($0.from) > \($0.to)" }))
        #expect(takenJobArrows == Set(drawnJobArrows.map { "\($0.from) > \($0.to)" }))
        #expect(bytesWentDown)
        #expect(addedFailed)
    }
}
