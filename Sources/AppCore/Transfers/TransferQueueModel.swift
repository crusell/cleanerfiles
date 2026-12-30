import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import Observation
import VFS

/// The app-wide mirror of the engine's queue (ui.md section 9.1). Its rows change only with events and with replies to
/// `listJobs`; a command changes nothing here. The status of the engine takes away progress that is no longer true.
///
/// Events and replies come by different ways, so either can be the older one. Where both describe a job, `revision`
/// decides. A reply without the job has none. Then it counts whether the request was sent after the event.
@MainActor @Observable public final class TransferQueueModel: EngineEventReceiver {
    /// Queue order, only jobs with `showInQueue`.
    public private(set) var order: [JobID] = []
    public private(set) var totals = TransferTotals()
    /// The totals without speed and time, with the fraction in whole percent. For a view that shows no more than that and
    /// need not be made again with every progress event.
    public private(set) var coarseTotals = TransferTotals()
    public private(set) var problems: [TransferProblem] = []
    /// The engine has gone; rows that are not terminal show as Waiting.
    public private(set) var isWaitingForEngine = false
    public private(set) var hasLoaded = false
    /// The directories of every `jobStateChanged`, whatever else becomes of the event. Not called for an empty list.
    @ObservationIgnored public var onDirectoriesChanged: (([Location]) -> Void)?

    private var rows: [JobID: TransferJob] = [:]
    private var lists = TransferLists()
    @ObservationIgnored private var sums = TransferSums()
    /// How many jobs have been looked at to keep the totals up to date. For tests.
    @ObservationIgnored package private(set) var visitedJobs = 0

    /// For tests.
    @ObservationIgnored package var log = Log(.appCore)
    @ObservationIgnored private let engine: JobEngine
    @ObservationIgnored private let now: @Sendable () -> Date

    private struct Observer {
        weak var owner: AnyObject?
        let handler: @MainActor (TransferChange) -> Void
    }
    @ObservationIgnored private var observers: [Observer] = []

    // MARK: Which is newer

    /// Of the newest event or reply of each row. Empty when a session begins: a new process counts from the start.
    @ObservationIgnored private var revisions: [JobID: UInt64] = [:]
    /// The number of the last request sent when the last event of a job came. That event is older than every request
    /// with a higher number.
    @ObservationIgnored private var eventMarks: [JobID: Int] = [:]
    /// Jobs with `showInQueue` false.
    @ObservationIgnored private var hidden: Set<JobID> = []
    /// Removed jobs. What still comes of them is old.
    @ObservationIgnored private var gone: Set<JobID> = []

    /// What came of a job that no reply has had yet.
    private struct Unknown {
        var change: JobStateChange?
        var questions: [Question] = []
    }
    @ObservationIgnored private var unknown: [JobID: Unknown] = [:]

    private struct Question {
        let item: JobItemID
        let kind: ConflictKind
    }
    /// The open ones of each row, the newest last.
    @ObservationIgnored private var questions: [JobID: [Question]] = [:]

    // MARK: listJobs

    private enum Cause {
        case event
        /// The user, or a new state of the engine.
        case other
    }
    /// At most one request runs.
    @ObservationIgnored private var listing: Task<Void, Never>?
    /// What asked while the request was under way.
    @ObservationIgnored private var again: Cause?
    @ObservationIgnored private var sentRequests = 0
    /// Counts the sessions of the engine.
    @ObservationIgnored private var session = 0
    /// The last request failed although the engine was there. Events do not ask again then.
    @ObservationIgnored private var isListBlocked = false

    // MARK: Items

    private struct Items {
        var items: [JobItem]
        var pages: Int
        var hasMore: Bool
    }
    private var items: [JobID: Items] = [:]
    /// The request for items that counts, for each job. The reply to any other one is stale.
    @ObservationIgnored private var itemRequests: [JobID: Int] = [:]
    @ObservationIgnored private var lastItemRequest = 0

