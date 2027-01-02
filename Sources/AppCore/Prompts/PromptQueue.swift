import Diagnostics
import EngineProtocol
import Observation
import VFS

/// A question of the engine that must get an answer.
public enum PromptRequest: Sendable, Equatable {
    case credential(CredentialQuestion)
    case hostKey(HostKeyRequest)
    case certificate(CertificateRequest)
    /// The password of this connection is about to be sent unencrypted.
    case unencrypted(ConnectionSpec, isSaved: Bool)

    /// Whether one answer counts for both. Trust requests must be equal as a whole, so that an answer about one key or
    /// certificate never counts for another one.
    fileprivate func isIdentical(to other: PromptRequest) -> Bool {
        if case .credential(let own) = self, case .credential(let other) = other {
            return own.request.fileSystem == other.request.fileSystem && own.request.kind == other.request.kind
        }
        return self == other
    }
}

public enum PromptAnswer: Sendable {
    case credential(Secret, remember: Bool)
    /// For a question that `asksSessionToken`.
    case keys(Secret, sessionToken: Secret, remember: Bool)
    case hostKey(HostKeyDecision)
    case certificate(CertificateDecision)
    /// For `unencrypted`.
    case connectAnyway
    case cancel
    /// Nobody reviewed the background request in time.
    case timedOut
}

/// Who caused a request: something the user did in a window, or work in the background.
public enum PromptOrigin: Sendable, Equatable {
    case window(WindowID)
    case background
}

/// What a sheet shows.
public struct Prompt: Identifiable, Sendable, Equatable {
    public enum ID: Hashable, Sendable {
        case request(Int)
        case conflict(JobID, JobItemID)
    }

    public enum Content: Sendable, Equatable {
        case request(PromptRequest)
        case conflict(Conflict)
    }

    public let id: ID
    public let content: Content
}

/// Decides which prompt each window shows (ui.md section 8). A window shows one at a time and keeps it until it is
/// answered, void or moved. Then come the requests in the order of arrival, and conflicts after them.
///
/// It never answers a conflict: `ConflictModel` does, and then sets the conflicts that are left.
@MainActor
@Observable
public final class PromptQueue {
    /// Requests that are identical share one of these.
    private struct Pending {
        let prompt: Prompt
        let request: PromptRequest
        var window: WindowID?  // nil for a background request
        var askers: [Int: CheckedContinuation<PromptAnswer, Never>]
        var limit: Task<Void, Never>?  // only for a background request
    }

    private static let backgroundLimit = Duration.seconds(120)

    /// Open main windows, the frontmost first. A window that opens is the last one until it comes to the front.
    public private(set) var openWindows: [WindowID] = []
    /// `cancelAll` was called.
    public private(set) var isOver = false
    /// Called after every change of `openWindows`.
    @ObservationIgnored var onWindowsChange: (() -> Void)?

    private var requests: [Pending] = []  // in the order of arrival
    private var shown: [WindowID: Prompt] = [:]
    @ObservationIgnored private var conflicts: [(window: WindowID, prompt: Prompt)] = []
    @ObservationIgnored private var lastID = 0
    @ObservationIgnored private let clock: any Clock<Duration>

    public init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    // MARK: - Requests

    /// Returns when the prompt is answered, void or cancelled. The end of the calling task removes only this asker; the
    /// prompt goes with the last one.
    public func ask(_ request: PromptRequest, origin: PromptOrigin) async -> PromptAnswer {
        lastID += 1
        let asker = lastID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // A task that ends after this check finds its asker, because the handler waits for the main actor.
                if isOver || Task.isCancelled {
                    continuation.resume(returning: .cancel)
                } else {
                    add(request, from: origin, asker: asker, continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in self.remove(asker: asker) }
        }
    }

    /// Does nothing if the prompt is gone, or if it is a conflict.
    public func answer(_ id: Prompt.ID, with answer: PromptAnswer) {
        guard let index = requests.firstIndex(where: { $0.prompt.id == id }) else { return }
        let request = requests.remove(at: index)
        request.limit?.cancel()
        update()
        for asker in request.askers.values {
            asker.resume(returning: answer)
        }
    }

    /// Every request that has no answer yet, in the order of arrival.
    var waiting: [Prompt] { requests.map(\.prompt) }

