import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import Observation
import VFS

/// The value of a sync window.
public struct SyncSessionID: Codable, Hashable, Sendable {
    private let id: UUID

    public init() { id = UUID() }
}

/// One sync window: setup, comparison and preview (ui.md section 9.3). A sync never runs without the preview.
@MainActor @Observable public final class SyncSessionModel {
    public enum Phase: Equatable, Sendable {
        case setup
        case connecting(ConnectionID)
        case comparing
        case failed(VFSError)
        case preview
        case submitting
        case submitted(JobID)
    }

    /// For `connect`: nobody knows the connection any more. It is an error of the sides that use it.
    package static let unknownServer = VFSError.other(
        domain: "AppCore", code: 1, message: "The server is no longer in Connections.")
    /// The comparison of a folder with itself or with one in it.
    package static let intoItself = VFSError.unsupported(operation: "syncIntoItself")
    /// How old a preview can be before the folders count as changed.
    private static let previewAge = Duration.seconds(600)

    public let id: SyncSessionID
    /// The preset that it was opened from or saved as.
    public internal(set) var presetID: UUID?
    public var setup: SyncSetup {
        didSet { setupChanged(from: oldValue) }
    }
    public private(set) var phase = Phase.setup
    /// Why a folder cannot be read.
    public private(set) var setupErrors: [SyncSide: VFSError] = [:]
    /// No entry while they are not known.
    public private(set) var capabilities: [SyncSide: Capabilities] = [:]
    public private(set) var itemsCompared = 0
    /// Below both folders.
    public private(set) var currentPath: VFSPath?
    public private(set) var plan: SyncPlan?
    public private(set) var preview: SyncPreview?
    /// The folders may have changed since the comparison. Run stays possible: the engine looks at each item again.
    public private(set) var mayHaveChanged = false
    /// Why the preview could not be read to its end, or why Run failed.
    public private(set) var problem: VFSError?

    @ObservationIgnored private let transfers: TransferQueueModel
    @ObservationIgnored private let connections: ConnectionStates
    @ObservationIgnored private let connect: @MainActor (ConnectionID) async throws -> Void
    @ObservationIgnored private let readCapabilities: @Sendable (Location) async throws -> Capabilities
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let log = Log(.appCore)
    /// The comparison, up to the last page of its plan.
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Raised when `work` no longer counts, so that what still comes of it is dropped.
    @ObservationIgnored private var round = 0
    @ObservationIgnored private var aging: Task<Void, Never>?
    /// The plan that the engine keeps until it is discarded. One that has become a job is gone.
    @ObservationIgnored private var keptPlan: SyncPlanID?
    @ObservationIgnored private var isClosed = false
    /// The sides whose connection is connected, or that need none.
    @ObservationIgnored private var connected: Set<SyncSide> = []
    /// The question for capabilities that counts, for each side.
    @ObservationIgnored private var questions: [SyncSide: Int] = [:]

    /// `connect` connects a server, throws `unknownServer` for one that is not known, and ends when its task is cancelled.
    /// A window of a preset starts at the comparison.
    package init(
        id: SyncSessionID = SyncSessionID(), setup: SyncSetup, presetID: UUID? = nil, startsComparing: Bool = false,
        transfers: TransferQueueModel, connections: ConnectionStates,
        connect: @escaping @MainActor (ConnectionID) async throws -> Void,
        capabilities: @escaping @Sendable (Location) async throws -> Capabilities,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.id = id
        self.setup = setup
        self.presetID = presetID
        self.transfers = transfers
        self.connections = connections
        self.connect = connect
        readCapabilities = capabilities
        self.clock = clock
        connected = connectedNow
        for side in connected { askCapabilities(of: side) }
        followConnections()
        if startsComparing { compare() }
    }

    // MARK: - What the sides can do

    /// Both sides are known and have a checksum in common.
    public var canCompareByChecksum: Bool {
        guard let left = capabilities[.left], let right = capabilities[.right] else { return false }
        return !left.checksums.isDisjoint(with: right.checksums)
    }

    /// Known sides that cannot keep the modification time of a file.
    public var sidesWithoutTimes: [SyncSide] {
        SyncSide.allCases.filter { side in
            capabilities[side].map { !$0.setModified && !$0.setModifiedOnWrite } ?? false
        }
    }