    public init(engine: JobEngine, now: @escaping @Sendable () -> Date = { Date() }) {
        self.engine = engine
        self.now = now
    }

    // MARK: - Reading

    public func job(_ id: JobID) -> TransferJob? { rows[id] }

    public func jobs(_ filter: TransferFilter) -> [JobID] {
        switch filter {
        case .all: order
        case .active: lists.active
        case .failed: lists.failed
        case .done: lists.done
        }
    }

    public func count(_ filter: TransferFilter) -> Int { jobs(filter).count }

    /// A paused job is in none of the other lists.
    public var pausedCount: Int { order.count - lists.active.count - finishedCount }
    /// Whatever the end was.
    public var finishedCount: Int { lists.failed.count + lists.done.count }

    /// Every job that waits for an answer.
    var jobsNeedingDecision: [JobID] { lists.needsDecision }
    /// Whether any job waits for an answer. Unlike `relevant` it does not change with the progress.
    public var needsDecision: Bool { !lists.needsDecision.isEmpty }

    /// At most five: those that need a decision, then active ones, then failed ones.
    public var relevant: [TransferJob] {
        let limit = 5
        var ids = Array(lists.needsDecision.prefix(limit))
        // Those already taken are fewer than five, so this looks at ten at most.
        ids += lists.active.lazy.filter { [ids] in !ids.contains($0) }.prefix(limit - ids.count)
        ids += lists.failed.prefix(limit - ids.count)
        return ids.compactMap { rows[$0] }
    }

    /// Nil until loaded.
    public func items(of job: JobID) -> (items: [JobItem], hasMore: Bool)? {
        items[job].map { ($0.items, $0.hasMore) }
    }

    /// `owner` is held weakly.
    public func observe(_ owner: AnyObject, _ handler: @escaping @MainActor (TransferChange) -> Void) {
        observers.append(Observer(owner: owner, handler: handler))
    }

    private func notify(_ change: TransferChange) {
        observers.removeAll { $0.owner == nil }
        for observer in observers { observer.handler(change) }
    }

    // MARK: - Events

    public func receive(_ event: EngineEvent) -> Bool {
        switch event {
        case .jobStateChanged(let change):
            // Before any check: the folders have changed, whatever the model knows of the job.
            let hasDirectories = !change.changedDirectories.isEmpty
            if hasDirectories { onDirectoriesChanged?(change.changedDirectories) }
            return receive(change) || hasDirectories
        case .jobProgress(let progress): return receive(progress)
        case .conflictRaised(let conflict): return receive(conflict)
        case .queueProblem(let problem):
            log.warning("The engine reports a problem of the transfer queue")
            switch problem {
            case .journalReplaced(let old): record(.journalReplaced(oldJournal: old))
            case .journalUnavailable(let error):
                problems.removeAll { $0.isSameKind(as: .listUnavailable(error)) }  // this one says more
                record(.journalUnavailable(error))
            case .cacheUnavailable(let error): record(.cacheUnavailable(error))
            }
            return true
        default: return false
        }
    }

    private func receive(_ change: JobStateChange) -> Bool {
        let id = change.jobID
        guard rows[id] != nil else {
            return receiveUnknown(id) { unknown in
                if let known = unknown.change, change.revision <= known.revision { return }
                unknown.change = change
            }
        }
        if let known = revisions[id], change.revision <= known { return false }
        revisions[id] = change.revision
        eventMarks[id] = sentRequests
        if change.counters.pendingDecisions == 0 || change.state.isTerminal { questions[id] = nil }
        update(id) { row in
            apply(change, to: &row)
            row.question = questions[id]?.last?.kind
        }
        if change.state.isTerminal { reloadItems(of: id) }
        return true
    }

