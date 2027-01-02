import Diagnostics
import EngineProtocol
import Observation
import VFS

/// The terminal sessions of all windows (ui.md section 9.7). The engine cannot see their processes, so it is told when a
/// connection has the first one and when it has none any more.
@MainActor @Observable public final class TerminalSessionModel {
    /// In the order in which they were opened, with those that have ended and were not closed.
    public private(set) var sessions: [TerminalSession] = []

    /// The session that a window shows, if it is not the last one.
    private var shown: [WindowID: TerminalSession.ID] = [:]

    @ObservationIgnored private let remote: RemoteConnections
    @ObservationIgnored package var makeScreen: @MainActor () -> any TerminalScreen
    @ObservationIgnored private let log = Log(.appCore)
    /// Those that the engine knows to have a terminal, or will know after `telling`.
    @ObservationIgnored private var announced: Set<ConnectionID> = []
    /// What the engine is told arrives in this order.
    @ObservationIgnored private var telling: Task<Void, Never>?

    init(remote: RemoteConnections, makeScreen: @escaping @MainActor () -> any TerminalScreen) {
        self.remote = remote
        self.makeScreen = makeScreen
        remote.states.onLoss = { [weak self] in self?.connectionLost($0) }
        remote.states.onRenewal = { [weak self] in
            // The engine has forgotten what the old session told it.
            self?.announced = []
            self?.tellEngine()
        }
    }

    /// In this window.
    public func sessions(in window: WindowID) -> [TerminalSession] { sessions.filter { $0.window == window } }

    /// The one that the window shows.
    public func session(in window: WindowID) -> TerminalSession? {
        let sessions = sessions(in: window)
        return sessions.first { $0.id == shown[window] } ?? sessions.last
    }

    public func show(_ session: TerminalSession) { shown[session.window] = session.id }

    /// The active pane of the window shows this folder.
    func paneShows(_ location: Location, in window: WindowID) {
        for session in sessions(in: window) where location.fileSystem == .connection(session.connection) {
            session.follow(to: location.path)
        }
    }

    /// The window shows it. Nothing happens if the connection is not known.
    func open(_ connection: ConnectionID, in folder: VFSPath, window: WindowID) {
        guard let spec = remote.connection(connection) else { return }
        let session = TerminalSession(connection: spec, folder: folder, window: window, screen: makeScreen())
        sessions.append(session)
        show(session)
        Task { await start(session) }
    }

    /// Opens another session in the same folder. The one that has ended stays until it is closed.
    public func reconnect(_ session: TerminalSession) {
        open(session.connection, in: session.folder, window: session.window)
    }

    public func close(_ session: TerminalSession) {
        sessions.removeAll { $0 === session }
        end(session, .exited)
    }

    func closeAll(in window: WindowID) {
        for session in sessions(in: window) { close(session) }
        shown[window] = nil
    }

    private func start(_ session: TerminalSession) async {
        do {
            if remote.state(of: session.connection) != .connected,
                try await !remote.coordinator.goOn(session.connection, in: session.window)
            {
                try await remote.connectAgain(session.connection, in: session.window)
            }
            guard
                case .terminalInfo(let info) = try await remote.coordinator.send(.openTerminalInfo(session.connection))
            else { throw TransferQueueModel.wrongReply }
            guard session.state == .opening else { return }
            let command = TerminalSession.command(in: session.folder)
            try session.screen.run(info.arguments.map { Array($0.utf8) } + (command.map { [$0] } ?? [])) {
                [weak self, weak session] status in
                // 255 is that of ssh itself.
                if let session { self?.end(session, status == 255 ? .failed : .exited) }
            }
            session.state = .running
            tellEngine()
        } catch {
            log.error("Cannot open a terminal: \(.public(String(reflecting: type(of: error))))")
            end(session, .failed)
        }
    }

    private func end(_ session: TerminalSession, _ ending: TerminalSession.Ending) {
        if case .ended = session.state { return }
        session.state = .ended(ending)
        session.screen.end()
        tellEngine()
    }

    /// The master of the connection, which carries the sessions, has gone.
    private func connectionLost(_ connection: ConnectionID) {
        for session in sessions where session.connection == connection && session.state == .running {
            end(session, .connectionLost)
        }
    }

    private func tellEngine() {
        let running = Set(sessions.filter { $0.state == .running }.map(\.connection))
        let requests =
            running.subtracting(announced).map(Request.terminalOpened)
            + announced.subtracting(running).map(Request.terminalClosed)
        announced = running
        guard !requests.isEmpty else { return }
        telling = Task { [telling, send = remote.coordinator.send] in
            await telling?.value
            // An engine that has gone knows no terminal either.
            for request in requests { _ = try? await send(request) }
        }
    }
}