    /// Requests of a background origin that wait for Review.
    public var background: [Prompt] { requests.filter { $0.window == nil }.map(\.prompt) }

    /// Gives a background request to a window, which ends its limit.
    public func review(_ id: Prompt.ID, in window: WindowID) {
        guard openWindows.contains(window),
            let index = requests.firstIndex(where: { $0.prompt.id == id && $0.window == nil })
        else { return }
        assign(index, to: window)
        update()
    }

    /// The app quits: every outstanding request gets `cancel`, also each one that comes later, and no window shows a
    /// prompt any more. Conflicts get no answer: they stay in the journal.
    public func cancelAll() {
        isOver = true
        conflicts = []
        for request in requests {
            answer(request.prompt.id, with: .cancel)
        }
        update()
    }

    private func add(
        _ request: PromptRequest, from origin: PromptOrigin, asker: Int,
        _ continuation: CheckedContinuation<PromptAnswer, Never>
    ) {
        var window: WindowID?
        if case .window(let id) = origin, openWindows.contains(id) { window = id }
        if let index = requests.firstIndex(where: { $0.request.isIdentical(to: request) }) {
            requests[index].askers[asker] = continuation
            if let window, requests[index].window == nil {
                assign(index, to: window)
            }
        } else {
            requests.append(
                Pending(
                    prompt: Prompt(id: .request(asker), content: .request(request)), request: request, window: window,
                    askers: [asker: continuation]))
            if window == nil {
                startLimit(requests.count - 1)
            }
        }
        update()
    }

    private func remove(asker: Int) {
        guard let index = requests.firstIndex(where: { $0.askers[asker] != nil }) else { return }
        if requests[index].askers.count == 1 {
            answer(requests[index].prompt.id, with: .cancel)
        } else {
            requests[index].askers.removeValue(forKey: asker)?.resume(returning: .cancel)
        }
    }

    private func assign(_ index: Int, to window: WindowID) {
        requests[index].window = window
        requests[index].limit?.cancel()
        requests[index].limit = nil
    }

    private func startLimit(_ index: Int) {
        let id = requests[index].prompt.id
        requests[index].limit = Task { [clock] in
            try? await clock.sleep(for: Self.backgroundLimit)
            // Cancelled is also a limit that ended just before Review.
            if !Task.isCancelled {
                answer(id, with: .timedOut)
            }
        }
    }

    // MARK: - Conflicts

    /// `ConflictModel` sets all conflict prompts at once, one of each job, in the order to show them. One with a known id is replaced in
    /// place, so a window that shows it goes on with the new question.
    func setConflicts(_ conflicts: [(window: WindowID, conflict: Conflict)]) {
        guard !isOver else { return }
        self.conflicts = conflicts.map { window, conflict in
            (window, Prompt(id: .conflict(conflict.jobID, conflict.itemID), content: .conflict(conflict)))
        }
        update()
    }

    // MARK: - Windows

    /// The one prompt that this window shows now.
    public func prompt(in window: WindowID) -> Prompt? { shown[window] }

    public func windowOpened(_ id: WindowID) {
        guard !openWindows.contains(id) else { return }
        change(openWindows + [id])
    }

    /// Does nothing for a window that is not open.
    public func windowBecameFront(_ id: WindowID) {
        guard openWindows.contains(id), openWindows.first != id else { return }
        change([id] + openWindows.filter { $0 != id })
    }

    /// Its requests become background ones, with a full limit from now.
    public func windowClosed(_ id: WindowID) {
        guard !isOver, openWindows.contains(id) else { return }
        for index in requests.indices where requests[index].window == id {
            requests[index].window = nil
            startLimit(index)
        }
        change(openWindows.filter { $0 != id })
    }

    private func change(_ windows: [WindowID]) {
        // In an app that quits, windows that close one after another must not hand on their sheets.
        guard !isOver else { return }
        openWindows = windows
        update()
        onWindowsChange?()
    }

    /// Works out again what each window shows. What it shows already comes first, then requests, then conflicts.
    private func update() {
        var next: [WindowID: Prompt] = [:]
        for window in openWindows {
            let prompts =
                requests.filter { $0.window == window }.map(\.prompt)
                + conflicts.filter { $0.window == window }.map(\.prompt)
            next[window] = prompts.first { $0.id == shown[window]?.id } ?? prompts.first
        }
        shown = next
    }
}