    private func apply(_ change: JobStateChange, to row: inout TransferJob) {
        // The event has no time. The next `listJobs` has the right one.
        if !change.state.isTerminal {
            row.job.finishedAt = nil
        } else if !row.job.state.isTerminal || row.job.finishedAt == nil {
            row.job.finishedAt = now()
        }
        row.job.state = change.state
        row.job.pauseReason = change.pauseReason
        row.job.counters = change.counters
        row.job.summary = change.summary
        row.job.revision = change.revision
        if change.state != .running { row.progress = nil }
    }

    private func receive(_ progress: JobProgress) -> Bool {
        let id = progress.jobID
        guard let row = rows[id] else { return receiveUnknown(id) { _ in } }
        guard row.job.state == .running else { return false }
        update(id) { $0.progress = progress }
        return true
    }

    private func receive(_ conflict: Conflict) -> Bool {
        let id = conflict.jobID
        let question = Question(item: conflict.itemID, kind: conflict.kind)
        guard let row = rows[id] else {
            return receiveUnknown(id) { Self.add(question, to: &$0.questions) }
        }
        guard !row.job.state.isTerminal else { return false }
        Self.add(question, to: &questions[id, default: []])
        update(id) { $0.question = question.kind }
        return true
    }

    private static func add(_ question: Question, to questions: inout [Question]) {
        questions.removeAll { $0.item == question.item }
        questions.append(question)
    }

    /// Keeps what came until a reply says what the job is, and asks for one. False if the job is known after all.
    private func receiveUnknown(_ id: JobID, _ keep: (inout Unknown) -> Void) -> Bool {
        guard !gone.contains(id), !hidden.contains(id) else { return false }
        keep(&unknown[id, default: Unknown()])
        eventMarks[id] = sentRequests
        ask(.event)
        return true
    }

    /// The only place where a row changes outside a reply. Its old part leaves the totals and the new one enters, so
    /// the cost does not depend on the number of jobs.
    private func update(_ id: JobID, _ body: (inout TransferJob) -> Void) {
        guard var row = rows[id] else { return }
        let kinds = TransferLists.Kinds(row)
        sums -= TransferSums(row)
        body(&row)
        sums += TransferSums(row)
        visitedJobs += 1
        rows[id] = row
        let newKinds = TransferLists.Kinds(row)
        if newKinds != kinds { lists.move(id, from: kinds, to: newKinds) }
        updateTotals()
        notify(.jobs([id]))
    }

    private func updateTotals() {
        let new = sums.totals(needsAttention: !lists.failed.isEmpty || needsDecision)
        if new != totals { totals = new }
        let coarse = TransferTotals(
            activeJobs: new.activeJobs, fraction: new.fraction.map { ($0 * 100).rounded(.down) / 100 },
            needsAttention: new.needsAttention)
        if coarse != coarseTotals { coarseTotals = coarse }
    }

    /// After a change of many rows.
    private func recount() {
        let all = order.compactMap { rows[$0] }
        sums = all.reduce(into: TransferSums()) { $0 += TransferSums($1) }
        visitedJobs += all.count
        lists = TransferLists(all)
        updateTotals()
    }

    // MARK: - The engine

    public func engineChanged(to status: EngineStatus) {
        if status != .stopped { problems.removeAll { $0 == .engineStopped } }
        switch status {
        case .idle, .waiting: break
        case .starting:
            // Before every event of the session. What is known may be of an earlier process, and `running` asks anew.
            session += 1
            revisions = [:]
            unknown = [:]
            // `hello` opens a halted queue again, and reports it if that fails.
            problems.removeAll(where: \.isJournalUnavailable)
        case .running:
            if isWaitingForEngine {
                isWaitingForEngine = false
                notifyUnfinished()
            }
            ask(.other)
        case .interrupted:
            loseEngine()
            // The request relaunches the engine. Without a first reply nobody knows whether there is work.
            if hasUnfinished || !hasLoaded { ask(.other) }
        case .stopped:
            loseEngine()
            record(.engineStopped)
        }
    }

