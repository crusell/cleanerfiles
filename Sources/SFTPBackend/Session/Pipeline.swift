import Diagnostics
import Foundation
import SSHTransport
import Synchronization
import VFS

private let log = Log(.sftpBackend)

/// protocols.md section 2.4. The time in which the Mac sleeps does not count.
struct SFTPTimeLimits: Sendable {
    var reply: Duration = .seconds(30)
    var dataStall: Duration = .seconds(60)
    /// Of a request that is answered only after the work is done: fsync@openssh.com.
    var slowReply: Duration = .seconds(120)
    /// How long an abort waits for its clean-up, so that it returns within the 1 s of a cancellation.
    var abort: Duration = .milliseconds(500)
}

/// The reply to a request that is started now and waited for later. The caller makes it, so that it can note it down
/// before it starts the request. It keeps the reply.
final class SFTPPendingReply: Sendable {
    private struct State {
        /// Of the request; nil until it is started.
        var id: UInt32?
        var result: Result<SFTPReply, VFSError>?
        var waiters: [Int: CheckedContinuation<SFTPReply, any Error>] = [:]
        var lastWaiter = 0
    }

    private let state = Mutex(State())

    init() {}

    /// Throws only VFSError. A cancelled caller gets `cancelled` at once, also when the reply is there; the request goes
    /// on. Can be called again, and by several tasks at the same time.
    func value() async throws -> SFTPReply {
        let waiter = state.withLock { state in
            state.lastWaiter += 1
            return state.lastWaiter
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<SFTPReply, VFSError>? in
                    // Under the lock, because the handler below finds only a waiter that is in the list.
                    if Task.isCancelled { return .failure(.cancelled) }
                    if state.result == nil { state.waiters[waiter] = continuation }
                    return state.result
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let continuation = state.withLock { $0.waiters.removeValue(forKey: waiter) }
            continuation?.resume(throwing: VFSError.cancelled)
        }
    }

    /// For tests.
    var waiterCount: Int { state.withLock { $0.waiters.count } }

    fileprivate var id: UInt32? { state.withLock { $0.id } }
    fileprivate var hasEnded: Bool { state.withLock { $0.result != nil } }

    fileprivate func started(as id: UInt32) {
        state.withLock { $0.id = id }
    }

