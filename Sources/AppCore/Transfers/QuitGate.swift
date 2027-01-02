import Diagnostics
import EngineClient
import EngineProtocol
import Observation

/// Decides whether the app may quit (transfers.md section 16). Only active jobs hold it up, and the engine is told to
/// shut down only when the quit can no longer be cancelled.
@MainActor @Observable public final class QuitGate {
    /// `later`: `onReply` gives the answer.
    public enum Answer: Sendable { case now, later }
    public enum Choice: Sendable { case whenTransfersFinish, now, cancel }

    public struct Question: Equatable, Sendable {
        /// Follows the queue. 0 when the jobs have ended while the question was open.
        public let activeJobs: Int
    }

    private static let shutdownLimit = Duration.seconds(5)
    /// Of `beforeShutdown`: the end of the queue must not wait for it.
    private static let preparationLimit = Duration.seconds(1)

    /// Set while the user has to choose.
    public private(set) var question: Question?
    /// Quit When Transfers Finish was chosen.
    public private(set) var isWaitingToQuit = false
    /// Answers the termination that `shouldTerminate` answered with `later`.
    @ObservationIgnored public var onReply: ((Bool) -> Void)?
    /// Starts a termination. It is called in a task of the main actor. `NSApplication.terminate` must not run inside
    /// that: it waits there for the reply, and no other task of the main actor runs meanwhile, so none could reply.
    @ObservationIgnored public var onTerminate: (() -> Void)?
    @ObservationIgnored public var onHideWindows: (() -> Void)?
    /// While the app waits to quit, a transfer needs a decision or the queue is out of reach. Or the user no longer
    /// wants to quit.
    @ObservationIgnored public var onBringForward: (() -> Void)?
    /// Called once, when the quit can no longer be cancelled.
    @ObservationIgnored public var onEnding: (() -> Void)?
    /// What the engine has to do before it is told to shut down, which it is after 1 s in any case.
    @ObservationIgnored public var beforeShutdown: (() async -> Void)?

    @ObservationIgnored private let transfers: TransferQueueModel
    @ObservationIgnored private let engine: JobEngine
    /// Ask about their changes first.
    @ObservationIgnored private let edits: RemoteEditRegistry?
    @ObservationIgnored private var isAskingAboutEdits = false
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let log = Log(.appCore)
    /// The quit can no longer be cancelled.
    @ObservationIgnored private var isEnding = false
    /// `onEnding` has been called.
    @ObservationIgnored private var hasAnnouncedEnding = false
    @ObservationIgnored private var hasReplied = false
    /// Calls `onTerminate`, or has done so since the last choice.
    @ObservationIgnored private var terminating: Task<Void, Never>?
    /// The jobs that needed a decision when the queue last changed while the app waited.
    @ObservationIgnored private var needingDecision: Set<JobID> = []
    /// Likewise whether the queue was out of reach.
    @ObservationIgnored private var wasOutOfReach = false

    public init(
        transfers: TransferQueueModel, engine: JobEngine, edits: RemoteEditRegistry? = nil,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.transfers = transfers
        self.engine = engine
        self.edits = edits
        self.clock = clock
        transfers.observe(self) { [weak self] _ in self?.queueChanged() }
    }

    public func shouldTerminate() -> Answer {
        if isEnding || question != nil || isAskingAboutEdits { return .later }
        if let edits, edits.asksBeforeQuit {
            isAskingAboutEdits = true
            Task {
                let goesOn = await edits.prepareToQuit()
                isAskingAboutEdits = false
                if !goesOn {
                    cancel()
                } else if shouldTerminate() == .now {
                    onReply?(true)
                }
            }
            return .later
        }
        let jobs = activeJobs
        if jobs > 0 {
            question = Question(activeJobs: jobs)
            return .later
        }
        isWaitingToQuit = false
        guard hasSession else {
            edits?.removeDiscarded()
            announceEnding()
            return .now
        }
        end()
        return .later
    }

    public func choose(_ choice: Choice) {
        guard question != nil else { return }
        question = nil
        switch choice {
        case .now: end()
        case .cancel: cancel()
        case .whenTransfersFinish:
            isWaitingToQuit = true
            terminating?.cancel()
            terminating = nil
            needingDecision = []
            wasOutOfReach = false
            onReply?(false)
            onHideWindows?()
            queueChanged()
        }
    }

    private func cancel() {
        let wasWaiting = isWaitingToQuit
        isWaitingToQuit = false
        edits?.quitWasCancelled()
        onReply?(false)
        if wasWaiting { onBringForward?() }
    }

    /// Nothing can finish them while the engine is stopped.
    private var activeJobs: Int { engine.status() == .stopped ? 0 : transfers.count(.active) }

    /// Without one a request would launch the engine.
    private var hasSession: Bool {
        switch engine.status() {
        case .idle, .interrupted, .stopped: false
        case .starting, .waiting, .running: true
        }
    }

    private func queueChanged() {
        if question != nil {
            let new = Question(activeJobs: activeJobs)
            if new != question { question = new }
            return
        }
        guard isWaitingToQuit, !isEnding else { return }
        let needing = Set(transfers.jobsNeedingDecision)
        let isOutOfReach = transfers.isOutOfReach
        let isNew = !needing.isSubset(of: needingDecision) || isOutOfReach && !wasOutOfReach
        (needingDecision, wasOutOfReach) = (needing, isOutOfReach)
        if isNew { onBringForward?() }
        if activeJobs == 0 { terminateSoon() }
    }

    private func terminateSoon() {
        guard terminating == nil else { return }
        terminating = Task {
            guard !Task.isCancelled else { return }
            // Much can have happened since.
            guard isWaitingToQuit, !isEnding, question == nil, activeJobs == 0 else {
                terminating = nil
                return
            }
            onTerminate?()
        }
    }

    private func announceEnding() {
        guard !hasAnnouncedEnding else { return }
        hasAnnouncedEnding = true
        onEnding?()
    }

    private func end() {
        isEnding = true
        announceEnding()
        guard hasSession else {
            edits?.removeDiscarded()
            Task { reply() }
            return
        }
        let limit = Task {
            try? await clock.sleep(for: Self.shutdownLimit)
            guard !Task.isCancelled, !hasReplied else { return }
            log.warning("The engine did not shut down in time")
            reply()
        }
        Task {
            await prepare()
            // Whatever it answers, the app quits.
            _ = try? await engine.send(.prepareShutdown)
            limit.cancel()
            reply()
        }
    }

    private func prepare() async {
        guard let beforeShutdown else { return }
        let (ends, end) = AsyncStream.makeStream(of: Never.self)
        Task {
            await beforeShutdown()
            end.finish()
        }
        let limit = Task {
            try? await clock.sleep(for: Self.preparationLimit)
            end.finish()
        }
        for await _ in ends {}
        limit.cancel()
    }

    private func reply() {
        guard !hasReplied else { return }
        hasReplied = true
        onReply?(true)
    }
}