    /// The queue has halted or cannot be read, so the end of a job may never be heard of.
    var isOutOfReach: Bool {
        problems.contains {
            switch $0 {
            case .journalUnavailable, .listUnavailable: true
            case .journalReplaced, .cacheUnavailable, .engineStopped: false
            }
        }
    }

    private var hasUnfinished: Bool { finishedCount < order.count }

    private func loseEngine() {
        isWaitingForEngine = true
        for id in order where rows[id]?.progress != nil { rows[id]?.progress = nil }
        recount()
        notifyUnfinished()
    }

    private func notifyUnfinished() {
        let ids = order.filter { rows[$0]?.job.state.isTerminal == false }
        if !ids.isEmpty { notify(.jobs(Set(ids))) }
    }

    /// Try Again.
    public func reopenQueue() async {
        if problems.contains(where: \.isJournalUnavailable) { engine.renewSession() }
        if problems.contains(.engineStopped) { engine.allowRelaunch() }
        await load()
    }

    public func dismiss(_ problem: TransferProblem) {
        problems.removeAll { $0 == problem }
    }

    private func record(_ problem: TransferProblem) {
        if let index = problems.firstIndex(where: problem.isSameKind) {
            if problems[index] != problem { problems[index] = problem }
        } else {
            problems.append(problem)
            notify(.problem)
        }
    }

    // MARK: - listJobs

    /// Returns when no request is under way any more. If the request began a session, `running` asks again.
    public func load() async {
        ask(.other)
        await listing?.value
    }

    private func ask(_ cause: Cause) {
        if cause == .event, isListBlocked { return }
        if listing == nil {
            listing = Task { await list() }
        } else if again != .other {
            again = cause
        }
    }

    private func list() async {
        repeat {
            // Whoever asked until now is served by this request.
            again = nil
            sentRequests += 1
            let (request, session) = (sentRequests, session)
            do {
                guard case .jobs(let jobs) = try await engine.send(.listJobs) else { throw Self.wrongReply }
                // A reply that a new session has overtaken may count its revisions like another process. `running` asks
                // again, or has done so.
                if session == self.session { take(jobs, from: request) }
            } catch {
                listFailed(Self.vfsError(error))
            }
        } while again != nil
        listing = nil
    }

    private func listFailed(_ error: VFSError) {
        if again == .event { again = nil }
        // The session has gone, which is no fault of the list. The next `running` asks again.
        guard error != .connectionLost, error != .cancelled else { return }
        switch engine.status() {
        // `idle`: the engine could not be launched or did not answer, and nothing launches it by itself.
        case .idle, .running: break
        case .starting, .waiting, .interrupted, .stopped: return
        }
        log.error("Cannot read the transfer queue: \(.public(error.logName))")
        isListBlocked = true
        if !problems.contains(where: \.isJournalUnavailable) { record(.listUnavailable(error)) }
    }

    /// `jobs` is in queue order.
    private func take(_ jobs: [Job], from request: Int) {
        var newOrder: [JobID] = []
        var newHidden: Set<JobID> = []
        var newRows: [JobID: TransferJob] = [:]
        var changed: Set<JobID> = []
        var ended: [JobID] = []
        for job in jobs {
            gone.remove(job.id)
            let early = unknown.removeValue(forKey: job.id)
            guard job.spec.showInQueue else {
                newHidden.insert(job.id)
                continue
            }
            let old = rows[job.id]
            let row = merge(job, into: old, early)
            newOrder.append(job.id)
            newRows[job.id] = row
            if !row.isSame(as: old) { changed.insert(job.id) }
            if row.job.state.isTerminal, old?.job.state.isTerminal == false { ended.append(job.id) }
        }
        // A job that the reply lacks has been removed, unless something came of it after the request had been sent. Only
        // the next reply can tell then.
        let kept = order.filter { newRows[$0] == nil && !newHidden.contains($0) && hasEvent(of: $0, since: request) }
        for id in kept {
            newOrder.append(id)
            newRows[id] = rows[id]
        }
        for id in rows.keys where newRows[id] == nil { forget(id) }
        gone.formUnion(hidden.subtracting(newHidden))
        for id in unknown.keys where !hasEvent(of: id, since: request) { forget(id) }
        if !kept.isEmpty || !unknown.isEmpty { again = again ?? .event }

        let isMoved = newOrder != order
        hidden = newHidden
        rows = newRows
        if isMoved { order = newOrder }
        hasLoaded = true
        isListBlocked = false
        problems.removeAll { if case .listUnavailable = $0 { true } else { false } }
        if isMoved || !changed.isEmpty { recount() }
        if isMoved { notify(.structure) }
        if !changed.isEmpty { notify(.jobs(changed)) }
        for id in ended { reloadItems(of: id) }
    }