    /// Whether what a sync deletes there goes to the Trash. False while that is not known.
    public func movesDeletionsToTrash(on side: SyncSide) -> Bool {
        setup[side].fileSystem == .local && setup.trashLocalDeletions && capabilities[side]?.trash == true
    }

    private func setupChanged(from old: SyncSetup) {
        let moved = SyncSide.allCases.filter { setup[$0] != old[$0] }
        guard !moved.isEmpty else { return }
        // It is about both folders.
        setupErrors = setupErrors.filter { $0.value != Self.intoItself }
        connected = connectedNow
        for side in moved {
            setupErrors[side] = nil
            capabilities[side] = nil
            askCapabilities(of: side)
        }
    }

    /// What is known stays until the answer.
    private func askCapabilities(of side: SyncSide) {
        let question = questions[side, default: 0] + 1
        questions[side] = question
        guard connected.contains(side) else { return }
        Task { [weak self, readCapabilities, location = setup[side]] in
            guard let answer = try? await readCapabilities(location), let self, questions[side] == question else {
                return
            }
            capabilities[side] = answer
        }
    }

    // MARK: - Connections

    /// While comparing: a server that is being connected again.
    public var reconnecting: ConnectionID? {
        guard phase == .comparing else { return nil }
        return SyncSide.allCases.lazy.compactMap { self.setup[$0].fileSystem.connectionID }.first {
            if case .reconnecting = connections.states[$0] { true } else { false }
        }
    }

    private var connectedNow: Set<SyncSide> {
        Set(SyncSide.allCases.filter { connections.isConnected(setup[$0].fileSystem) })
    }

    /// Looks before each change, where the one before it has taken effect, and once more after the last one. So a
    /// connection that is lost and back in one step is noticed too.
    private func followConnections() {
        track(for: self) {
            _ = connections.states
        } onChange: { session in
            session.followConnections()
            session.connectionsChanged()
            Task { [weak session] in session?.connectionsChanged() }
        }
    }

    private func connectionsChanged() {
        let now = connectedNow
        if keptPlan != nil, !now.isSuperset(of: connected) { mayHaveChanged = true }
        let new = now.subtracting(connected)
        connected = now
        for side in new { askCapabilities(of: side) }
    }

    // MARK: - Comparing

    /// Compare, Compare Again and Try Again.
    public func compare() {
        guard !isClosed, phase != .submitting else { return }
        dropComparison()
        setupErrors = [:]
        itemsCompared = 0
        currentPath = nil
        phase = .comparing
        let (round, spec) = (round, setup.spec)
        work = Task { await compare(spec, round) }
    }

    /// Ends the comparison and returns to the setup.
    public func stop() {
        switch phase {
        case .connecting, .comparing: back()
        case .setup, .failed, .preview, .submitting, .submitted: break
        }
    }

    /// To the setup.
    public func back() {
        guard !isClosed, phase != .submitting else { return }
        dropComparison()
        phase = .setup
    }

