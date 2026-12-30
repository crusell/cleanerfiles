import EngineClient
import EngineProtocol
import Foundation
import Synchronization
import VFS

@testable import AppCore

/// An engine that answers `listJobs` from given values and records everything else.
final class FakeEngine: Sendable {
    private struct State {
        var jobs: [Job] = []
        var listError: VFSError?
        var status = EngineStatus.idle
        var requests: [Request] = []
        var renewals = 0
        var relaunches = 0
    }

    private let state = Mutex(State())

    var jobs: [Job] {
        get { state.withLock { $0.jobs } }
        set { state.withLock { $0.jobs = newValue } }
    }

    var listError: VFSError? {
        get { state.withLock { $0.listError } }
        set { state.withLock { $0.listError = newValue } }
    }

    var status: EngineStatus {
        get { state.withLock { $0.status } }
        set { state.withLock { $0.status = newValue } }
    }

    /// Every request, `listJobs` too.
    var requests: [Request] { state.withLock { $0.requests } }
    var renewals: Int { state.withLock { $0.renewals } }
    var relaunches: Int { state.withLock { $0.relaunches } }

    var engine: JobEngine {
        JobEngine(
            send: { [self] request in
                try state.withLock { state in
                    state.requests.append(request)
                    guard case .listJobs = request else { return .done }
                    if let error = state.listError { throw error }
                    return .jobs(state.jobs)
                }
            }, status: { [self] in status }, renewSession: { [self] in state.withLock { $0.renewals += 1 } },
            allowRelaunch: { [self] in state.withLock { $0.relaunches += 1 } })
    }

    /// A queue that has read these jobs.
    @MainActor func model(_ jobs: [Job]) async -> TransferQueueModel {
        self.jobs = jobs
        let model = TransferQueueModel(engine: engine)
        await model.load()
        return model
    }
}

enum TransferSamples {
    static func location(_ path: String, on fileSystem: FileSystemID = .local) -> Location {
        let names = path.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
        return Location(fileSystem: fileSystem, path: try! VFSPath(components: names))
    }

    static func job(_ name: String, _ state: JobState, decisions: Int = 0, id: JobID = JobID()) -> Job {
        let counters = JobCounters(
            expansionComplete: true, itemsTotal: 1, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0,
            bytesTotal: 100, bytesDone: 40, pendingDecisions: decisions)
        let spec = JobSpec(
            operation: .copy(
                sources: [SourceRef(location: location("Users/a/\(name)"))],
                destinationDirectory: location("srv/upload")))
        return Job(
            id: id, spec: spec, priorityClass: .user, queuePosition: 0, groupID: nil, state: state,
            pauseReason: state == .paused ? .user : nil, counters: counters,
            createdAt: Date(timeIntervalSince1970: 0), startedAt: nil, finishedAt: nil, summary: nil)
    }
}
