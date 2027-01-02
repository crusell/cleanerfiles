import Diagnostics
import Dispatch
import EngineProtocol
import Foundation
import Synchronization
import TransferEngine
import VFS

private let log = Log(.engineService)

/// What a pool needs from outside. The closures are called on the queue of the pools, under no lock.
struct PoolEnvironment: Sendable {
    var clock: EngineClock
    /// From 0.8 to 1.2; each reconnection delay is multiplied by a new one.
    var delayFactor: @Sendable () -> Double
    var settings: @Sendable () -> EngineSettings
    var hasTerminal: @Sendable () -> Bool
    /// Whether an active job names the connection.
    var hasJob: @Sendable () -> Bool
    var send: @Sendable (EngineEvent) -> Void
    var statusChanged: @Sendable (SessionStatus) -> Void

    /// Whether something needs the connection although no request runs.
    var isExempt: Bool { hasTerminal() || hasJob() }
}

/// The one state of a connection, its link, its browse session and its transfer sessions (architecture.md section 6).
///
/// All pools run on one serial queue, so what is put there takes effect in its order. Whatever waits for the server
/// is in a task. When it comes back, it first checks that it is still wanted: by `epoch` or by its id.
actor ConnectionPool {
    typealias MakeLink = @Sendable (ConnectionSpec, _ certificatePin: Data?) throws -> any BackendLink

    private enum Phase {
        case connecting, connected, reconnecting
        case disconnected(DisconnectReason)
    }

    /// `requests` counts what runs in the session, `users` those who have its file system and may begin a request.
    private struct Browse {
        let id: Int
        let session: BackendSession
        let requests: PoolActivity
        let users: PoolActivity

        var isInUse: Bool { requests.isRunning || users.isRunning }
    }

    private struct Transfer {
        let session: BackendSession
        let requests: PoolActivity
        let fileSystem: PooledFileSystem
        var isLeased = false
        /// Changes with every lease and every return, so that an old lease or timer has no effect.
        var turn = 0
        var isBroken = false
        var idleTimer: Task<Void, Never>?
    }

    private struct Opening {
        let caller: Promise<TransferSession>
        let task: Task<Void, Never>
    }

    /// Something of a single session that is still ending. New sessions wait for it until `deadline`.
    private struct Closing {
        let task: Task<Void, Never>
        let deadline: Duration
    }

    private static let transferIdleTime = Duration.seconds(60)
    private static let noSecondSession = VFSError.unsupported(operation: "copy within one connection")
    private static let closingTime = Duration.seconds(1)
    private static let delays = [1, 2, 4, 8, 16, 30].map { Duration.seconds($0) }

    private let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let environment: PoolEnvironment
    private let makeLink: MakeLink
    private var clock: EngineClock { environment.clock }

    private var spec: ConnectionSpec
    /// Of the last `connect`, until the app hears that it is stale.
    private var certificatePin: Data?
    private var broker: PromptBroker

    private var phase = Phase.disconnected(.requested)
    private var link: (any BackendLink)?
    /// Counts the links.
    private var linkNumber = 0
    /// A shutdown has begun with this link: no other attempt follows.
    private var isEnding = false
    /// Goes up when an attempt begins and when a link is lost or closed.
    private var epoch = 0
    /// The attempt that runs, or the delay before it.
    private var attempt: Task<Void, Never>?
    /// A request or a job began the attempt, so it does not end with the last of `callers`.
    private var isForRequest = false
    private var lossWatch: Task<Void, Never>?
    /// The end of the last link.
    private var ending: Task<Void, Never>?

    /// Those who wait for `connected`.
    private var callers: [Promise<Void>] = []
    /// Those who wait for a browse session.
    private var browsers: [Promise<any FileSystem>] = []
    /// Those of them who go on waiting while the pool reconnects.
    private var patientBrowsers: [Promise<any FileSystem>] = []

    private var lastID = 0
    private var browse: Browse?
    private var browseOpening: (id: Int, task: Task<Void, Never>)?
    /// Former browse sessions that somebody still uses.
    private var retired: [Browse] = []
    private var transfers: [Int: Transfer] = [:]
    private var openings: [Int: Opening] = [:]
    private var closings: [Int: Closing] = [:]
    /// The most transfer sessions at a time. The server can lower it.
    private var limit = 0
    /// When the server refused a session beside the only transfer session. See `openTransferSession(isSecond:)`.
    private var secondRefusedAt: Duration?

    /// Since when nothing has used the connection, if nothing does.
    private var idleSince = Duration.zero
    private var idleTimer: (deadline: Duration, task: Task<Void, Never>)?
    /// A terminal or a job needs the connection, as last heard.
    private var isExempt = false

    init(
        spec: ConnectionSpec, broker: PromptBroker, queue: DispatchSerialQueue, environment: PoolEnvironment,
        makeLink: @escaping MakeLink
    ) {
        self.spec = spec
        self.broker = broker
        self.queue = queue
        self.environment = environment
        self.makeLink = makeLink
    }

    deinit {
        attempt?.cancel()
        lossWatch?.cancel()
        idleTimer?.task.cancel()
        for transfer in transfers.values { transfer.idleTimer?.cancel() }
    }

    // MARK: Connect

    /// Throws, and changes nothing, when there is no link to be had.
    func connect(
        _ spec: ConnectionSpec, certificatePin: Data?, broker: PromptBroker, caller: Promise<Void>
    ) throws {
        if spec.forEngine == self.spec.forEngine, certificatePin == self.certificatePin, !isEnding {
            switch phase {
            case .connected:
                self.broker = broker
                idleSince = clock.now()
                report(.connected)
                return caller.resolve(.success(()))
            case .connecting:
                // For a later reconnection; the attempt goes on asking whom it asked first.
                self.broker = broker
                callers.append(caller)
                return
            case .reconnecting:
                self.broker = broker
                callers.append(caller)
                // The link stays, because it can have the secret.
                if let link { return start(link, after: attempt, isForRequest: false) }
            case .disconnected: break
            }
        }
        let link = try makeLink(spec, certificatePin)
        if case .disconnected = phase {} else { finish(.requested, failing: .cancelled) }
        self.spec = spec
        self.certificatePin = certificatePin
        self.broker = broker
        callers.append(caller)
        begin(link, isForRequest: false)
    }

    /// The caller of a `connect` was cancelled. The attempt ends with the last one, unless a request or a job began it.
    func cancel(_ caller: Promise<Void>) {
        guard let index = callers.firstIndex(where: { $0 === caller }) else { return }
        callers.remove(at: index)
        if callers.isEmpty, !isForRequest { finish(.failed(.cancelled), failing: .cancelled) }
        caller.resolve(.failure(.cancelled))
    }

    private func begin(_ link: any BackendLink, isForRequest: Bool) {
        linkNumber += 1
        isEnding = false
        limit = spec.maxTransferSessions
        secondRefusedAt = nil
        self.link = link
        start(link, after: nil, isForRequest: isForRequest)
    }

    /// An attempt that may ask, and that is not repeated. If it takes the place of a reconnection, `previous`, and
    /// fails, that starts anew.
    private func start(_ link: any BackendLink, after previous: Task<Void, Never>?, isForRequest: Bool) {
        self.isForRequest = isForRequest
        previous?.cancel()
        epoch += 1
        phase = .connecting
        attempt = Task { [epoch, ending] in
            // ssh uses the same file names again.
            await ending?.value
            if let previous { await Self.wait(for: [previous], atMost: Self.closingTime, clock) }
            guard epoch == self.epoch else { return }
            report(.connecting)
            do throws(VFSError) {
                try await establish(link, epoch, isReconnection: false)
            } catch {
                guard epoch == self.epoch else { return }
                if previous != nil, !error.stopsReconnection, environment.settings().reconnectAttempts > 0 {
                    reconnectAgain(after: error)
                } else {
                    finish(.failed(error), failing: error)
                }
            }
        }
    }

    /// One attempt, up to the state `connected`. When it is no longer wanted, it leaves nothing behind.
    private func establish(_ link: any BackendLink, _ epoch: Int, isReconnection: Bool) async throws(VFSError) {
        let prompts = ConnectionPrompts(
            connection: spec.id, broker: broker, isReconnection: isReconnection,
            sendNotice: { [send = environment.send] in send(.connectionNotice($0)) })
        defer { if prompts.isPinStale, epoch == self.epoch { certificatePin = nil } }
        do {
            try await link.connect(prompts: prompts)
            guard epoch == self.epoch else { throw VFSError.cancelled }
            let session = try await link.openSession()
            do {
                if let refusal = prompts.trustRefusal { throw refusal }
                let capabilities = try await session.fileSystem.capabilities(at: .root)
                guard epoch == self.epoch else { throw VFSError.cancelled }
                opened(link, session, capabilities, prompts)
            } catch {
                if epoch == self.epoch { close(session) } else { await session.close() }
                throw error
            }
        } catch {
            throw prompts.trustRefusal ?? VFSError(error, of: "connection")
        }
    }

    private func opened(
        _ link: any BackendLink, _ session: BackendSession, _ capabilities: Capabilities, _ prompts: ConnectionPrompts
    ) {
        attempt = nil
        phase = .connected
        status.canResumeRead = capabilities.resumeRead
        status.canResumeWrite = capabilities.resumeWrite
        status.canRemoveMany = capabilities.bulkRemove
        status.doesOneThingAtATime = capabilities.doesOneThingAtATime
        lossWatch = Task { [weak self, epoch] in
            let error = await link.waitForLoss()
            await self?.linkWasLost(error, epoch)
        }
        isExempt = environment.isExempt
        idleSince = clock.now()
        report(.connected)
        // A notice goes away when the state changes (ui.md section 8).
        for key in prompts.unsavedHostKeys {
            environment.send(
                .connectionNotice(
                    ConnectionNotice(connection: spec.id, kind: .hostKeyNotSaved(host: key.host, port: key.port))))
        }
        let callers = callers
        self.callers = []
        for caller in callers { caller.resolve(.success(())) }
        use(session)
        disconnectIfIdle()
    }

    // MARK: The state

    private var status = SessionStatus(
        isConnected: false, transferSlots: nil, canResumeRead: false, canResumeWrite: false, canRemoveMany: false)
    private var lastStatus: SessionStatus?

    private var isConnected: Bool { if case .connected = phase { true } else { false } }

    private func updateStatus() {
        status.isConnected = isConnected
        status.transferSlots = limit
        guard status != lastStatus else { return }
        lastStatus = status
        environment.statusChanged(status)
    }

    /// Call it before anybody gets a result, because the queue then looks at the status.
    private func report(_ state: ConnectionState) {
        updateStatus()
        environment.send(.connectionStateChanged(ConnectionStateChange(connection: spec.id, state: state)))
    }

    // MARK: Disconnect

    /// The end of the link, if one is still ending.
    func disconnect() -> Task<Void, Never>? {
        if case .disconnected(let reason) = phase {
            if reason != .requested {
                phase = .disconnected(.requested)
                report(.disconnected(.requested))
            }
        } else {
            finish(.requested, failing: .cancelled)
        }
        return ending
    }

    /// Ends an attempt or a reconnection. What is connected stays. Returns the number of the link for `end(link:)`.
    func beginEnding() -> Int {
        switch phase {
        case .connecting, .reconnecting: finish(.requested, failing: .cancelled)
        case .connected: isEnding = true
        case .disconnected: break
        }
        return linkNumber
    }

    /// Does nothing to a later link.
    func end(link number: Int) -> Task<Void, Never>? {
        guard number == linkNumber else { return nil }
        if case .disconnected = phase { return ending }
        return disconnect()
    }

    /// Lets go of the link and everything that belongs to it. Those who wait get `error`.
    private func finish(_ reason: DisconnectReason, failing error: VFSError) {
        phase = .disconnected(reason)
        let fail = dropSessions()
        var work = closings.values.map(\.task)
        if let attempt {
            attempt.cancel()
            work.append(attempt)
        }
        attempt = nil
        if let link { work.append(Task { await link.close() }) }
        link = nil
        ending = Task { [clock, previous = ending] in
            if await !Self.wait(for: work, atMost: Self.closingTime, clock) {
                log.warning("A connection was not closed in time")
                for task in work { task.cancel() }
            }
            await previous?.value
        }
        report(.disconnected(reason))
        let callers = callers
        self.callers = []
        for caller in callers { caller.resolve(.failure(error)) }
        fail(error)
        failPatientBrowsers(error)
    }

    /// Forgets every session and begins to close it. What it returns fails those who wait for one; call that when the
    /// state has changed.
    private func dropSessions() -> (VFSError) -> Void {
        epoch += 1
        lossWatch?.cancel()
        lossWatch = nil
        idleTimer?.task.cancel()
        idleTimer = nil
        for browse in [browse].compactMap(\.self) + retired { close(browse.session) }
        browse = nil
        retired = []
        for id in Array(transfers.keys) { discard(id) }
        if let browseOpening { abandon(browseOpening.task) }
        browseOpening = nil
        let openings = openings
        self.openings = [:]
        for opening in openings.values { abandon(opening.task) }
        let browsers = browsers
        self.browsers = []
        return { error in
            for browser in browsers { browser.resolve(.failure(error)) }
            for opening in openings.values { opening.caller.resolve(.failure(error)) }
        }
    }

    // MARK: Loss and reconnection

    private func linkWasLost(_ error: VFSError, _ epoch: Int) {
        if epoch == self.epoch { lost(error) }
    }

    private func lost(_ error: VFSError) {
        guard spec.reconnectAutomatically, !isEnding, environment.settings().reconnectAttempts > 0,
            !error.stopsReconnection
        else { return finish(.failed(error), failing: error) }
        let fail = dropSessions()
        scheduleReconnection(1)
        fail(.connectionLost)
    }

    /// A `connect` during the reconnection has failed with `error`.
    private func reconnectAgain(after error: VFSError) {
        scheduleReconnection(1)
        let (callers, browsers) = (callers, browsers)
        self.callers = []
        self.browsers = []
        for caller in callers { caller.resolve(.failure(error)) }
        for browser in browsers { browser.resolve(.failure(.connectionLost)) }
    }

    private func scheduleReconnection(_ number: Int) {
        phase = .reconnecting
        report(.reconnecting(attempt: number))
        let delay = Self.delays[min(number, Self.delays.count) - 1] * environment.delayFactor()
        attempt = Task { [weak self, clock, epoch] in
            guard (try? await clock.sleep(delay)) != nil else { return }
            await self?.reconnect(number, epoch)
        }
    }

    private func reconnect(_ number: Int, _ epoch: Int) async {
        guard epoch == self.epoch, let link else { return }
        do throws(VFSError) {
            try await establish(link, epoch, isReconnection: true)
        } catch {
            guard epoch == self.epoch else { return }
            if error.stopsReconnection || number >= environment.settings().reconnectAttempts {
                finish(.failed(error), failing: error)
            } else {
                scheduleReconnection(number + 1)
            }
        }
    }

    // MARK: The browse session

    /// `mayConnect`: a request waits for an attempt, and begins one after an idle disconnect. `waitsForReconnection`:
    /// the caller waits for as long as the pool reconnects by itself, also when the loss is found only now.
    func browseSession(mayConnect: Bool, waitsForReconnection: Bool = false) -> Promise<any FileSystem> {
        let caller = Promise<any FileSystem>()
        func wait() {
            if waitsForReconnection { patientBrowsers.append(caller) } else { browsers.append(caller) }
        }
        switch phase {
        case .connected:
            idleSince = clock.now()
            if let browse {
                caller.resolve(.success(fileSystem(of: browse)))
            } else {
                wait()
                if browseOpening == nil { openBrowseSession() }
            }
        case .connecting where mayConnect: wait()
        case .reconnecting where waitsForReconnection: wait()
        case .disconnected(.idle) where mayConnect:
            do {
                let link = try makeLink(spec, certificatePin)
                wait()
                begin(link, isForRequest: true)
            } catch {
                caller.resolve(.failure(VFSError(error, of: "connection")))
            }
        case .connecting, .reconnecting, .disconnected: caller.resolve(.failure(.connectionLost))
        }
        return caller
    }

    /// The link, for a terminal. Does not connect: a terminal never brings a login.
    func connectedLink() throws(VFSError) -> any BackendLink {
        guard case .connected = phase, let link else { throw .connectionLost }
        return link
    }

    private func use(_ session: BackendSession) {
        let id = nextID()
        let new = Browse(
            id: id, session: session, requests: activity { $0.requestEnded() },
            users: activity { $0.closeUnusedSessions() })
        browse = new
        let browsers = browsers + patientBrowsers
        self.browsers = []
        patientBrowsers = []
        for browser in browsers { browser.resolve(.success(fileSystem(of: new))) }
    }

    private func fileSystem(of browse: Browse) -> any FileSystem {
        let user = browse.users.begin()
        return PooledFileSystem(
            browse.session.fileSystem,
            // The session stays open as long as somebody has this.
            begin: { withExtendedLifetime(user) { browse.requests.begin() } },
            failed: report { $0.browseSession(browse.id, failedWith: $1) })
    }

    private func browseSession(_ id: Int, failedWith error: VFSError) {
        guard browse?.id == id, error.breaksSession else { return }
        retireBrowseSession()
        // Either the session was lost alone, or the link is lost too: a new one tells.
        if error == .connectionLost { openBrowseSession() }
    }

    private func retireBrowseSession() {
        guard let browse else { return }
        retired.append(browse)
        self.browse = nil
        closeUnusedSessions()
    }

    private func openBrowseSession() {
        guard let link else { return }
        let id = nextID()
        browseOpening = (id, Task { await self.openBrowseSession(id, link) })
    }

    private func openBrowseSession(_ id: Int, _ link: any BackendLink) async {
        do {
            guard browseOpening?.id == id else { return }
            await waitForClosings()
            guard browseOpening?.id == id else { return }
            let session = try await link.openSession()
            guard browseOpening?.id == id else { return await session.close() }
            browseOpening = nil
            use(session)
        } catch {
            guard browseOpening?.id == id else { return }
            browseOpening = nil
            let error = VFSError(error, of: "connection")
            if error.refusesLogin {
                return finish(.failed(error), failing: error)
            }
            if error.canMeanLoss { return lost(error) }
            let browsers = browsers
            self.browsers = []
            for browser in browsers { browser.resolve(.failure(error)) }
            failPatientBrowsers(error)
        }
        disconnectIfIdle()
    }

    private func failPatientBrowsers(_ error: VFSError) {
        let browsers = patientBrowsers
        patientBrowsers = []
        for browser in browsers { browser.resolve(.failure(error)) }
    }

    // MARK: Transfer sessions

    /// Throws `serverBusy` when all are in use. A session no longer counts when its lease was closed or this has
    /// thrown: the queue relies on it, and takes a refusal for a failed attempt.
    ///
    /// `isSecond`: for a run that has one already. It may go one above a limit of one (transfers.md section 4.1). If the
    /// server has no room for it beside the first one, this throws `unsupported`, which is not tried again. The same goes
    /// for the next minute, without a login: a folder full of files would be as many refused logins.
    func openTransferSession(isSecond: Bool = false) async throws -> TransferSession {
        guard isConnected, let link else { throw VFSError.connectionLost }
        let most = isSecond ? max(limit, 2) : limit
        // The last one used, so that the others can grow old. After a second session more can be idle than the limit
        // allows to use.
        if transfers.values.count(where: \.isLeased) < most,
            let id = transfers.filter({ !$0.value.isLeased }).max(by: { $0.value.turn < $1.value.turn })?.key
        {
            return lease(id)
        }
        let count = transfers.count + openings.count
        guard count < most else { throw VFSError.serverBusy() }
        if isSecond, transfers.count <= 1, let refused = secondRefusedAt,
            clock.now() - refused < Self.transferIdleTime
        {
            throw Self.noSecondSession
        }
        let id = nextID()
        let caller = Promise<TransferSession>()
        let isExtra = count >= limit
        openings[id] = Opening(
            caller: caller,
            task: Task { await self.openTransferSession(id, link, isSecond: isSecond, isExtra: isExtra) })
        return try await withTaskCancellationHandler {
            try await caller.value()
        } onCancel: {
            // Not directly, because a session that is there already must reach the caller.
            queue.async { self.assumeIsolated { $0.cancelOpening(id) } }
        }
    }

    /// `isExtra`: beyond the limit, which stays as it is.
    private func openTransferSession(_ id: Int, _ link: any BackendLink, isSecond: Bool, isExtra: Bool) async {
        do {
            guard openings[id] != nil else { return }
            await waitForClosings()
            guard openings[id] != nil else { return }
            let session = try await link.openSession()
            guard let opening = openings.removeValue(forKey: id) else { return await session.close() }
            let requests = activity { $0.requestEnded() }
            transfers[id] = Transfer(
                session: session, requests: requests,
                fileSystem: PooledFileSystem(
                    session.fileSystem, begin: { requests.begin() },
                    failed: report { $0.transferSession(id, failedWith: $1) }))
            // Another opening can have been refused meanwhile.
            if !isExtra { limit = max(limit, transfers.count) }
            updateStatus()
            opening.caller.resolve(.success(lease(id)))
        } catch {
            guard let opening = openings.removeValue(forKey: id) else { return }
            var error = VFSError(error, of: "connection")
            // The password is right, because the first session has it. Not every server says that it has too many.
            if isSecond, case .authenticationFailed = error { error = .serverBusy() }
            if case .serverBusy = error {
                // With none the queue would wait for ever.
                limit = max(1, transfers.count)
                updateStatus()
                if isSecond, transfers.count <= 1 {
                    secondRefusedAt = clock.now()
                    error = Self.noSecondSession
                }
            } else if error.refusesLogin {
                // Otherwise each further item would try the same password.
                finish(.failed(error), failing: error)
            } else if error.canMeanLoss, browse != nil {
                // A link need not notice its loss, and perhaps nobody browses: a new browse session tells.
                retireBrowseSession()
                openBrowseSession()
            }
            opening.caller.resolve(.failure(error))
        }
        disconnectIfIdle()
    }

    private func cancelOpening(_ id: Int) {
        guard let opening = openings.removeValue(forKey: id) else { return }
        abandon(opening.task)
        opening.caller.resolve(.failure(.cancelled))
        idleSince = clock.now()
        disconnectIfIdle()
    }

    private func lease(_ id: Int) -> TransferSession {
        var transfer = transfers[id]!
        transfer.isLeased = true
        transfer.turn = nextID()
        transfer.idleTimer?.cancel()
        transfers[id] = transfer
        return TransferSession(
            fileSystem: transfer.fileSystem,
            close: { [turn = transfer.turn, isLost = transfer.session.isLost] in
                await self.giveBack(id, turn: turn, isLost: isLost())
            })
    }

    /// Does nothing the second time, or when the link has gone.
    private func giveBack(_ id: Int, turn: Int, isLost: Bool) {
        guard var transfer = transfers[id], transfer.isLeased, transfer.turn == turn else { return }
        if isLost || transfer.isBroken || transfer.requests.isRunning {
            discard(id)
        } else {
            transfer.isLeased = false
            transfer.turn = nextID()
            transfer.idleTimer = Task { [weak self, clock, turn = transfer.turn] in
                guard (try? await clock.sleep(Self.transferIdleTime)) != nil else { return }
                await self?.closeUnused(id, turn: turn)
            }
            transfers[id] = transfer
        }
        idleSince = clock.now()
        disconnectIfIdle()
    }

    private func closeUnused(_ id: Int, turn: Int) {
        if transfers[id]?.turn == turn { discard(id) }
    }

    private func transferSession(_ id: Int, failedWith error: VFSError) {
        guard error.breaksSession, let transfer = transfers[id] else { return }
        if transfer.isLeased {
            transfers[id]!.isBroken = true
        } else {
            discard(id)
        }
    }

    private func discard(_ id: Int) {
        guard let transfer = transfers.removeValue(forKey: id) else { return }
        transfer.idleTimer?.cancel()
        close(transfer.session)
    }

    // MARK: Single sessions that end

    private func close(_ session: BackendSession) {
        addClosing(Task { await session.close() })
    }

    /// The opening of a session that nobody wants any more. It closes what it still gets.
    private func abandon(_ opening: Task<Void, Never>) {
        opening.cancel()
        addClosing(opening)
    }

    private func addClosing(_ task: Task<Void, Never>) {
        let id = nextID()
        closings[id] = Closing(task: task, deadline: clock.now() + Self.closingTime)
        Task { [weak self] in
            await task.value
            await self?.closed(id)
        }
    }

    private func closed(_ id: Int) { closings[id] = nil }

    private func closeUnusedSessions() {
        for browse in retired where !browse.isInUse { close(browse.session) }
        retired.removeAll { !$0.isInUse }
    }

    /// Otherwise the server could refuse a new session because of one that is just ending, and that would lower the
    /// limit for good.
    private func waitForClosings() async {
        let now = clock.now()
        let closings = closings.values.filter { $0.deadline > now }
        guard let last = closings.map(\.deadline).max() else { return }
        await Self.wait(for: closings.map(\.task), atMost: last - now, clock)
    }

    /// False if they have not all ended in time, or if the task was cancelled.
    @discardableResult
    private static func wait(
        for tasks: [Task<Void, Never>], atMost limit: Duration, _ clock: EngineClock
    ) async -> Bool {
        let haveEnded = Promise<Bool>()
        Task {
            for task in tasks { await task.value }
            haveEnded.resolve(.success(true))
        }
        let timer = Task {
            try await clock.sleep(limit)
            haveEnded.resolve(.success(false))
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            (try? await haveEnded.value()) ?? false
        } onCancel: {
            haveEnded.resolve(.success(false))
        }
    }

    // MARK: Idle

    private var isInUse: Bool {
        isExempt || browseOpening != nil || !openings.isEmpty || browse?.requests.isRunning == true
            || retired.contains { $0.requests.isRunning } || transfers.values.contains(where: \.isLeased)
    }

    private func requestEnded() {
        idleSince = clock.now()
        closeUnusedSessions()
        disconnectIfIdle()
    }

    /// The settings, the terminals or the jobs have changed. `mayConnect`: a job brings back what was disconnected as
    /// idle.
    func needsChanged(mayConnect: Bool) {
        if case .disconnected(.idle) = phase, mayConnect, environment.hasJob() {
            do {
                begin(try makeLink(spec, certificatePin), isForRequest: true)
            } catch {
                log.warning("No link for a job: \(.public(String(reflecting: type(of: error))))")
            }
            return
        }
        guard isConnected else { return }
        let wasExempt = isExempt
        isExempt = environment.isExempt
        if wasExempt, !isExempt { idleSince = clock.now() }
        disconnectIfIdle()
    }

    /// Now, or sets the timer. While the connection is in use there may be no timer: call this when a use ends.
    private func disconnectIfIdle() {
        guard isConnected, !isInUse else { return }
        guard let seconds = environment.settings().idleDisconnectSeconds else {
            idleTimer?.task.cancel()
            idleTimer = nil
            return
        }
        let deadline = idleSince + .seconds(seconds)
        let now = clock.now()
        if deadline <= now {
            // The pool may not have heard of the latest.
            isExempt = environment.isExempt
            if !isExempt { finish(.idle, failing: .connectionLost) }
            return
        }
        // An earlier timer looks again when it ends. So a request does not cost a new one.
        if let idleTimer {
            if idleTimer.deadline <= deadline { return }
            idleTimer.task.cancel()
        }
        let task = Task { [weak self, clock, epoch] in
            guard (try? await clock.sleep(deadline - now)) != nil else { return }
            await self?.idleTimerEnded(deadline, epoch)
        }
        idleTimer = (deadline, task)
    }

    private func idleTimerEnded(_ deadline: Duration, _ epoch: Int) {
        guard epoch == self.epoch, idleTimer?.deadline == deadline else { return }
        idleTimer = nil
        disconnectIfIdle()
    }

    // MARK: Helpers

    private func nextID() -> Int {
        lastID += 1
        return lastID
    }

    private func activity(_ ended: @escaping @Sendable (isolated ConnectionPool) -> Void) -> PoolActivity {
        PoolActivity(queue: queue) { [weak self] in self?.assumeIsolated { ended($0) } }
    }

    /// The pool hears of a failure before anything that the caller does after it.
    private func report(
        _ failed: @escaping @Sendable (isolated ConnectionPool, VFSError) -> Void
    ) -> @Sendable (VFSError) -> Void {
        { [weak self, queue] error in queue.async { [weak self] in self?.assumeIsolated { failed($0, error) } } }
    }
}

