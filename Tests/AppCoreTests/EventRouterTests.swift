import AppCore
import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
@MainActor
struct Unit_App_EventRouter {
    private final class Receiver: JobEventReceiver {
        var events: [EngineEvent] = []
        var jobs: Set<JobID> = []

        func receive(_ event: EngineEvent) { events.append(event) }
        func hasJob(_ id: JobID) -> Bool { jobs.contains(id) }
    }

    /// What the router must do with an event: the name of the property whose model gets it.
    struct Route: Sendable, CustomTestStringConvertible {
        let event: EngineEvent
        let receiver: String

        var testDescription: String { receiver + ": " + String("\(event)".prefix { $0 != "(" }) }
    }

    nonisolated private static let id = UUID()
    nonisolated private static let counters = JobCounters(
        expansionComplete: true, itemsTotal: 1, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 1,
        bytesDone: 0, pendingDecisions: 0)

    nonisolated static let jobRoutes = [
        Route(
            event: .jobProgress(
                JobProgress(
                    jobID: id, bytesDone: 1, bytesTotal: 2, itemsDone: 3, itemsTotal: 4, totalsAreEstimates: true,
                    bytesPerSecond: nil, secondsLeft: nil, runningItems: [])),
            receiver: "jobs"),
        Route(
            event: .jobStateChanged(
                JobStateChange(
                    jobID: id, state: .running, pauseReason: nil, counters: counters, changedDirectories: [],
                    summary: nil)),
            receiver: "jobs"),
        Route(
            event: .conflictRaised(
                Conflict(jobID: id, itemID: 7, kind: .fileExists, source: nil, destination: nil, remaining: 2)),
            receiver: "jobs"),
    ]
    nonisolated static let otherRoutes = [
        Route(event: .queueProblem(.journalUnavailable(.timedOut)), receiver: "jobs"),
        Route(event: .requestCancelled(id), receiver: "prompts"),
        Route(
            event: .logLine(LogLine(date: .now, level: .warning, category: .engineService, segments: [])),
            receiver: "activityLog"),
        Route(
            event: .measureTreeProgress(
                MeasureTreeProgress(requestID: id, size: TreeSize(bytes: 1, items: 1, unreadableDirectories: 0))),
            receiver: "folderSizes"),
        Route(
            event: .syncCompareProgress(SyncCompareProgress(requestID: id, itemsCompared: 3, currentPath: .root)),
            receiver: "sync"),
        Route(event: .certificatePinIsStale(id), receiver: "certificatePins"),
    ]

    private let receivers: [String: Receiver]
    private let router: EngineEventRouter
    private let connections = ConnectionStates()
    private let tabs = Tabs()
    private let log = Recorder<Log.Line>()

    /// The listings that the router sees.
    private final class Tabs {
        var listings: [(fileSystem: FileSystemID, listing: ListingModel)] = []
    }

    init() {
        let names = ["jobs", "prompts", "activityLog", "folderSizes", "sync", "certificatePins"]
        receivers = Dictionary(uniqueKeysWithValues: names.map { ($0, Receiver()) })
        router = EngineEventRouter(connections: connections) { [tabs] in tabs.listings }
        router.log = Log(.appCore) { [log] in log.append($0) }
        router.jobs = receivers["jobs"]
        router.prompts = receivers["prompts"]
        router.activityLog = receivers["activityLog"]
        router.folderSizes = receivers["folderSizes"]
        router.sync = receivers["sync"]
        router.certificatePins = receivers["certificatePins"]
        receivers["jobs"]?.jobs = [Self.id]
    }

    // MARK: One model for each event

    @Test(arguments: jobRoutes + otherRoutes)
    func anEventReachesExactlyOneModel(_ route: Route) {
        router.receive(.event(route.event))
        for (name, receiver) in receivers {
            #expect(receiver.events == (name == route.receiver ? [route.event] : []), "\(name)")
        }
        #expect(connections.states.isEmpty && connections.notices.isEmpty)
        #expect(log.values.isEmpty)
    }

    @Test func connectionEventsReachOnlyTheConnectionStates() {
        connections.add(Self.id)
        router.receive(.event(.connectionNotice(ConnectionNotice(connection: Self.id, text: "Touch your key"))))
        #expect(connections.states == [Self.id: .connecting])
        #expect(connections.notices == [Self.id: "Touch your key"])

        router.receive(change(Self.id, to: .connected))
        #expect(connections.states == [Self.id: .connected])
        #expect(connections.notices.isEmpty)
        #expect(received.isEmpty)
    }

    // MARK: Dropped events

    @Test(arguments: jobRoutes)
    func anEventOfAnUnknownJobIsDropped(_ route: Route) {
        receivers["jobs"]?.jobs = [UUID()]
        router.receive(.event(route.event))
        #expect(received.isEmpty)
    }