    /// Only the first result counts.
    fileprivate func end(with result: Result<SFTPReply, VFSError>) {
        let waiters = state.withLock { state in
            guard state.result == nil else { return [CheckedContinuation<SFTPReply, any Error>]() }
            state.result = result
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in waiters { waiter.resume(with: result) }
    }
}

/// The session actor of SFTP (architecture.md section 9). It sends requests over one channel, a limited number at a
/// time, and hands each reply to the caller whose id it carries. The first failure is final.
///
/// Cancelling a task within `read` or `write` of the channel ends the `ssh` behind it. So a task of our own reads and
/// another one writes, and a caller only waits for its reply.
actor SFTPPipeline {
    static let maximumRequests = 64
    /// Bytes, all outstanding requests together.
    static let maximumPayload = 8 << 20
    /// One READ or WRITE.
    static let maximumRequestPayload = 256 << 10
    /// While so many replies are still to be discarded, nothing new is sent. A full window can be cancelled on top of
    /// 63 of them, so there are at most 127, for which the server may still send just under 24 MiB.
    static let maximumDiscarded = 64

    private let channel: any SSHChannel
    private let timeLimits: SFTPTimeLimits
    private let clock: any Clock<Duration>
    /// Since the pipeline was made.
    private let time: @Sendable () -> Duration

    /// Of the next call, if no other call has it. Not private, for tests.
    var nextID: UInt32 = 0
    private var calls = CallTable()
    /// Calls that wait for the window, and then those that wait for the writer, each in the order of the calls.
    private var waiting: [UInt32?] = []
    private var queue: [UInt32?] = []

    private var decoder = SFTPPacketDecoder<SFTPReply>()
    private var reader: Task<Void, Never>?
    /// nil when there is nothing to write.
    private var writer: Task<Void, Never>?
    /// When the write that runs was started.
    private var writeStart: Duration?
    private var lastRead = Duration.zero
    private var lastWrite = Duration.zero
    /// For the earliest deadline.
    private var timer: (task: Task<Void, Never>, deadline: Duration)?

    private var failure: VFSError?
    private var closing: Task<Void, Never>?

    init<C: Clock<Duration>>(
        channel: any SSHChannel, timeLimits: SFTPTimeLimits = SFTPTimeLimits(), clock: C = SuspendingClock()
    ) {
        self.channel = channel
        self.timeLimits = timeLimits
        self.clock = clock
        let start = clock.now
        time = { start.duration(to: clock.now) }
    }

    /// The tasks hold the pipeline weakly. Cancelling the reader ends the `ssh`. The caller of `request` holds the
    /// pipeline, but whoever waits for a started request may not.
    deinit {
        reader?.cancel()
        writer?.cancel()
        timer?.task.cancel()
        for call in calls.all { call.caller?.end(with: .failure(.connectionLost)) }
    }

    /// For tests.
    var load: (waiting: Int, outstanding: Int, payload: Int, discarded: Int) {
        (waiting.count, calls.outstanding, calls.payload, calls.discarded)
    }

    // MARK: Requests

    /// Starts the reader, sends INIT with version 3 and returns what VERSION says. Call it once, before any request.
    /// Throws `unsupported` when the server has no SFTP.
    func handshake() async throws -> (version: UInt32, extensions: [SFTPExtensionPair]) {
        precondition(reader == nil)
        reader = Task { [weak self, channel] in
            do {
                while let data = try await channel.read(upTo: 256 << 10) {
                    guard await self?.received(data) == true else { return }
                }
                await self?.receivedEndOfFile()
            } catch {
                await self?.end(with: error as? VFSError ?? .connectionLost)
            }
        }
        let reply = try await reply(to: .initialize(version: 3, extensions: []), id: nil, isSlow: false)
        guard case .version(let version, let extensions) = reply else {
            preconditionFailure("Only VERSION has no id")
        }
        return (version, extensions)
    }

    /// The reply as the server sent it, a STATUS of any code included. Throws only VFSError. `make` gets the id.
    /// `isSlow`: the limit is `slowReply`.
    ///
    /// A cancelled caller gets `cancelled` at once. The reply to a request that was already sent is discarded, and a
    /// handle in it is closed here. But a reply that arrives before the cancellation is returned, a HANDLE included:
    /// then the caller has to close it, and not in its own task, because a cancelled task can send no CLOSE.
    func request(isSlow: Bool = false, _ make: @Sendable (UInt32) -> SFTPRequest) async throws -> SFTPReply {
        let id = takeID()
        return try await reply(to: make(id), id: id, isSlow: isSlow)
    }

    private func reply(to request: SFTPRequest, id: UInt32?, isSlow: Bool) async throws -> SFTPReply {
        precondition(request.payload <= Self.maximumRequestPayload)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let failure {
                    continuation.resume(throwing: failure)
                } else if Task.isCancelled {
                    // The handler below may have looked for the call already.
                    continuation.resume(throwing: VFSError.cancelled)
                } else {
                    add(Call(request, .request(continuation), isSlow: isSlow), id: id)
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    /// The request is behind all earlier ones when this returns, so requests that one caller starts one after the other
    /// are sent in that order. Ignores the cancellation of the caller. Sends nothing if `reply` was withdrawn before. A
    /// reply is used for one request only.
    ///
    /// The request is outstanding until its reply comes, whether or not anybody waits. So a handle in the reply is for
    /// the caller to close.
    func start(_ reply: SFTPPendingReply, _ make: @Sendable (UInt32) -> SFTPRequest) {
        precondition(reply.id == nil, "A reply is used for one request only")
        guard !reply.hasEnded else { return }
        if let failure { return reply.end(with: .failure(failure)) }
        let id = takeID()
        let request = make(id)
        precondition(request.payload <= Self.maximumRequestPayload)
        reply.started(as: id)
        add(Call(request, .started(reply)), id: id)
    }

    /// Takes back, in one step, those of these requests that were not given to the channel yet, also those that have not
    /// been started yet: they end with `cancelled` and are never sent. The others stay, and their replies still come.
    ///
    /// The caller is another actor, so a `start` of it can be on its way while this runs. It must send nothing, or a
    /// WRITE would go out behind withdrawn ones and leave a gap in the file.
    func withdraw(_ replies: [SFTPPendingReply]) {
        var withdrawn: Set<UInt32?> = []
        // The id of a reply that has ended may belong to another call by now.
        for reply in replies where !reply.hasEnded {
            if let id = reply.id {
                if case .written = calls[id]?.stage { continue }
                calls[id] = nil
                withdrawn.insert(id)
            }
            reply.end(with: .failure(.cancelled))
        }
        waiting.removeAll { withdrawn.contains($0) }
        queue.removeAll { withdrawn.contains($0) }
        admit()
    }

    /// Whether `task` ended within timeLimits.abort by the clock of the pipeline. Does not cancel `task`. Works, and
    /// waits, in a cancelled caller too.
    nonisolated func endsInTime(_ task: Task<Void, Never>) async -> Bool {
        // Tasks of their own, because the cancellation of the caller would reach the children of a group.
        let timer = Task { [clock, limit = timeLimits.abort] in (try? await clock.sleep(for: limit)) != nil }
        Task {
            await task.value
            timer.cancel()
        }
        let isTimeUp = await timer.value
        return !isTimeUp
    }

    private func add(_ call: Call, id: UInt32?) {
        calls[id] = call
        waiting.append(id)
        admit()
    }

    private func takeID() -> UInt32 {
        while calls[nextID] != nil { nextID &+= 1 }
        defer { nextID &+= 1 }
        return nextID
    }

    private func cancel(_ id: UInt32?) {
        guard var call = calls[id], let caller = call.caller else { return }
        switch call.stage {
        case .waiting:
            waiting.removeAll { $0 == id }
            calls[id] = nil
        case .queued:
            queue.removeAll { $0 == id }
            calls[id] = nil
        case .written:
            call.caller = nil
            calls[id] = call
        }
        caller.end(with: .failure(.cancelled))
        admit()
    }

    /// Lets calls into the window, strictly in their order, and starts the writer if there is something to write.
    private func admit() {
        while let id = waiting.first, var call = calls[id], calls.outstanding < Self.maximumRequests,
            calls.payload + call.payload <= Self.maximumPayload, calls.discarded < Self.maximumDiscarded
        {
            waiting.removeFirst()
            call.stage = .queued
            calls[id] = call
            queue.append(id)
        }
        guard writer == nil, !queue.isEmpty else { return }
        writer = Task { [weak self, channel] in
            while let request = await self?.nextToWrite() {
                do {
                    try await channel.write(request.encoded())
                } catch {
                    await self?.writeFailed(error as? VFSError ?? .connectionLost)
                    return
                }
                await self?.wrote()
            }
        }
    }

    // MARK: Writer

    /// The clock of the call starts here, so it covers a write that is held up.
    private func nextToWrite() -> SFTPRequest? {
        guard !queue.isEmpty else {
            writer = nil
            return nil
        }
        let id = queue.removeFirst()
        guard var call = calls[id], let request = call.request else { preconditionFailure("A queued call is known") }
        let now = time()
        call.request = nil
        call.stage = .written(at: now)
        calls[id] = call
        writeStart = now
        if let deadline = deadline(of: call) { startTimer(for: deadline) }
        return request
    }

    private func wrote() {
        lastWrite = time()
        writeStart = nil
        stopTimerIfIdle()
    }

    private func writeFailed(_ error: VFSError) {
        writer = nil
        writeStart = nil
        // A server without SFTP closes its input before its output, and then the reader finds out what happened.
        if !awaitsVersion { end(with: error) }
    }

    // MARK: Reader

    /// False when the session has failed.
    private func received(_ data: Data) -> Bool {
        guard failure == nil else { return false }
        lastRead = time()
        decoder.append(data)
        do {
            // All of them, because the decoder does not limit what it keeps.
            while let reply = try decoder.next() { try deliver(reply) }
        } catch {
            end(with: error as? VFSError ?? .connectionLost)
            return false
        }
        admit()
        stopTimerIfIdle()
        return true
    }

    private func deliver(_ reply: SFTPReply) throws {
        guard let call = calls[reply.id], case .written = call.stage else {
            throw VFSError.protocolViolation(detail: "SFTP reply to no request")
        }
        calls[reply.id] = nil
        // The timer may be set for the slow request, and the others are back at their own limits.
        if call.isSlow { checkDeadlines() }
        if let caller = call.caller {
            caller.end(with: .success(reply))
        } else if call.opensHandle, case .handle(_, let handle) = reply {
            // Nobody else knows the handle, and it would stay open as long as the session. The CLOSE takes the place of
            // the cancelled call, so it waits for no window.
            let id = takeID()
            var close = Call(.close(id: id, handle: handle), nil)
            close.stage = .queued
            calls[id] = close
            queue.append(id)
        }
    }

    /// INIT is the only call without an id, and VERSION takes it out of the table.
    private var awaitsVersion: Bool { calls[nil] != nil }

    private func receivedEndOfFile() {
        // Before VERSION it means that the server has no SFTP: the channel throws if the connection itself was lost.
        end(with: awaitsVersion ? .unsupported(operation: "sftp subsystem") : .connectionLost)
    }

    // MARK: Time-outs

    // They count from the last progress, so that a small request behind megabytes of other replies on a slow link does
    // not end the session.

    private func deadline(of call: Call) -> Duration? {
        guard case .written(let start) = call.stage else { return nil }
        if call.isSlow { return max(start, lastRead) + timeLimits.slowReply }
        return call.isData ? stallDeadline(from: start) : max(start, lastRead) + timeLimits.reply
    }

    private func stallDeadline(from start: Duration) -> Duration {
        max(start, lastRead, lastWrite) + timeLimits.dataStall
    }

    private func startTimer(for deadline: Duration) {
        if let timer, timer.deadline <= deadline { return }
        timer?.task.cancel()
        let task = Task { [weak self, clock, time] in
            guard (try? await clock.sleep(for: deadline - time())) != nil else { return }
            await self?.checkDeadlines()
        }
        timer = (task, deadline)
    }

    private func checkDeadlines() {
        timer?.task.cancel()
        timer = nil
        // OpenSSH answers one request of a channel after the other, and takes no more input meanwhile. So as long as a
        // slow request has no reply, silence says nothing about the others, and its deadline is the only one.
        var deadlines = calls.all.filter(\.isSlow).compactMap(deadline)
        if deadlines.isEmpty {
            deadlines = calls.all.compactMap(deadline)
            // The reply to a packet may come before all of it is written.
            if let writeStart { deadlines.append(stallDeadline(from: writeStart)) }
        }
        guard let earliest = deadlines.min() else { return }
        if earliest <= time() {
            end(with: .timedOut)
        } else {
            startTimer(for: earliest)
        }
    }

    private func stopTimerIfIdle() {
        // What is in the window or to be discarded was written, unless it is still in the queue.
        guard calls.outstanding + calls.discarded == queue.count, writeStart == nil else { return }
        timer?.task.cancel()
        timer = nil
    }

    // MARK: The end

    /// Fails what is pending with connectionLost and returns when the channel is closed. More calls wait as well.
    func close() async {
        end(with: .connectionLost, isWanted: true)
        await closing?.value
    }

    /// Ends the session because of something a caller found in a reply.
    func fail(_ error: VFSError) {
        end(with: error)
    }

    /// Only the first call does something.
    private func end(with error: VFSError, isWanted: Bool = false) {
        guard failure == nil else { return }
        failure = error
        if !isWanted { log.warning("The SFTP session has failed: \(.public(error.kind))") }
        let ended = calls.all
        calls = CallTable()
        waiting = []
        queue = []
        decoder = SFTPPacketDecoder()
        timer?.task.cancel()
        timer = nil
        // No reply counts any more. This ends `ssh` at once, which otherwise uses all of its time to end when the server is
        // silent or the link slow. An abort has waited before, and both together would pass the 1 s of a cancellation.
        if !ended.isEmpty { reader?.cancel() }
        // Ends the reader and the writer too.
        closing = Task { [channel] in _ = await channel.close() }
        for call in ended { call.caller?.end(with: .failure(error)) }
    }
}

// MARK: - Calls

private struct Call {
    enum Stage {
        /// For the window.
        case waiting
        /// In the window, but not yet given to the channel.
        case queued
        /// Given to the channel at that time. The write may still run.
        case written(at: Duration)
    }

    enum Caller {
        case request(CheckedContinuation<SFTPReply, any Error>)
        case started(SFTPPendingReply)

        func end(with result: Result<SFTPReply, VFSError>) {
            switch self {
            case .request(let continuation): continuation.resume(with: result)
            case .started(let reply): reply.end(with: result)
            }
        }
    }

    /// nil once it was given to the channel, so that the table does not keep the data of a WRITE.
    var request: SFTPRequest?
    /// nil if the reply is to be discarded, which is never so for a started request. It is ended only after the call has
    /// left the table or lost it.
    var caller: Caller?
    var stage = Stage.waiting
    let payload: Int
    /// READ and WRITE.
    let isData: Bool
    /// Its limit is `slowReply`.
    let isSlow: Bool
    /// OPEN and OPENDIR. A HANDLE in reply to anything else, our own CLOSE included, is not closed, or a server could
    /// keep the session busy for ever.
    let opensHandle: Bool

    init(_ request: SFTPRequest, _ caller: Caller?, isSlow: Bool = false) {
        self.request = request
        self.caller = caller
        self.isSlow = isSlow
        payload = request.payload
        switch request {
        case .read, .write: (isData, opensHandle) = (true, false)
        case .open, .opendir: (isData, opensHandle) = (false, true)
        default: (isData, opensHandle) = (false, false)
        }
    }
}

/// Every call that has not ended, by the id on the wire. INIT has none, and nor has the VERSION that answers it.
private struct CallTable {
    private var calls: [UInt32?: Call] = [:]
    /// In the window, with their payload.
    private(set) var outstanding = 0
    private(set) var payload = 0
    /// Without a caller. They are outside the window.
    private(set) var discarded = 0

    var all: some Collection<Call> { calls.values }

    subscript(id: UInt32?) -> Call? {
        get { calls[id] }
        set {
            count(calls[id], -1)
            count(newValue, 1)
            calls[id] = newValue
        }
    }

    private mutating func count(_ call: Call?, _ sign: Int) {
        guard let call else { return }
        if case .waiting = call.stage { return }
        if call.caller == nil {
            discarded += sign
        } else {
            outstanding += sign
            payload += sign * call.payload
        }
    }
}

extension SFTPRequest {
    /// The bytes that it carries or asks for.
    fileprivate var payload: Int {
        switch self {
        case .read(_, _, _, let length): Int(length)
        case .write(_, _, _, let data): data.count
        default: 0
        }
    }
}

extension SFTPReply {
    /// nil for VERSION.
    var id: UInt32? {
        switch self {
        case .version: nil
        case .status(let id, _, _), .handle(let id, _), .data(let id, _), .name(let id, _), .attributes(let id, _),
            .extendedReply(let id, _):
            id
        }
    }
}

extension VFSError {
    /// For the log: without any text that came with the error.
    fileprivate var kind: String {
        switch self {
        case .connectionLost: "the connection was lost"
        case .timedOut: "the server did not answer in time"
        case .serverBusy: "the server is busy"
        case .protocolViolation: "the server broke the protocol"
        case .unsupported: "the server does not support what a session needs"
        default: "another error"
        }
    }
}
