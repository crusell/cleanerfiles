import EngineProtocol
import Foundation
import Observation
import VFS

/// Test Connection (ui.md section 7): `connect`, `stat` of the initial folder and `disconnect` on an ad-hoc connection
/// with the values of the editor. It never navigates a pane.
///
/// Its questions belong to a window of its own in `PromptQueue`, which no main window has, and the Connections window
/// shows them from `question`.
@MainActor @Observable public final class ConnectionTestModel {
    public enum State: Equatable, Sendable {
        case idle, testing
        /// The time that `connect` took, or nil if the user was asked something.
        case succeeded(after: Duration?)
        case failed(VFSError)
    }

    private static let limit = Duration.seconds(30)

    public private(set) var state = State.idle
    /// The window that the questions of the test belong to. nil while no test runs.
    package private(set) var window: WindowID?

    /// The ad-hoc connection of the running test, which also tells one test from another.
    private var connection: ConnectionID?
    /// The engine may have the connection.
    @ObservationIgnored private var hasConnected = false
    @ObservationIgnored private var wasAsked = false
    @ObservationIgnored private var running: Task<Void, Never>?
    /// nil while a question waits for the user.
    @ObservationIgnored private var limit: Task<Void, Never>?

    @ObservationIgnored private let coordinator: PromptCoordinator
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let now: @MainActor () -> Duration

    package init(
        coordinator: PromptCoordinator, clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @MainActor () -> Duration = {
            let start = ContinuousClock.now
            return { start.duration(to: .now) }
        }()
    ) {
        self.coordinator = coordinator
        self.clock = clock
        self.now = now
    }

    isolated deinit { end() }

    // MARK: - Questions

    /// The question of the running test that the Connections window shows now: the first one of its connection that
    /// waits. Never a conflict, and never one of another connection.
    public var question: Prompt? { connection.flatMap { questions(of: $0).first } }

    public func answer(_ id: Prompt.ID, with answer: PromptAnswer) {
        guard let connection, questions(of: connection).contains(where: { $0.id == id }) else { return }
        // `follow` may not have seen the question yet.
        stopLimit()
        coordinator.prompts.answer(id, with: answer)
    }

    /// Not `PromptQueue.prompt(in:)`, because a conflict can be in front there.
    private func questions(of connection: ConnectionID) -> [Prompt] {
        coordinator.prompts.waiting.filter { $0.askingConnection == connection }
    }

    // MARK: - The test

    /// Does nothing but end an earlier test if a field of the connection is not valid.
    public func start(_ connection: ConnectionSpec) {
        cancel()
        guard connection.invalidFields().isEmpty else { return }
        let copy = connection.withID(ConnectionID())
        let id = copy.id
        let window = WindowID()
        self.connection = id
        self.window = window
        hasConnected = false
        wasAsked = false
        state = .testing
        coordinator.prompts.windowOpened(window)
        follow(id)

        let start = now()
        running = Task { [weak self, coordinator, now] in
            // From here to the request of `connect` nothing else runs on the main actor.
            guard !Task.isCancelled else { return }
            self?.hasConnected = true
            do {
                try await coordinator.connect(copy, isSaved: false, certificatePin: nil, origin: .window(window))
                let duration = now() - start
                try Task.checkCancellation()
                let folder = Location(fileSystem: .connection(id), path: try copy.initialFolder)
                guard case .entry(let entry) = try await coordinator.send(.stat(folder, followSymlinks: true)) else {
                    throw VFSError.protocolViolation(detail: "The engine gave a wrong kind of reply.")
                }
                guard entry.kind == .directory else { throw VFSError.notADirectory(folder.path) }
                self?.succeed(id, after: duration)
            } catch {
                self?.fail(id, with: error as? VFSError ?? .connectionLost)
            }
        }
    }

    /// Also what an edit does: ends a running test and removes a result.
    public func cancel() {
        end()
        if state != .idle { state = .idle }
    }

    private func succeed(_ id: ConnectionID, after duration: Duration) {
        guard connection == id else { return }
        end()
        state = .succeeded(after: wasAsked ? nil : duration)
    }

    private func fail(_ id: ConnectionID, with error: VFSError) {
        guard connection == id else { return }
        end()
        state = error == .cancelled ? .idle : .failed(error)
    }

    /// One step without a suspension, in this order: once the connection is removed, the coordinator refuses every
    /// later question. Before that, `disconnect` would turn them into background ones, which alarm every main window.
    private func end() {
        guard let id = connection, let window else { return }
        running?.cancel()
        running = nil
        limit?.cancel()
        limit = nil
        for question in questions(of: id) {
            coordinator.prompts.answer(question.id, with: .cancel)
        }
        coordinator.connections.remove(id)
        coordinator.prompts.windowClosed(window)
        connection = nil
        self.window = nil
        if hasConnected {
            Task { [coordinator] in try? await coordinator.disconnect(id) }
        }
    }

    // MARK: - Following the questions

    private func follow(_ id: ConnectionID) {
        guard connection == id, let window else { return }
        // Once the connection is connected, the coordinator takes every question for a background one.
        for question in coordinator.prompts.background where question.askingConnection == id {
            coordinator.prompts.review(question.id, in: window)
        }
        track(for: self) {
            _ = coordinator.prompts.waiting
        } onChange: { model in
            Task { [weak model] in model?.follow(id) }
        }
        if !questions(of: id).isEmpty {
            stopLimit()
        } else if limit == nil {
            startLimit(id)
        }
    }

    private func stopLimit() {
        wasAsked = true
        limit?.cancel()
        limit = nil
    }

    private func startLimit(_ id: ConnectionID) {
        limit = Task { [weak self, clock] in
            try? await clock.sleep(for: Self.limit)
            // With a question that has only just come, `follow` stops the limit.
            guard !Task.isCancelled, let self, questions(of: id).isEmpty else { return }
            fail(id, with: .timedOut)
        }
    }
}

extension Prompt {
    /// The connection that asks for a secret or about a host key.
    fileprivate var askingConnection: ConnectionID? {
        switch content {
        case .request(.credential(let question)): question.connection.id
        case .request(.hostKey(let request)): request.connection
        case .request(.certificate), .conflict: nil
        }
    }
}

extension ConnectionSpec {
    /// The root if there is no initial path.
    fileprivate var initialFolder: VFSPath {
        get throws {
            try VFSPath(
                components: (initialPath ?? "").utf8.split(separator: UInt8(ascii: "/"))
                    .map { FileName(raw: Data($0)) })
        }
    }
}