    /// The window has closed. A submit that is under way goes on.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        if phase != .submitting { dropComparison() }
    }

    private func dropComparison() {
        round += 1
        // The engine stops the comparison when the stream ends.
        work?.cancel()
        work = nil
        aging?.cancel()
        aging = nil
        discardPlan()
        plan = nil
        preview = nil
        problem = nil
        mayHaveChanged = false
    }

    private func discardPlan() {
        if let keptPlan { discard(keptPlan) }
        keptPlan = nil
    }

    private func discard(_ plan: SyncPlanID) {
        // A plan that stays all the same goes with the session of the engine.
        Task { [transfers] in try? await transfers.discardSyncPlan(plan) }
    }

    private func compare(_ spec: SyncSpec, _ round: Int) async {
        guard round == self.round else { return }
        for side in SyncSide.allCases {
            guard let server = setup[side].fileSystem.connectionID,
                !connections.isConnected(setup[side].fileSystem)
            else { continue }
            phase = .connecting(server)
            do {
                try await connect(server)
            } catch {
                return comparisonFailed(error, server: server, round)
            }
            guard round == self.round else { return }
        }
        phase = .comparing

        var plan: SyncPlan?
        do {
            for try await update in transfers.syncCompare(spec) {
                switch update {
                case .progress(let progress):
                    guard round == self.round else { break }
                    itemsCompared = progress.itemsCompared
                    currentPath = progress.currentPath
                case .plan(let new): plan = new
                }
            }
            if plan == nil { throw TransferQueueModel.wrongReply }
        } catch {
            // With a plan it does not matter how the stream ends.
            if plan == nil { return comparisonFailed(error, server: nil, round) }
        }
        guard let plan else { return }
        // It has crossed Stop or the end of the window.
        guard round == self.round else { return discard(plan.id) }
        await show(plan, round)
    }

    private func comparisonFailed(_ error: any Error, server: ConnectionID?, _ round: Int) {
        guard round == self.round else { return }
        let error = TransferQueueModel.vfsError(error)
        // The user has cancelled the question for a password, or disconnected.
        guard error != .cancelled else {
            phase = .setup
            return
        }
        log.warning("A comparison of two folders has failed: \(.public(error.logName))")
        let sides: [SyncSide]
        if error == Self.unknownServer {
            sides = SyncSide.allCases.filter { setup[$0].fileSystem.connectionID == server }
        } else if error == Self.intoItself {
            sides = [.right]
        } else {
            let roots = SyncSide.allCases.filter { setup[$0].path == error.itemPath }
            sides = roots.count == 1 ? roots : []
        }
        guard !sides.isEmpty else {
            phase = .failed(error)
            return
        }
        for side in sides { setupErrors[side] = error }
        phase = .setup
    }

    private func show(_ plan: SyncPlan, _ round: Int) async {
        keptPlan = plan.id
        self.plan = plan
        let preview = SyncPreview(spec: plan.spec)
        self.preview = preview
        mayHaveChanged = plan.reconnectedDuringCompare
        phase = .preview
        aging = Task { [weak self, clock] in
            try? await clock.sleep(for: Self.previewAge)
            if !Task.isCancelled { self?.mayHaveChanged = true }
        }
        do {
            var pages: [[SyncPlanEntry]] = []
            var hasMore = true
            while hasMore {
                let page = try await transfers.syncPlanPage(plan.id, page: pages.count)
                guard round == self.round else { return }
                pages.append(page.entries)
                hasMore = page.hasMore
            }
            let tree = await SyncTree.make(pages)
            guard round == self.round else { return }
            preview.take(tree)
        } catch {
            guard round == self.round else { return }
            let error = TransferQueueModel.vfsError(error)
            log.warning("Cannot read the plan of a sync: \(.public(error.logName))")
            problem = error
        }
    }

    // MARK: - Running

    public var canRun: Bool {
        guard !isClosed, phase == .preview, let preview else { return false }
        return preview.isComplete && preview.actionCount > 0
    }

    /// The job, once Run has succeeded and its row is in the queue.
    public var job: TransferJob? {
        if case .submitted(let id) = phase { transfers.job(id) } else { nil }
    }

    /// Submits the plan with the user's changes as one job.
    public func run() {
        guard canRun, let plan, let preview else { return }
        problem = nil
        phase = .submitting
        let spec = JobSpec(
            operation: .syncExecution(plan: plan.id, overrides: preview.overrides), conflictPolicy: .skip,
            origin: .sync)
        Task {
            do {
                let job = try await transfers.submit(spec)
                // The engine has no plan any more.
                keptPlan = nil
                aging?.cancel()
                phase = .submitted(job)
            } catch {
                if isClosed {
                    dropComparison()
                } else {
                    problem = TransferQueueModel.vfsError(error)
                    phase = .preview
                }
            }
        }
    }
}

extension VFSError {
    /// The item that the error is about, if it says so.
    fileprivate var itemPath: VFSPath? {
        switch self {
        case .notFound(let path), .alreadyExists(let path), .permissionDenied(let path), .notADirectory(let path),
            .isADirectory(let path), .directoryNotEmpty(let path):
            path
        case .insufficientSpace, .quotaExceeded, .nameInvalid, .readOnly, .unsupported, .authenticationFailed,
            .hostKeyRejected, .certificateRejected, .connectionLost, .timedOut, .serverBusy, .hostNotFound,
            .connectionRefused, .cancelled, .protocolViolation, .other:
            nil
        }
    }
}