    @Test func eventsOfAnUnknownConnectionAreDropped() async throws {
        let listing = try await loadedListing(on: .connection(Self.id))
        connections.add(Self.id)
        connections.remove(Self.id)
        router.receive(change(Self.id, to: .disconnected(.idle)))
        router.receive(.event(.connectionNotice(ConnectionNotice(connection: Self.id, text: "Touch your key"))))
        #expect(connections.states.isEmpty && connections.notices.isEmpty)
        #expect(listing.state == .loaded)
    }

    @Test(arguments: jobRoutes + otherRoutes)
    func anEventWithoutItsModelIsDropped(_ route: Route) {
        router.jobs = nil
        router.prompts = nil
        router.activityLog = nil
        router.folderSizes = nil
        router.sync = nil
        router.certificatePins = nil
        router.receive(.event(route.event))
        #expect(received.isEmpty)
        #expect(!log.values.contains { $0.level != .debug })
    }

    @Test func anUnknownEventIsLoggedWithItsNameAndDropped() throws {
        router.receive(.event(.unknown(name: "newEvent")))
        #expect(received.isEmpty)
        #expect(log.values.count == 1)
        let line = try #require(log.values.first)
        #expect(line.level == .warning)
        #expect("\(line.segments)".contains("newEvent"))
    }

    // MARK: Panes

    @Test func aConnectionStateReachesTheListingsOfThatConnectionOnly() async throws {
        let other = ConnectionID()
        let archive = FileSystemID.archive(container: Location(fileSystem: .connection(Self.id), path: .root))
        let same = try await loadedListing(on: .connection(Self.id))
        let inside = try await loadedListing(on: archive)
        let another = try await loadedListing(on: .connection(other))
        let local = try await loadedListing(on: .local)
        connections.add(Self.id)
        connections.add(other)

        router.receive(change(Self.id, to: .disconnected(.idle)))
        #expect(same.state == .disconnected(.idle))
        #expect(inside.state == .disconnected(.idle))
        #expect(another.state == .loaded)
        #expect(local.state == .loaded)
        #expect(connections.states == [Self.id: .disconnected(.idle), other: .connecting])
    }

    @Test(arguments: [EngineStatus.interrupted, .stopped])
    func theEndOfTheEngineDisconnectsEverythingButLocalFolders(_ status: EngineStatus) async throws {
        let container = Location(fileSystem: .local, path: .root)
        let remote = try await loadedListing(on: .connection(Self.id))
        let archive = try await loadedListing(on: .archive(container: container))
        let local = try await loadedListing(on: .local)
        connections.add(Self.id)
        router.receive(change(Self.id, to: .connected))

        router.receive(.status(status))
        #expect(connections.engine == status)
        #expect(connections.states == [Self.id: .disconnected(.engineRestarted)])
        #expect(remote.state == .disconnected(.engineRestarted))
        #expect(archive.state == .disconnected(.engineRestarted))
        #expect(local.state == .loaded)
        #expect(remote.entries.count == 1, "The rows stay")
    }

    @Test(arguments: [EngineStatus.idle, .starting, .waiting, .running(HelloReply(processID: 1))])
    func anyOtherStatusLeavesTheConnections(_ status: EngineStatus) {
        connections.add(Self.id)
        router.receive(change(Self.id, to: .connected))
        router.receive(.status(status))
        #expect(connections.states == [Self.id: .connected])
        #expect(connections.isWaitingForService == (status == .waiting))
    }

    @Test func runReadsUntilTheEndOfTheUpdates() async {
        let (updates, sink) = AsyncStream.makeStream(of: EngineUpdate.self)
        sink.yield(.status(.waiting))
        sink.yield(.event(.requestCancelled(Self.id)))
        sink.finish()
        await router.run(updates)
        #expect(connections.isWaitingForService)
        #expect(receivers["prompts"]?.events == [.requestCancelled(Self.id)])
    }

    // MARK: Helpers

    private var received: [EngineEvent] { receivers.values.flatMap(\.events) }

    private func change(_ connection: ConnectionID, to state: ConnectionState) -> EngineUpdate {
        .event(.connectionStateChanged(ConnectionStateChange(connection: connection, state: state)))
    }

    /// The listing of an open tab, with one file.
    private func loadedListing(on id: FileSystemID) async throws -> ListingModel {
        let fileSystem = InMemoryFileSystem(id: id)
        try await fileSystem.createDirectory(VFSPath.root.appending("folder"))
        let listing = ListingModel()
        let changes = listing.changes
        listing.list(.root, on: fileSystem)
        for await update in changes where update.state == .loaded { break }
        tabs.listings.append((id, listing))
        return listing
    }
}
