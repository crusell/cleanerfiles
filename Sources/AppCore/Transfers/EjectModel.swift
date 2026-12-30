import Diagnostics
import EngineProtocol
import Foundation
import Observation
import VFS

/// Ejects volumes for all windows (local-files.md section 12). An eject starts only when no job uses the volume; jobs
/// that do are cancelled only if the user says so.
@MainActor @Observable public final class EjectModel {
    public enum Prompt: Equatable, Sendable {
        case cancelTransfers(volume: String, jobs: Int)
        /// The volume is busy.
        case inUse(volume: String)
        case failed(volume: String, VFSError)
    }

    private struct Attempt {
        let volume: VFSPath
        let name: String
        let window: WindowID
    }

    /// At most one, for the window that asked. The next one comes when this one has been answered.
    public var prompt: (window: WindowID, prompt: Prompt)? {
        prompts.first.map { ($0.attempt.window, $0.prompt) }
    }
    /// `jobs`: those that `cancelTransfers` is about.
    private var prompts: [(attempt: Attempt, prompt: Prompt, jobs: [JobID])] = []
    /// From `eject` until the volume is ejected or the user gives up.
    @ObservationIgnored private var underWay: Set<VFSPath> = []
    /// Attempts that wait for the end of the jobs that they have cancelled.
    @ObservationIgnored private var waiting: [(attempt: Attempt, jobs: [JobID])] = []
    @ObservationIgnored private var closedWindows: Set<WindowID> = []

    @ObservationIgnored private let transfers: TransferQueueModel?
    @ObservationIgnored private let leave: @MainActor (VFSPath) -> Void
    @ObservationIgnored private let ejectVolume: @Sendable (VFSPath) async throws -> Void
    @ObservationIgnored private let log = Log(.appCore)

    /// `leave` takes every tab off a volume.
    public init(
        transfers: TransferQueueModel?, leave: @escaping @MainActor (VFSPath) -> Void,
        eject: @escaping @Sendable (VFSPath) async throws -> Void
    ) {
        self.transfers = transfers
        self.leave = leave
        ejectVolume = eject
        transfers?.observe(self) { [weak self] _ in self?.queueChanged() }
    }

    /// `volume` is the mount point. Does nothing while an eject of the same volume is under way.
    public func eject(_ volume: VFSPath, name: String, from window: WindowID) {
        guard underWay.insert(volume).inserted else { return }
        closedWindows.remove(window)
        begin(Attempt(volume: volume, name: name, window: window))
    }

    /// Cancels the transfers and ejects, or tries again.
    public func confirm() {
        guard !prompts.isEmpty else { return }
        let (attempt, prompt, jobs) = prompts.removeFirst()
        guard case .cancelTransfers = prompt, let transfers else { return begin(attempt) }
        Task {
            // Only the engine can end them, so it is launched again, as Try Again in the panel would.
            if transfers.problems.contains(.engineStopped) { await transfers.reopenQueue() }
            waiting.append((attempt, jobs))
            let refusal = await transfers.cancel(jobs.filter(isUnfinished))
            // The jobs go on, so nothing would end the wait.
            if let refusal, jobs.contains(where: isUnfinished),
                let index = waiting.firstIndex(where: { $0.attempt.volume == attempt.volume })
            {
                waiting.remove(at: index)
                show(.failed(volume: attempt.name, refusal), for: attempt)
            }
            queueChanged()
        }
    }

    public func dismiss() {
        guard !prompts.isEmpty else { return }
        underWay.remove(prompts.removeFirst().attempt.volume)
    }

    /// Nobody can answer its prompts any more. An eject that runs goes on.
    func windowClosed(_ window: WindowID) {
        closedWindows.insert(window)
        for (attempt, _, _) in prompts where attempt.window == window { underWay.remove(attempt.volume) }
        prompts.removeAll { $0.attempt.window == window }
    }

    private func begin(_ attempt: Attempt) {
        let folder = Location(fileSystem: .local, path: attempt.volume)
        let jobs = transfers?.order.filter { isUnfinished($0) && transfers?.job($0)?.uses(folder) == true } ?? []
        guard jobs.isEmpty else {
            return show(.cancelTransfers(volume: attempt.name, jobs: jobs.count), for: attempt, jobs)
        }
        leave(attempt.volume)
        Task {
            do {
                try await ejectVolume(attempt.volume)
                underWay.remove(attempt.volume)
            } catch {
                log.warning("Cannot eject a volume: \(.public(String(reflecting: type(of: error))))")
                if case VFSError.other("POSIX", Int(EBUSY), _) = error {
                    show(.inUse(volume: attempt.name), for: attempt)
                } else {
                    let error = error as? VFSError
                    show(.failed(volume: attempt.name, error ?? .unsupported(operation: "eject")), for: attempt)
                }
            }
        }
    }

    private func show(_ prompt: Prompt, for attempt: Attempt, _ jobs: [JobID] = []) {
        if closedWindows.contains(attempt.window) {
            underWay.remove(attempt.volume)
        } else {
            prompts.append((attempt, prompt, jobs))
        }
    }

    private func isUnfinished(_ id: JobID) -> Bool { transfers?.job(id)?.job.state.isTerminal == false }

    private func queueChanged() {
        let attempts = waiting
        waiting = []
        for (attempt, jobs) in attempts {
            if !jobs.contains(where: isUnfinished) {
                begin(attempt)
            } else if transfers?.isWaitingForEngine == true {
                // Nobody knows whether the engine has got the request before it went.
                show(.failed(volume: attempt.name, .connectionLost), for: attempt)
            } else if let error = transfers?.problems.lazy.compactMap(\.journalError).first {
                // Nothing ends the jobs any more.
                show(.failed(volume: attempt.name, error), for: attempt)
            } else {
                waiting.append((attempt, jobs))
            }
        }
    }
}