    private func merge(_ job: Job, into old: TransferJob?, _ early: Unknown?) -> TransferJob {
        var row = TransferJob(job)
        row.progress = old?.progress
        if let old, let known = revisions[job.id], known > job.revision {
            row.job.state = old.job.state
            row.job.pauseReason = old.job.pauseReason
            row.job.counters = old.job.counters
            row.job.summary = old.job.summary
            row.job.finishedAt = old.job.finishedAt
            row.job.revision = known
        }
        if let change = early?.change, change.revision > job.revision { apply(change, to: &row) }
        if let early { questions[job.id] = early.questions }
        revisions[job.id] = row.job.revision
        if row.job.state != .running { row.progress = nil }
        if !row.needsDecision { questions[job.id] = nil }
        row.question = questions[job.id]?.last?.kind
        return row
    }

    private func hasEvent(of id: JobID, since request: Int) -> Bool { eventMarks[id, default: 0] >= request }

    private func forget(_ id: JobID) {
        gone.insert(id)
        unknown[id] = nil
        revisions[id] = nil
        eventMarks[id] = nil
        questions[id] = nil
        forgetItems(of: id)
    }

    // MARK: - Items

    /// The first page.
    public func loadItems(of job: JobID) async {
        guard rows[job] != nil else { return }
        await requestItems(of: job, page: 0, for: .other)
    }

    /// Nothing while another request for items of the job is under way.
    public func loadMoreItems(of job: JobID) async {
        guard let loaded = items[job], loaded.hasMore, itemRequests[job] == nil else { return }
        await requestItems(of: job, page: loaded.pages, for: .other)
    }

    /// The row was collapsed.
    public func forgetItems(of job: JobID) {
        itemRequests[job] = nil
        if items[job] != nil { items[job] = nil }
    }

    /// An item can have got a new id, so all pages are out of date. The old ones stay until the first page is there.
    private func reloadItems(of job: JobID) {
        guard items[job] != nil || itemRequests[job] != nil else { return }
        Task { await requestItems(of: job, page: 0, for: .event) }
    }

    private func requestItems(of job: JobID, page: Int, for cause: Cause) async {
        // Collapsed or removed since `reloadItems`.
        guard cause == .other || items[job] != nil || itemRequests[job] != nil else { return }
        lastItemRequest += 1
        let request = lastItemRequest
        itemRequests[job] = request
        do {
            guard case .jobItems(let new) = try await engine.send(.jobItems(job, page: page)) else {
                throw Self.wrongReply
            }
            guard itemRequests[job] == request else { return }
            itemRequests[job] = nil
            let before = page == 0 ? [] : items[job]?.items ?? []
            items[job] = Items(items: before + new.items, pages: page + 1, hasMore: new.hasMore)
            notify(.items(job))
        } catch {
            if itemRequests[job] == request { itemRequests[job] = nil }
            failed("jobItems", Self.vfsError(error), cause)
        }
    }

    // MARK: - Commands