extension VFSError {
    /// Another try would repeat a wrong password, or needs a decision of the user.
    fileprivate var refusesLogin: Bool {
        switch self {
        case .authenticationFailed, .hostKeyRejected, .certificateRejected: true
        default: false
        }
    }

    /// protocols.md section 2.3 rule 5.
    fileprivate var stopsReconnection: Bool { refusesLogin || self == .cancelled }

    /// Of a session that could not be opened, once `refusesLogin` is ruled out: the server cannot be reached.
    fileprivate var canMeanLoss: Bool {
        if case .serverBusy = self { return false }
        return self != .cancelled && (isRetryable || concernsConnection)
    }

    /// After such a request the session may be of no use: FTP closes its control connection after a cancelled one, and
    /// nothing more is read from a server that broke the protocol. It says nothing about the link.
    fileprivate var breaksSession: Bool {
        switch self {
        case .connectionLost, .timedOut, .cancelled, .protocolViolation: true
        default: false
        }
    }
}

/// Counts what is going on in one session.
final class PoolActivity: Sendable {
    /// One activity, which ends when this is released.
    final class Token: Sendable {
        private let end: @Sendable () -> Void

        fileprivate init(end: @escaping @Sendable () -> Void) { self.end = end }
        deinit { end() }
    }

    private let count = Mutex(0)
    private let queue: DispatchSerialQueue
    private let ended: @Sendable () -> Void

