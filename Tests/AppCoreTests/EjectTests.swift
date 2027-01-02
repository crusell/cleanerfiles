import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore

/// Volumes that are ejected only in the test.
private final class Volumes: Sendable {
    /// "leave" and "eject" with the mount point, in order.
    let calls = Recorder<String>()
    private let errors = Mutex<[any Error]>([])

    func fail(with error: any Error) { errors.withLock { $0.append(error) } }

    func eject(_ volume: VFSPath) throws {
        calls.append("eject " + volume.typed)
        let error = errors.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        if let error { throw error }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_Eject {
    private let engine = JobEngineDouble()
    private let transfers: TransferQueueModel
    private let volumes = Volumes()
    private let model: EjectModel
    private let usb: VFSPath
    private let window = UUID()
    private let ejected = ["leave /Volumes/USB", "eject /Volumes/USB"]
    private let busy = VFSError.other(domain: "POSIX", code: Int(EBUSY), message: "")

    init() throws {
        usb = try path("Volumes", "USB")
        transfers = TransferQueueModel(engine: engine.engine)
        model = EjectModel(
            transfers: transfers, leave: { [volumes] in volumes.calls.append("leave " + $0.typed) },
            eject: { [volumes] in try volumes.eject($0) })
    }

    private func onVolume(_ id: JobID, _ state: JobState) throws -> Job {
        transferJob(
            id, state,
            .copy(
                sources: [SourceRef(location: try location("a", "x"))],
                destinationDirectory: try location("Volumes", "USB", "folder")))
    }

    private func eject() { model.eject(usb, name: "USB", from: window) }

    @Test("A volume that no job uses is ejected at once")
    func unused() async throws {
        let done = UUID()
        try await transfers.load(
            [
                try onVolume(done, .completed),
                transferJob(UUID(), .running, .trash(targets: [try location("Volumes", "USB 2", "x")])),
            ], from: engine)
        eject()
        eject()
        try await engine.settle()
        #expect(model.prompt == nil)
        #expect(volumes.calls.values == ejected, "The second one does nothing")
        eject()
        try await engine.settle()
        #expect(volumes.calls.values == ejected + ejected, "The first one is over")
    }

    @Test("A running sync with its left or its right folder on the volume is asked about", arguments: [true, false])
    func sync(onTheLeft: Bool) async throws {
        var job = transferJob(UUID(), .running, .syncExecution(plan: SyncPlanID(), overrides: []))
        let folders = [try location("Volumes", "USB", "a"), try location("b")]
        job.syncFolders = onTheLeft ? folders : folders.reversed()
        try await transfers.load([job], from: engine)
        eject()
        #expect(model.prompt?.prompt == .cancelTransfers(volume: "USB", jobs: 1))
        try await engine.settle()
        #expect(volumes.calls.values.isEmpty)
    }

    @Test("A running sync elsewhere, or one whose folders are not known, is not asked about")
    func syncElsewhere() async throws {
        var elsewhere = transferJob(UUID(), .running, .syncExecution(plan: SyncPlanID(), overrides: []))
        elsewhere.syncFolders = [try location("a"), try location("Volumes", "USB 2")]
        try await transfers.load(
            [elsewhere, transferJob(UUID(), .running, .syncExecution(plan: SyncPlanID(), overrides: []))],
            from: engine)
        eject()
        try await engine.settle()
        #expect(model.prompt == nil && volumes.calls.values == ejected)
    }

    @Test("An active or paused job is asked about first, and Cancel leaves the job and the volume alone")
    func cancelQuestion() async throws {
        let (running, paused) = (UUID(), UUID())
        try await transfers.load([try onVolume(running, .running), try onVolume(paused, .paused)], from: engine)
        eject()
        eject()
        #expect(model.prompt?.window == window)
        #expect(model.prompt?.prompt == .cancelTransfers(volume: "USB", jobs: 2))
        model.dismiss()
        #expect(model.prompt == nil)
        try await engine.settle()
        #expect(volumes.calls.values.isEmpty)
        #expect(engine.requests == [.listJobs])
        eject()
        #expect(model.prompt != nil, "It can be asked for again")
    }

    @Test("Nothing is ejected before the cancelled jobs have ended")
    func confirmQuestion() async throws {
        let (one, two) = (UUID(), UUID())
        try await transfers.load([try onVolume(one, .running), try onVolume(two, .paused)], from: engine)
        eject()
        model.confirm()
        #expect(model.prompt == nil)
        try await engine.next(.cancel(one)).reply(.done)
        try await engine.next(.cancel(two)).reply(.done)
        #expect(transfers.receive(transferChange(one, .cancelled, revision: 1)))
        eject()
        try await engine.settle()
        #expect(volumes.calls.values.isEmpty && model.prompt == nil)
        #expect(transfers.receive(transferChange(two, .cancelled, revision: 2)))
        try await engine.settle()
        #expect(volumes.calls.values == ejected)
    }

    @Test("A job that has begun meanwhile is asked about too, and is not cancelled unasked")
    func newJob() async throws {
        let (old, new) = (UUID(), UUID())
        try await transfers.load([try onVolume(old, .running)], from: engine)
        eject()
        try await transfers.load([try onVolume(old, .running), try onVolume(new, .running)], from: engine)
        model.confirm()
        try await engine.next(.cancel(old)).reply(.done)
        #expect(transfers.receive(transferChange(old, .cancelled, revision: 1)))
        #expect(model.prompt?.prompt == .cancelTransfers(volume: "USB", jobs: 1))
        try await engine.settle()
        #expect(volumes.calls.values.isEmpty && !engine.requests.contains(.cancel(new)))
    }

    @Test("Jobs that have ended while the question was open need no request")
    func endedMeanwhile() async throws {
        let id = UUID()
        try await transfers.load([try onVolume(id, .running)], from: engine)
        eject()
        #expect(transfers.receive(transferChange(id, .completed, revision: 1)))
        #expect(model.prompt != nil)
        model.confirm()
        try await engine.settle()
        #expect(volumes.calls.values == ejected && engine.requests == [.listJobs])
    }

    @Test("If the engine goes before the jobs have ended, the eject fails and can be tried again")
    func engineGone() async throws {
        let id = UUID()
        try await transfers.load([try onVolume(id, .running)], from: engine)
        eject()
        model.confirm()
        try await engine.next(.cancel(id)).fail(.connectionLost)
        engine.status = .stopped
        transfers.engineChanged(to: .stopped)
        try await engine.settle()
        #expect(model.prompt?.prompt == .failed(volume: "USB", .connectionLost))
        #expect(volumes.calls.values.isEmpty)
        model.confirm()
        #expect(model.prompt?.prompt == .cancelTransfers(volume: "USB", jobs: 1))

        // Only the engine can end the job, so it is launched again.
        model.confirm()
        try await engine.next(.listJobs).reply(.jobs([try onVolume(id, .paused)]))
        #expect(engine.relaunches == 1)
        engine.status = JobEngineDouble.running
        transfers.engineChanged(to: JobEngineDouble.running)
        try await engine.next(.listJobs).reply(.jobs([try onVolume(id, .paused)]))
        try await engine.next(.cancel(id)).reply(.done)
        #expect(transfers.receive(transferChange(id, .cancelled, revision: 1)))
        try await engine.settle()
        #expect(model.prompt == nil && volumes.calls.values == ejected)
    }

    @Test("If the engine will not cancel a job, the eject fails and can be tried again")
    func refusedCancel() async throws {
        let refusal = VFSError.other(domain: "EngineService", code: 1, message: "")
        let id = UUID()
        try await transfers.load([try onVolume(id, .running)], from: engine)
        eject()
        model.confirm()
        try await engine.next(.cancel(id)).fail(refusal)
        try await until { model.prompt != nil }
        #expect(model.prompt?.prompt == .failed(volume: "USB", refusal))
        // The job has nothing to do with this eject any more.
        #expect(transfers.receive(transferChange(id, .completed, revision: 1)))
        try await engine.settle()
        #expect(volumes.calls.values.isEmpty)
        model.confirm()
        try await engine.settle()
        #expect(model.prompt == nil && volumes.calls.values == ejected)
    }

    @Test("If the queue halts before the jobs have ended, the eject fails and can be tried again")
    func haltedQueue() async throws {
        let id = UUID()
        try await transfers.load([try onVolume(id, .running)], from: engine)
        eject()
        model.confirm()
        try await engine.next(.cancel(id)).reply(.done)
        try await engine.settle()
        #expect(model.prompt == nil)
        _ = transfers.receive(.queueProblem(.journalUnavailable(.insufficientSpace)))
        #expect(model.prompt?.prompt == .failed(volume: "USB", .insufficientSpace))
        #expect(volumes.calls.values.isEmpty)
        model.confirm()
        #expect(model.prompt?.prompt == .cancelTransfers(volume: "USB", jobs: 1))
    }

    @Test("A job that has left the queue meanwhile does not stop the eject")
    func goneJob() async throws {
        let id = UUID()
        try await transfers.load([try onVolume(id, .running)], from: engine)
        eject()
        model.confirm()
        try await engine.next(.cancel(id)).fail(.other(domain: "EngineService", code: 2, message: ""))
        try await engine.next(.listJobs).reply(.jobs([]))
        try await engine.settle()
        #expect(model.prompt == nil && volumes.calls.values == ejected)
    }

    @Test("A volume in use gives the alert, and Try Again ejects it once it is free")
    func inUse() async throws {
        volumes.fail(with: busy)
        volumes.fail(with: busy)
        eject()
        try await until { model.prompt != nil }
        #expect(model.prompt?.prompt == .inUse(volume: "USB"))
        model.confirm()
        try await until { model.prompt != nil }
        #expect(model.prompt?.prompt == .inUse(volume: "USB"))
        model.confirm()
        try await engine.settle()
        #expect(model.prompt == nil)
        #expect(volumes.calls.values == ejected + ejected + ejected)
    }

    @Test("Try Again begins with the check for jobs")
    func tryAgainChecks() async throws {
        volumes.fail(with: busy)
        eject()
        try await until { model.prompt != nil }
        try await transfers.load([try onVolume(UUID(), .queued)], from: engine)
        model.confirm()
        #expect(model.prompt?.prompt == .cancelTransfers(volume: "USB", jobs: 1))
        #expect(volumes.calls.values == ejected)
    }

    @Test("Any other failure is told, one prompt at a time")
    func otherFailure() async throws {
        let id = UUID()
        volumes.fail(with: VFSError.permissionDenied(usb))
        try await transfers.load(
            [transferJob(id, .running, .trash(targets: [try location("Volumes", "B", "x")]))], from: engine)
        eject()
        try await until { model.prompt != nil }
        let other = UUID()
        model.eject(try path("Volumes", "B"), name: "B", from: other)
        #expect(model.prompt?.prompt == .failed(volume: "USB", .permissionDenied(usb)))
        model.dismiss()
        #expect(model.prompt?.window == other)
        #expect(model.prompt?.prompt == .cancelTransfers(volume: "B", jobs: 1))
    }

    @Test("A window that has closed leaves no prompt behind")
    func closedWindow() async throws {
        volumes.fail(with: busy)
        eject()
        try await until { model.prompt != nil }
        model.windowClosed(window)
        #expect(model.prompt == nil)

        volumes.fail(with: busy)
        eject()
        model.windowClosed(window)
        try await engine.settle()
        #expect(volumes.calls.values == ejected + ejected)
        #expect(model.prompt == nil)
        eject()
        try await engine.settle()
        #expect(volumes.calls.values.count == 6)
    }

    @Test("Tabs on the volume in all windows go home before the eject, and the others stay")
    func tabsGoHome() async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in [["home"], ["Volumes"], ["Volumes", "USB"], ["Volumes", "USB", "in"], ["Volumes", "USB 2"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        let atEject = Recorder<[String]>()
        let shown = Recorder<@MainActor @Sendable () -> [String]>()
        let services = testServices(
            files, home: try path("home"), eject: { _ in atEject.append(await shown.values[0]()) })
        let windows = MainWindows(arguments: [], services: services, transfers: transfers) { _ in }
        let (first, second) = (windows.window(UUID()), windows.window(UUID()))
        #expect(first.eject === second.eject)
        #expect(first.model.transfers === transfers)
        let tab = first.model.panes.first.currentTab
        tab.navigate(to: try location("Volumes", "USB", "in"))
        first.model.panes.first.addTab(TabModel(location: try location("Volumes", "USB 2")))
        second.model.panes.second.currentTab.navigate(to: try location("Volumes", "USB"))
        let remote = try location("Volumes", "USB", in: .connection(UUID()))
        second.model.panes.first.addTab(TabModel(location: remote))
        let tabs: [TabModel] = [first, second].flatMap { $0.model.panes.first.tabs + $0.model.panes.second.tabs }
        #expect(windows.openListings.count == 6)
        #expect(windows.openListings.count { $0.fileSystem == remote.fileSystem } == 1)
        shown.append { tabs.map(\.location.path.typed) }

        first.eject.eject(usb, name: "USB", from: first.model.id)
        try await waitUntil { !atEject.values.isEmpty }
        #expect(Set(atEject.values[0]) == ["/home", "/Volumes/USB 2", "/Volumes/USB"])
        #expect(atEject.values[0].count { $0 == "/Volumes/USB" } == 1, "Only the one on a server")
        #expect(second.model.panes.first.currentTab.location == remote)
    }
}