    /// The row comes with the first event of the job or with the next reply. After `cancelled` the engine may have
    /// accepted the job all the same.
    @discardableResult public func submit(_ spec: JobSpec) async throws -> JobID {
        do {
            guard case .jobID(let id) = try await engine.send(.submit(spec)) else { throw Self.wrongReply }
            if rows[id] == nil, !hidden.contains(id), !gone.contains(id) { ask(.other) }
            return id
        } catch {
            failed("submit", Self.vfsError(error), .other)
            throw error
        }
    }

    public func pause(_ ids: [JobID]) async { await perform("pause", ids.map(Request.pause)) }
    public func resume(_ ids: [JobID]) async { await perform("resume", ids.map(Request.resume)) }

    /// Why the engine would not cancel one of them. Nil also for a job that is no longer in its queue: the next reply
    /// takes the row away.
    @discardableResult public func cancel(_ ids: [JobID]) async -> VFSError? {
        await perform("cancel", ids.map(Request.cancel)).first { !Self.isJobGone($0) }
    }

    public func retryFailed(_ id: JobID) async {
        if await perform("retryFailed", [.retryFailed(id)]).isEmpty { reloadItems(of: id) }
    }

    /// Nil means last.
    public func reorder(_ id: JobID, before: JobID?) async {
        // No event tells of the new order.
        if await perform("reorder", [.reorder(id, before: before)]).isEmpty { ask(.other) }
    }

    /// Terminal jobs only. The engine can leave some out, so the reply to `listJobs` decides which rows go.
    public func remove(_ ids: [JobID]) async {
        let ended = ids.filter { rows[$0]?.job.state.isTerminal == true }
        guard !ended.isEmpty else { return }
        if await perform("removeJobs", [.removeJobs(ended)]).isEmpty { ask(.other) }
    }

    /// The last job first, so that none starts only because one before it was paused.
    public func pauseAll() async {
        await pause(order.reversed().filter { rows[$0]?.canPause == true })
    }

    public func resumeAll() async { await resume(order.filter { rows[$0]?.job.state == .paused }) }

    /// Every terminal job.
    public func clearCompleted() async { await remove(order) }

    /// One after the other. The errors of those that failed.
    @discardableResult private func perform(_ name: StaticString, _ requests: [Request]) async -> [VFSError] {
        var errors: [VFSError] = []
        for request in requests {
            do {
                guard case .done = try await engine.send(request) else { throw Self.wrongReply }
            } catch {
                let error = Self.vfsError(error)
                failed(name, error, .other)
                errors.append(error)
                // The others would fail too.
                if error == .connectionLost || error == .cancelled { break }
            }
        }
        return errors
    }

    private func failed(_ name: StaticString, _ error: VFSError, _ cause: Cause) {
        log.warning("The engine refused \(.public("\(name)")): \(.public(error.logName))")
        if Self.isJobGone(error) { ask(cause) }
    }

    /// The job is no longer in the queue.
    private static func isJobGone(_ error: VFSError) -> Bool {
        if case .other("EngineService", 2, _) = error { true } else { false }
    }

    private static let wrongReply = VFSError.protocolViolation(detail: "A reply of the wrong type")

    private static func vfsError(_ error: any Error) -> VFSError {
        if let error = error as? VFSError { return error }
        if error is CancellationError { return .cancelled }
        return .other(domain: "AppCore", code: 0, message: "The request failed with an unexpected error.")
    }
}

extension TransferJob {
    /// The revision grows with every reply, also when nothing has changed.
    fileprivate func isSame(as other: TransferJob?) -> Bool {
        guard var other else { return false }
        other.job.revision = job.revision
        return self == other
    }
}

extension VFSError {
    /// The case without its values, which can be paths or text of a server.
    fileprivate var logName: String {
        if case .other(let domain, let code, _) = self { return "other \(domain) \(code)" }
        return Mirror(reflecting: self).children.first?.label ?? "\(self)"
    }
}
