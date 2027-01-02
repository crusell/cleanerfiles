import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SyncSession {
    private let engine = JobEngineDouble()
    private let transfers: TransferQueueModel
    private let connections = ConnectionStates()
    private let clock = ManualClock()
    private let connects = Connects()
    private let answers = Answers()
    private nonisolated static let server = ConnectionID()

    init() { transfers = TransferQueueModel(engine: engine.engine) }

    /// The calls of `connect`, each of which waits for its end.
    @MainActor private final class Connects {
        private(set) var calls: [ConnectionID] = []
        private(set) var cancelled = 0
        private var waiting: [CheckedContinuation<Void, any Error>] = []

        func connect(_ id: ConnectionID) async throws {
            calls.append(id)
            try await withCheckedThrowingContinuation { waiting.append($0) }
            if Task.isCancelled { cancelled += 1 }
        }

        func end(_ error: VFSError? = nil) async throws {
            try await until { !self.waiting.isEmpty }
            let call = waiting.removeFirst()
            if let error { call.resume(throwing: error) } else { call.resume() }
        }
    }

    /// What is known of each folder. One that is not in it gives an error.
    private final class Answers: Sendable {
        let known = Mutex<[Location: Capabilities]>([:])

        func capabilities(_ location: Location) throws -> Capabilities {
            guard let known = known.withLock({ $0[location] }) else { throw VFSError.timedOut }
            return known
        }
    }

    private func capabilities(
        checksums: Set<ChecksumAlgorithm> = [], times: Bool = true, trash: Bool = false
    ) -> Capabilities {
        Capabilities(
            caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: true,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: checksums,
            setModifiedOnWrite: times, setModified: false, posixPermissions: true, symlinks: true, trash: trash,
            freeSpace: true, maxConcurrentOperations: 4, readOnly: false, limited: false)
    }

    private func localSetup() throws -> SyncSetup {
        SyncSetup(left: try location("left"), right: try location("right"))
    }

    /// The right folder is on the server.
    private func serverSetup() throws -> SyncSetup {
        SyncSetup(left: try location("left"), right: try location("srv", in: .connection(Self.server)))
    }

    private func session(
        _ setup: SyncSetup? = nil, presetID: UUID? = nil, startsComparing: Bool = false
    ) throws -> SyncSessionModel {
        SyncSessionModel(
            setup: try setup ?? localSetup(), presetID: presetID, startsComparing: startsComparing,
            transfers: transfers, connections: connections, connect: { [connects] in try await connects.connect($0) },
            capabilities: { [answers] in try answers.capabilities($0) }, clock: clock)
    }

    private func plan(
        _ session: SyncSessionModel, reconnected: Bool = false, _ entries: [SyncPlanEntry] = entries
    ) -> SyncPlan {
        SyncPlan(
            id: SyncPlanID(), spec: session.setup.spec, createdAt: Date(timeIntervalSince1970: 0),
            reconnectedDuringCompare: reconnected, counts: .counting(entries))
    }

    private nonisolated static let entries = [
        syncEntry(0, "a", .leftOnly, left: .file, .copyToRight),
        syncEntry(1, "b", .leftNewer, left: .file, right: .file, .copyToRight),
    ]

    private func answerPage(
        of plan: SyncPlan, _ page: Int = 0, _ entries: [SyncPlanEntry] = entries, hasMore: Bool = false
    ) async throws {
        try await engine.next(.syncPlanPage(plan.id, page: page)).reply(
            .syncPlanPage(SyncPlanPage(entries: entries, hasMore: hasMore)))
    }

    /// Compares and waits for the whole preview.
    @discardableResult
    private func showPreview(_ session: SyncSessionModel, reconnected: Bool = false) async throws -> SyncPlan {
        session.compare()
        let plan = plan(session, reconnected: reconnected)
        try await engine.nextComparison().finish(plan)
        try await answerPage(of: plan)
        try await until { session.preview?.isComplete == true }
        return plan
    }

    private func change(_ state: ConnectionState) { #expect(connections.change(Self.server, to: state)) }

    private func addServer() {
        connections.add(Self.server)
        change(.connected)
    }

    private var cancels: Int {
        engine.requests.count { if case .cancelRequest = $0 { true } else { false } }
    }

    private func discards(_ plan: SyncPlan) -> Int { engine.requests.count { $0 == .discardSyncPlan(plan.id) } }

    // MARK: Setup

    @Test func theDefaultsAreThoseOfTheDesign() throws {
        let setup = try localSetup()
        #expect(
            setup.spec
                == SyncSpec(
                    left: try location("left"), right: try location("right"), mode: .oneWay, direction: .leftToRight,
                    compareBy: .sizeAndModified, exclude: [".DS_Store", ".git", "node_modules", "*.tmp"],
                    includeHidden: true, trashLocalDeletions: true, preserveModified: true))
    }

    @Test func theSpecHasEveryOptionAndThePatternsOneByOne() throws {
        var setup = try serverSetup()
        setup.mode = .mirror
        setup.direction = .rightToLeft
        setup.compareBy = .checksum
        setup.exclude = " *.log,,a b ,\tbuild/ , "
        setup.includeHidden = false
        setup.trashLocalDeletions = false
        setup.preserveModified = false
        let spec = SyncSpec(
            left: setup.left, right: setup.right, mode: .mirror, direction: .rightToLeft, compareBy: .checksum,
            exclude: ["*.log", "a b", "build/"], includeHidden: false, trashLocalDeletions: false,
            preserveModified: false)
        #expect(setup.spec == spec)
        #expect(SyncSetup(spec).spec == spec)
        setup.exclude = " "
        #expect(setup.spec.exclude.isEmpty)
    }

    @Test func whatTheSidesCanDoIsKnownOnceTheyHaveAnswered() async throws {
        let setup = try serverSetup()
        answers.known.withLock {
            $0[setup.left] = capabilities(checksums: [.md5, .sha256], trash: true)
            $0[setup.right] = capabilities(checksums: [.md5], times: false, trash: true)
        }
        let session = try session(setup)
        #expect(!session.canCompareByChecksum && session.sidesWithoutTimes.isEmpty)
        #expect(!session.movesDeletionsToTrash(on: .left), "Not known yet")
        try await until { session.capabilities[.left] != nil }
        #expect(session.capabilities[.right] == nil, "Its server is not connected")
        #expect(!session.canCompareByChecksum)

        addServer()
        try await until { session.capabilities[.right] != nil }
        #expect(session.canCompareByChecksum && session.sidesWithoutTimes == [.right])
        #expect(session.movesDeletionsToTrash(on: .left) && !session.movesDeletionsToTrash(on: .right))
        session.setup.trashLocalDeletions = false
        #expect(!session.movesDeletionsToTrash(on: .left))
    }

    @Test func anotherFolderForgetsWhatWasKnownOfTheOldOne() async throws {
        let setup = try localSetup()
        let other = try location("other")
        answers.known.withLock {
            $0[setup.left] = capabilities(trash: true)
            $0[setup.right] = capabilities()
        }
        let session = try session(setup)
        try await until { session.capabilities.count == 2 }
        session.setup.left = other
        #expect(session.capabilities[.left] == nil && session.capabilities[.right] != nil)
        try await engine.settle()
        #expect(session.capabilities[.left] == nil)
        session.setup.left = setup.left
        try await until { session.capabilities[.left] != nil }
    }

    // MARK: Comparing

    @Test func compareSendsTheSpecAndShowsHowFarItIs() async throws {
        let session = try session()
        session.compare()
        #expect(session.phase == .comparing)
        let comparison = try await engine.nextComparison()
        #expect(comparison.spec == session.setup.spec)
        let path = try VFSPath(components: [name("docs")])
        comparison.progress(12, path)
        try await until { session.itemsCompared == 12 }
        #expect(session.currentPath == path && session.preview == nil && !session.canRun)
        session.stop()
    }

    @Test func aServerThatIsNotConnectedIsConnectedFirst() async throws {
        let session = try session(serverSetup())
        session.compare()
        try await until { session.phase == .connecting(Self.server) }
        try await engine.settle()
        #expect(!engine.requests.contains(.syncCompare(session.setup.spec)))
        addServer()
        try await connects.end()
        _ = try await engine.nextComparison()
        #expect(session.phase == .comparing && connects.calls == [Self.server])
        session.close()
    }

    @Test func oneServerForBothSidesIsConnectedOnce() async throws {
        let file = FileSystemID.connection(Self.server)
        let session = try session(SyncSetup(left: location("a", in: file), right: location("b", in: file)))
        session.compare()
        try await until { !self.connects.calls.isEmpty }
        addServer()
        try await connects.end()
        _ = try await engine.nextComparison()
        #expect(connects.calls.count == 1)
        session.close()
    }

    @Test func stopEndsTheRunningStreamOnce() async throws {
        let session = try session()
        session.compare()
        let comparison = try await engine.nextComparison()
        comparison.progress(1)
        try await until { session.itemsCompared == 1 }
        session.stop()
        #expect(session.phase == .setup)
        try await until { self.engine.requests.contains(.cancelRequest(comparison.id)) }
        comparison.fail(.cancelled)
        try await engine.settle()
        #expect(cancels == 1 && session.phase == .setup && session.setupErrors.isEmpty)
    }

    @Test func aComparisonThatEndsByItselfIsNotCancelled() async throws {
        let session = try session()
        try await showPreview(session)
        session.compare()
        try await engine.nextComparison().fail(.timedOut)
        try await until { session.phase == .failed(.timedOut) }
        try await engine.settle()
        #expect(cancels == 0)
        session.close()
    }

    @Test func stopWhileTheServerConnectsComparesNothing() async throws {
        let session = try session(serverSetup())
        session.compare()
        try await until { !self.connects.calls.isEmpty }
        session.stop()
        #expect(session.phase == .setup)
        addServer()
        try await connects.end()
        try await until { self.connects.cancelled == 1 }
        try await engine.settle()
        #expect(session.phase == .setup && !engine.requests.contains(.syncCompare(session.setup.spec)))
    }

    /// The plan is there before the model hears that the stream has ended.
    @Test(arguments: ["stop", "close", "back"])
    func aPlanThatCrossesTheEndOfTheComparisonIsDiscarded(how: String) async throws {
        let session = try session()
        session.compare()
        let comparison = try await engine.nextComparison()
        let plan = plan(session)
        comparison.send(plan)
        try await engine.settle()
        #expect(session.phase == .comparing && session.plan == nil)
        switch how {
        case "stop": session.stop()
        case "close": session.close()
        default: session.back()
        }
        try await engine.next(.discardSyncPlan(plan.id)).reply(.done)
        try await engine.settle()
        #expect(session.plan == nil && session.preview == nil && discards(plan) == 1)
        #expect(!engine.requests.contains(.syncPlanPage(plan.id, page: 0)))
    }

    @Test func aSecondCompareTakesThePlaceOfTheFirst() async throws {
        let session = try session()
        session.compare()
        let first = try await engine.nextComparison()
        first.progress(5)
        try await until { session.itemsCompared == 5 }
        let old = plan(session)
        first.send(old)
        session.compare()
        #expect(session.itemsCompared == 0)
        let second = try await engine.nextComparison()
        try await engine.next(.discardSyncPlan(old.id)).reply(.done)
        #expect(session.phase == .comparing && session.plan == nil)
        let new = plan(session)
        second.finish(new)
        try await answerPage(of: new)
        try await until { session.canRun }
        #expect(session.plan == new && discards(new) == 0)
    }

    @Test func aConnectionThatFailsLateDoesNotChangeANewerComparison() async throws {
        let session = try session(serverSetup())
        session.compare()
        try await until { self.connects.calls.count == 1 }
        addServer()
        session.compare()
        _ = try await engine.nextComparison()
        try await connects.end(.connectionRefused)
        try await engine.settle()
        #expect(session.phase == .comparing)
        session.close()
    }

    @Test func aComparisonSaysWhichServerIsBeingConnectedAgain() async throws {
        let session = try session(serverSetup())
        addServer()
        #expect(session.reconnecting == nil)
        session.compare()
        _ = try await engine.nextComparison()
        #expect(session.reconnecting == nil)
        change(.reconnecting(attempt: 2))
        #expect(session.reconnecting == Self.server)
        session.stop()
        #expect(session.reconnecting == nil)
    }

    // MARK: Errors

    @Test func anErrorAboutOneOfTheFoldersIsShownInTheSetup() async throws {
        let session = try session()
        session.compare()
        let error = VFSError.permissionDenied(session.setup.right.path)
        try await engine.nextComparison().fail(error)
        try await until { session.phase == .setup }
        #expect(session.setupErrors == [.right: error])
        session.setup.left = try location("other")
        #expect(session.setupErrors == [.right: error])
        session.setup.right = try location("another")
        #expect(session.setupErrors.isEmpty)
    }

    @Test func anErrorThatCouldBeAboutEitherFolderIsOneOfTheComparison() async throws {
        let setup = SyncSetup(left: try location("www"), right: try location("www", in: .connection(Self.server)))
        addServer()
        let session = try session(setup)
        for error in [VFSError.notFound(setup.left.path), .timedOut, .permissionDenied(try location("x").path)] {
            session.compare()
            try await engine.nextComparison().fail(error)
            try await until { session.phase == .failed(error) }
            #expect(session.setupErrors.isEmpty)
        }
        session.back()
        #expect(session.phase == .setup)
    }

    @Test func aServerThatIsNotKnownAnyMoreIsAnErrorOfItsSide() async throws {
        let session = try session(serverSetup())
        session.compare()
        try await connects.end(SyncSessionModel.unknownServer)
        try await until { session.phase == .setup }
        #expect(session.setupErrors == [.right: SyncSessionModel.unknownServer])
        session.compare()
        #expect(session.setupErrors.isEmpty)
        try await connects.end(.hostNotFound("web"))
        try await until { session.phase == .failed(.hostNotFound("web")) }
    }

    @Test func oneFolderInTheOtherIsShownInTheSetupUntilEitherChanges() async throws {
        let session = try session()
        session.compare()
        try await engine.nextComparison().fail(SyncSessionModel.intoItself)
        try await until { session.phase == .setup }
        #expect(session.setupErrors == [.right: SyncSessionModel.intoItself])
        session.setup.left = try location("other")
        #expect(session.setupErrors.isEmpty)
    }

    @Test func aQuestionForAPasswordThatIsCancelledGoesBackToTheSetup() async throws {
        let session = try session(serverSetup())
        session.compare()
        try await connects.end(.cancelled)
        try await until { session.phase == .setup }
        #expect(session.setupErrors.isEmpty && session.problem == nil)
    }

    // MARK: Preview

    @Test func runIsImpossibleBeforeEveryPageIsThere() async throws {
        let session = try session()
        #expect(!session.canRun)
        session.run()
        session.compare()
        session.run()
        let plan = plan(session)
        try await engine.nextComparison().finish(plan)
        try await until { session.phase == .preview }
        #expect(session.preview?.isComplete == false && !session.canRun)
        try await answerPage(of: plan, 0, [Self.entries[0]], hasMore: true)
        try await until { self.engine.requests.contains(.syncPlanPage(plan.id, page: 1)) }
        #expect(session.preview?.rows.isEmpty == true && !session.canRun)
        session.run()
        try await answerPage(of: plan, 1, [Self.entries[1]])
        try await until { session.canRun }
        #expect(session.preview?.counts == plan.counts && session.preview?.rows.count == 2)
        #expect(!engine.requests.contains { if case .submit = $0 { true } else { false } })
    }

    @Test func runNeedsSomethingToDo() async throws {
        let session = try session()
        try await showPreview(session)
        let preview = try #require(session.preview)
        preview.setIncluded(false, for: [0, 1])
        #expect(!session.canRun)
        preview.setIncluded(true, for: [0])
        #expect(session.canRun)
    }

    @Test func aPageThatFailsIsAProblemThatCompareAgainEnds() async throws {
        let session = try session()
        session.compare()
        let plan = plan(session)
        try await engine.nextComparison().finish(plan)
        try await engine.next(.syncPlanPage(plan.id, page: 0)).fail(.connectionLost)
        try await until { session.problem == .connectionLost }
        #expect(session.phase == .preview && !session.canRun)
        try await showPreview(session)
        #expect(session.problem == nil && session.canRun && discards(plan) == 1)
    }

    @Test func backDiscardsThePlanAndAPageThatStillComesIsDropped() async throws {
        let session = try session()
        session.compare()
        let plan = plan(session)
        try await engine.nextComparison().finish(plan)
        let page = try await engine.next(.syncPlanPage(plan.id, page: 0))
        session.back()
        #expect(session.phase == .setup && session.plan == nil && session.preview == nil)
        page.reply(.syncPlanPage(SyncPlanPage(entries: Self.entries, hasMore: true)))
        try await until { discards(plan) == 1 }
        try await engine.settle()
        #expect(session.preview == nil && !engine.requests.contains(.syncPlanPage(plan.id, page: 1)))
    }

    // MARK: May have changed

    @Test func aPreviewOfTenMinutesMayBeOldAndCanStillRun() async throws {
        let session = try session()
        try await showPreview(session)
        await clock.waitForSleeper()
        clock.advance(by: .seconds(599))
        try await engine.settle()
        #expect(!session.mayHaveChanged)
        clock.advance(by: .seconds(1))
        try await until { session.mayHaveChanged }
        #expect(session.canRun)
        try await showPreview(session)
        #expect(!session.mayHaveChanged)
        session.close()
    }

    @Test func aReconnectDuringTheComparisonIsSaid() async throws {
        let session = try session()
        try await showPreview(session, reconnected: true)
        #expect(session.mayHaveChanged && session.canRun)
    }

    /// Also when it is back before anybody else has had a turn.
    @Test(arguments: [false, true])
    func aConnectionThatIsLostAfterTheComparisonIsSaid(isBackAtOnce: Bool) async throws {
        let session = try session(serverSetup())
        addServer()
        try await showPreview(session)
        try await engine.settle()
        #expect(!session.mayHaveChanged)
        change(.disconnected(.idle))
        if isBackAtOnce { change(.connected) }
        try await until { session.mayHaveChanged }
        #expect(session.canRun)
    }

    @Test func otherConnectionsDoNotMatter() async throws {
        let session = try session()
        addServer()
        try await showPreview(session)
        change(.reconnecting(attempt: 1))
        change(.connected)
        try await engine.settle()
        #expect(!session.mayHaveChanged)
    }

    // MARK: Running

    @Test func runSubmitsThePlanOnceWithTheChangesOfTheUser() async throws {
        let session = try session()
        let plan = try await showPreview(session)
        session.preview?.setAction(.copyToLeft, for: [1])
        #expect(session.plan == plan, "The plan itself stays as it is")
        session.run()
        #expect(session.phase == .submitting && !session.canRun)
        session.run()
        session.compare()
        session.back()
        let call = try await engine.nextSubmit()
        #expect(
            call.request
                == .submit(
                    JobSpec(
                        operation: .syncExecution(
                            plan: plan.id, overrides: [SyncOverride(entryIndex: 1, action: .copyToLeft)]),
                        conflictPolicy: .skip, origin: .sync)))
        let id = JobID()
        call.reply(.jobID(id))
        try await until { session.phase == .submitted(id) }
        #expect(session.job == nil)
        try await engine.next(.listJobs).reply(.jobs([transferJob(id, .running)]))
        try await until { session.job?.id == id }
        session.close()
        try await engine.settle()
        #expect(discards(plan) == 0, "The plan has become a job")
        #expect(engine.requests.count { if case .submit = $0 { true } else { false } } == 1)
    }

    @Test func aSubmitThatFailsGoesBackToThePreview() async throws {
        let session = try session()
        let plan = try await showPreview(session)
        session.run()
        try await engine.nextSubmit().fail(.timedOut)
        try await until { session.phase == .preview }
        #expect(session.problem == .timedOut && session.canRun && discards(plan) == 0)
        session.run()
        #expect(session.problem == nil)
        _ = try await engine.nextSubmit()
    }

    // MARK: Closing

    @Test func closingWithoutARunDiscardsThePlanOnce() async throws {
        let session = try session()
        let plan = try await showPreview(session)
        session.close()
        session.close()
        session.compare()
        session.run()
        try await engine.next(.discardSyncPlan(plan.id)).fail(.connectionLost)
        try await engine.settle()
        #expect(discards(plan) == 1)
        #expect(engine.requests.count { if case .syncCompare = $0 { true } else { false } } == 1)
    }

    @Test func closingEndsARunningComparison() async throws {
        let session = try session()
        session.compare()
        let comparison = try await engine.nextComparison()
        session.close()
        try await until { self.engine.requests.contains(.cancelRequest(comparison.id)) }
    }

    @Test(arguments: [false, true])
    func aSubmitGoesOnWhenTheWindowClosesAndItsPlanIsDiscardedOnlyIfItFails(fails: Bool) async throws {
        let session = try session()
        let plan = try await showPreview(session)
        session.run()
        let call = try await engine.nextSubmit()
        session.close()
        try await engine.settle()
        #expect(discards(plan) == 0)
        if fails { call.fail(.timedOut) } else { call.reply(.jobID(JobID())) }
        if fails { try await until { discards(plan) == 1 } }
        try await engine.settle()
        #expect(discards(plan) == (fails ? 1 : 0))
    }

    // MARK: Presets

    @Test func aPresetStartsAtTheComparisonAndStopsAtThePreview() async throws {
        let preset = UUID()
        let session = try session(presetID: preset, startsComparing: true)
        #expect(session.presetID == preset && session.phase == .comparing)
        let plan = plan(session)
        try await engine.nextComparison().finish(plan)
        try await answerPage(of: plan)
        try await until { session.canRun }
        try await engine.settle()
        #expect(session.phase == .preview)
        #expect(!engine.requests.contains { if case .submit = $0 { true } else { false } })
    }

    @Test func theIdentityOfAWindowSurvivesItsRestoration() throws {
        let id = SyncSessionID()
        #expect(try JSONDecoder().decode(SyncSessionID.self, from: JSONEncoder().encode(id)) == id)
        #expect(SyncSessionID() != id)
    }
}