    /// `ended` is called on `queue`. On it, `isRunning` stays true until just before that.
    init(queue: DispatchSerialQueue, ended: @escaping @Sendable () -> Void) {
        self.queue = queue
        self.ended = ended
    }

    var isRunning: Bool { count.withLock { $0 > 0 } }

    func begin() -> Token {
        count.withLock { $0 += 1 }
        return Token { [self] in
            queue.async { [self] in
                count.withLock { $0 -= 1 }
                ended()
            }
        }
    }
}

/// A result that one task waits for. The first one counts.
final class Promise<Value: Sendable>: Sendable {
    private enum State {
        case open
        case awaited(CheckedContinuation<Result<Value, VFSError>, Never>)
        case resolved(Result<Value, VFSError>)
    }

    private let state = Mutex(State.open)

    func resolve(_ result: Result<Value, VFSError>) {
        let continuation: CheckedContinuation<Result<Value, VFSError>, Never>? = state.withLock { state in
            switch state {
            case .open:
                state = .resolved(result)
                return nil
            case .awaited(let continuation):
                state = .resolved(result)
                return continuation
            case .resolved: return nil
            }
        }
        continuation?.resume(returning: result)
    }

    /// Hears nothing of a cancellation: whoever calls it resolves the promise then.
    func value() async throws(VFSError) -> Value {
        try await withCheckedContinuation { continuation in
            let result: Result<Value, VFSError>? = state.withLock { state in
                if case .resolved(let result) = state { return result }
                state = .awaited(continuation)
                return nil
            }
            if let result { continuation.resume(returning: result) }
        }.get()
    }
}
