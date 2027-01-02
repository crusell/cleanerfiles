import Foundation
import NIOCore
import VFS

// Downloads and uploads (protocols.md section 6.3). The turn of the session is taken before the first command and is
// given back when the final reply has come or the control connection is lost, so no other command can get that reply.
//
// A server can refuse the TLS session of a data connection, perhaps because it has expired. The transfer is then
// repeated once, over a new control connection (protocols.md section 6.2). `FTPSession.failure` alone decides about it.

extension FTPSession {
    /// `argument` nil sends the command alone, such as LIST. A line break in it is `nameInvalid`, and nothing is sent.
    /// `preparations` are sent right before the command, in the same turn. The transfer fails with the error of one that
    /// is refused.
    func download(
        _ command: String, _ argument: [UInt8]? = nil, after preparations: [FTPCommand] = []
    ) async throws -> any ByteSource {
        DownloadSource(try await transfer(.download, command, argument, preparations))
    }

    /// The arguments as for `download`.
    func upload(
        _ command: String, _ argument: [UInt8]? = nil, after preparations: [FTPCommand] = []
    ) async throws -> any ByteSink {
        UploadSink(try await transfer(.upload, command, argument, preparations))
    }

    private func transfer(
        _ direction: DataConnection.Direction, _ command: String, _ argument: [UInt8]?,
        _ preparations: [FTPCommand]
    ) async throws -> RepeatableTransfer {
        let request = TransferRequest(
            direction: direction, command: command, line: try Self.line(command, argument),
            preparations: try preparations.map { ($0, try $0.line) }, isRepeat: false)
        do {
            return RepeatableTransfer(try await start(request))
        } catch is RefusedSession {
            return RepeatableTransfer(try await start(request.repeated))
        }
    }

    /// Throws `RefusedSession` or a `VFSError`. In both cases this attempt gives its own turn back.
    fileprivate func start(_ request: TransferRequest) async throws -> Transfer {
        let id = try await takeTurn()
        defer { openingData[id] = nil }
        let transfer: Transfer
        var opened: DataConnection?
        var refusal: Reply?
        do {
            // The refused attempt has ended: it had the turn before.
            if request.isRepeat { try await reconnect() }
            // Before the first command: without its TLS an FTPS session sends nothing.
            let data = DataConnection(request.direction, on: connection.loop, tls: try dataTLS())
            opened = data
            openingData[id] = data
            switch mode {
            case .passive: try await connectPassively(data)
            case .active: try await listenActively(data)
            }
            // Not kept in `refusal`, which is about the command of the transfer.
            if let (reply, index) = try await exchange(request.preparations), reply.code >= 400,
                !request.preparations[index].0.canBeRefused
            {
                throw reply.refusal(of: request.preparations[index].0.name)
            }
            // The transfer stays with this control connection, whatever the session has later.
            let connection = connection
            // The server can keep the offset of a `REST` for the next transfer.
            let (first, last) = try await exchange(isPrepared: !request.preparations.isEmpty) {
                try await connection.start(request.line)
            }
            guard first.code < 300 else {
                refusal = first
                throw first.refusal(of: request.command)
            }
            transfer = Transfer(session: self, connection: connection, data: data, last: last, request: request)
            observe(last, on: connection, of: data, request)
        } catch {
            // `observe` has not been called.
            guard let opened else {
                endTurn()
                throw error
            }
            if mode == .passive { hasLeftConnection = true }
            // Before the wait for a handshake, which the next command does not need.
            let connection = connection
            endTurn()
            let error = vfsError(error)
            // The reply can come before the certificate, but after a timeout that has had its time.
            if error != .cancelled, error != .timedOut {
                opened.endAfterHandshake(error)
                try? await withLimit(
                    limits.connect, by: clock, ending: { opened.end($0) }, { await opened.handshakeEnded() })
            }
            let final = await failure(error, reply: refusal, of: request, on: connection, opened)
            opened.end(.connectionLost)
            throw final
        }
        // The server can dial before or after its first reply, and it answers the TLS handshake only after the command.
        // From here on the final reply gives the turn back.
        if mode == .active || isSecure { try await transfer.waitUntilOpened() }
        return transfer
    }

    /// What the caller gets for a failed attempt: a `VFSError`, or `RefusedSession` if the attempt is to be repeated.
    /// `error` is what went wrong first. `reply` is the final reply to the command of the transfer, if it came.
    fileprivate nonisolated func failure(
        _ error: VFSError, reply: Reply?, of request: TransferRequest, on connection: ControlConnection,
        _ data: DataConnection
    ) async -> any Error {
        if error == .cancelled || Task.isCancelled { return VFSError.cancelled }
        // No reply may hide it, or the transfer would be repeated.
        if let rejection = await data.certificateError() { return rejection }
        if error == .timedOut || error.isCertificateRejection { return error }

        let refusal = reply.flatMap { $0.code >= 300 ? $0 : nil }
        let ordinary = refusal?.refusal(of: request.command) ?? error
        let state = await data.state()
        guard isSecure, Self.hasRefusedSession(refusal?.code, request.direction, state) else { return ordinary }
        // Its session was new, so another try would not help, whatever was sent.
        if request.isRepeat { return refusal?.asError ?? error }
        guard state.hasCarriedData else { return RefusedSession() }
        // Or every new try of the caller would offer the same session.
        connection.end(.connectionLost)
        return VFSError.connectionLost
    }

    /// Whether the server has refused the TLS session of a data connection that ended in `state`. `code` is that of its
    /// final reply, nil if none came.
    static func hasRefusedSession(
        _ code: Int?, _ direction: DataConnection.Direction, _ state: DataConnection.State
    ) -> Bool {
        if state.hasCarriedData {
            // With any other reply an alert is only the way in which the server stops an upload, such as for a full disk.
            guard direction == .upload, [nil, 425, 426, 522].contains(code) else { return false }
        }
        // Without a TCP connection 425 is about that connection.
        return code == 522 || code == 425 && state.isConnected || state.hasAlert
    }

    private func connectPassively(_ data: DataConnection) async throws {
        let port = try await passivePort()
        let target = passiveTarget(peer: try await connection.addresses().peer, port: port)
        try await withLimit(
            limits.connect, by: clock, ending: { data.end($0) }, { try await data.connect(to: target) })
    }

    private func passivePort() async throws -> Int {
        if !refusesEPSV {
            let reply = try await exchange { try await connection.send(CommandLine("EPSV")) }
            if reply.code == 229 { return try reply.passivePort() }
            try checkPorts(reply)
            refusesEPSV = true
        }
        let reply = try await exchange { try await connection.send(CommandLine("PASV")) }
        try checkPorts(reply)
        guard reply.code == 227 else { throw reply.refusal(of: "PASV") }
        return try reply.passivePort()
    }

    /// The server closes the connection after this reply, so it gets no other command.
    private func checkPorts(_ reply: Reply) throws {
        guard reply.saysPortsInUse else { return }
        connection.end(.connectionLost)
        throw VFSError.serverBusy()
    }

    /// Returns before the server has dialled, which it does only after the command that starts the transfer.
    private func listenActively(_ data: DataConnection) async throws {
        let (local, peer) = try await connection.addresses()
        let port = try await data.listen(on: local, for: peer)
        try await announce(local, port: port)
    }

    /// Tells the server where to dial.
    private func announce(_ address: SocketAddress, port: Int) async throws {
        let argument = portArgument(of: address, port: port)
        if !refusesEPRT {
            let line = try Self.line("EPRT", Array(extendedPortArgument(of: address, port: port).utf8))
            let reply = try await exchange { try await connection.send(line) }
            guard reply.code >= 300 else { return }
            guard argument != nil else { throw reply.refusal(of: "EPRT") }
            refusesEPRT = true
        }
        let line = try Self.line("PORT", argument.map { Array($0.utf8) })
        let reply = try await exchange { try await connection.send(line) }
        guard reply.code < 300 else { throw reply.refusal(of: "PORT") }
    }

    /// Sends `NOOP` until the final reply. Then ends the data connection if that reply says that the transfer has
    /// failed, and gives the turn back.
    private func observe(
        _ last: EventLoopFuture<Reply>, on connection: ControlConnection, of data: DataConnection,
        _ request: TransferRequest
    ) {
        let keepAlive = Task { [clock, interval = limits.keepAlive, isOn = keepsAliveDuringTransfers] in
            while isOn {
                try await clock.sleep(for: interval)
                connection.sendKeepAlive()
            }
        }
        last.whenComplete { [weak self, clock, abortLimit = limits.abort] result in
            keepAlive.cancel()
            // A certificate that is rejected must give the first error, and the two connections have no common order. In the
            // next turn of the loop, because the server's part of the handshake can have come together with the reply.
            let end = { @Sendable (error: VFSError) in data.loop.execute { data.endAfterHandshake(error) } }
            switch result {
            case .success(let reply) where reply.code >= 300:
                let error = reply.refusal(of: request.command)
                switch request.direction {
                case .upload: end(error)
                case .download: data.endWhenIdle(error, interval: abortLimit, by: clock)
                }
            // Does nothing if the upload has closed the data connection. If not, the file cannot be complete.
            // At once, because the upload could otherwise still end in order.
            case .success: if request.direction == .upload { data.endAfterHandshake(.connectionLost) }
            case .failure(let error): end(vfsError(error))
            }
            let isLost = if case .failure = result { true } else { false }
            Task { await self?.endTransfer(isLost: isLost) }
        }
    }
}

/// What a transfer needs to begin, and to begin again.
private struct TransferRequest {
    let direction: DataConnection.Direction
    let command: String
    let line: CommandLine
    /// Sent right before `line`, also by a repeat: the new control connection knows nothing of the old one.
    let preparations: [(FTPCommand, CommandLine)]
    /// The one repeat that a transfer can have, over a new control connection.
    var isRepeat: Bool

    var repeated: Self {
        var request = self
        request.isRepeat = true
        return request
    }
}

/// The server has refused the TLS session of the data connection, and no byte of the file was sent or received. It never
/// leaves this file: the transfer is repeated.
private struct RefusedSession: Error {}

/// One attempt at a transfer. Every call that throws has also abandoned it. The error is that of `FTPSession.failure`.
private struct Transfer {
    /// Kept, because the session closes its connection when nobody uses it.
    let session: FTPSession
    /// Never the session's present one: a late end of this transfer must not touch a newer connection.
    let connection: ControlConnection
    let data: DataConnection
    let last: EventLoopFuture<Reply>
    let request: TransferRequest

    /// Waits until the server has dialled in active mode, and with TLS until the certificate was checked.
    func waitUntilOpened() async throws {
        try await waitForData(session.limits.connect) { try await data.opened() }
    }

    /// The next bytes of a download. nil at the end of the data, which is not yet the success of the transfer.
    func read() async throws -> ByteBuffer? {
        try await waitForData { try await data.read() }
    }

    func write(_ bytes: ByteBuffer) async throws {
        // A slow connection can need longer than the limit for one piece.
        try await waitForData(unless: { await data.hasMoved() }, { try await data.write(bytes) })
    }

    /// Closes the data connection of an upload after the last flush.
    func closeData() async throws {
        try await waitForData { try await data.finish() }
    }

    /// Waits for the final reply after the end of the data.
    func waitForSuccess() async throws {
        let reply: Reply
        do {
            reply = try await withLimit(
                session.limits.reply, by: session.clock,
                // `finalReply` sees to the cancellation.
                ending: { [connection] in if $0 == .timedOut { connection.end($0) } },
                finalReply)
        } catch {
            let error = vfsError(error)
            abandon(error)
            throw await failure(error, reply: nil)
        }
        guard reply.code < 300 else { throw await failure(reply.refusal(of: request.command), reply: reply) }
    }

    /// Closes the data connection at once, without `ABOR`. The final reply, whatever it says, still gives the turn
    /// back. If it does not come in time, the control connection ends.
    func abandon(_ error: VFSError) {
        data.end(error)
        let limit = Task { [connection, clock = session.clock, time = session.limits.abort] in
            try await clock.sleep(for: time)
            connection.end(.connectionLost)
        }
        last.whenComplete { _ in limit.cancel() }
    }

    /// Runs `body`, which waits for the server on the data connection, for as long as `limit`, or else the limit of a
    /// data stall. `isMoving` as for `withLimit`.
    private func waitForData<T: Sendable>(
        _ limit: Duration? = nil, unless isMoving: @escaping @Sendable () async -> Bool = { false },
        _ body: () async throws -> T
    ) async throws -> T {
        do {
            return try await withLimit(
                limit ?? session.limits.dataStall, by: session.clock, unless: isMoving,
                ending: { [data] in data.end($0) }, body)
        } catch {
            let error = vfsError(error)
            abandon(error)
            var reply: Reply?
            if error != .cancelled, error != .timedOut, await data.certificateError() == nil {
                // The server can say why it closed the data connection.
                reply = try? await finalReply()
            }
            throw await failure(error, reply: reply)
        }
    }

    private func failure(_ error: VFSError, reply: Reply?) async -> any Error {
        await session.failure(error, reply: reply, of: request, on: connection, data)
    }

    /// Has no time limit of its own.
    private func finalReply() async throws -> Reply {
        // Its own promise, because a wait for `last` cannot be cancelled.
        let waiter = last.eventLoop.makePromise(of: Reply.self)
        last.cascade(to: waiter)
        return try await withTaskCancellationHandler {
            try await waiter.futureResult.get()
        } onCancel: {
            waiter.fail(VFSError.cancelled)
        }
    }
}

/// The transfer behind a source or a sink. If the server refuses its TLS session, the call that finds it repeats the
/// transfer and goes on with the new one. That call has not handed over its bytes, and none before it had any.
private actor RepeatableTransfer {
    private var transfer: Transfer
    /// Runs in a task of its own, so that `end` can cancel it.
    private var repetition: Task<Transfer, any Error>?
    /// It has succeeded, failed or been ended. Nothing is repeated any more.
    private var isOver = false

    init(_ transfer: Transfer) {
        self.transfer = transfer
    }

    /// Without an end, or the session would never get its turn back.
    deinit {
        if !isOver { transfer.abandon(.cancelled) }
    }

    /// The next bytes of a download. nil when it is complete.
    func read() async throws -> ByteBuffer? {
        let piece = try await run { transfer -> ByteBuffer? in
            if let piece = try await transfer.read() { return piece }
            try await transfer.waitForSuccess()
            return nil
        }
        if piece == nil { isOver = true }
        return piece
    }

    func write(_ bytes: ByteBuffer) async throws {
        try await run { try await $0.write(bytes) }
    }

    /// Completes an upload.
    func finish() async throws {
        try await run {
            try await $0.closeData()
            try await $0.waitForSuccess()
        }
        isOver = true
    }

    /// Closes the data connection at once, or ends the repeat. After that no command of this transfer is sent.
    func end() async {
        isOver = true
        var last = transfer
        if let repetition {
            repetition.cancel()
            // It can have succeeded all the same.
            if let late = try? await repetition.value { last = late }
        }
        last.abandon(.cancelled)
        transfer = last
    }

    /// `end`, and waits for the final reply or the end of the control connection.
    func abort() async {
        await end()
        _ = try? await transfer.last.get()
    }

    private func run<T: Sendable>(_ body: (Transfer) async throws -> T) async throws -> T {
        do {
            do {
                return try await body(transfer)
            } catch is RefusedSession {
                return try await body(try await startAgain())
            }
        } catch {
            isOver = true
            throw error
        }
    }

    private func startAgain() async throws -> Transfer {
        guard !isOver else { throw VFSError.cancelled }
        let repetition = Task { [transfer] in try await transfer.session.start(transfer.request.repeated) }
        self.repetition = repetition
        transfer = try await withTaskCancellationHandler {
            try await repetition.value
        } onCancel: {
            repetition.cancel()
        }
        // `end` abandons the new one.
        guard !isOver else { throw VFSError.cancelled }
        self.repetition = nil
        return transfer
    }
}

/// One `read` at a time. `close` can come at any time.
private actor DownloadSource: ByteSource {
    private let transfer: RepeatableTransfer
    /// What is left of the last piece.
    private var rest = ByteBuffer()
    /// nil while the transfer runs.
    private var end: Result<Void, VFSError>?
    private var isReading = false

    init(_ transfer: RepeatableTransfer) {
        self.transfer = transfer
    }

    func read(upTo count: Int) async throws -> Data? {
        if let end {
            try end.get()
            return nil
        }
        // The two would share `rest`, and bytes would be lost.
        guard !isReading else { throw VFSError.other(domain: "ftp", code: 0, message: "two reads at once") }
        isReading = true
        defer { isReading = false }
        do {
            if rest.readableBytes == 0 {
                guard let piece = try await transfer.read() else {
                    end = .success(())
                    return nil
                }
                rest = piece
            }
        } catch {
            end = .failure(vfsError(error))
            throw error
        }
        return rest.readSlice(length: min(count, rest.readableBytes)).map { Data($0.readableBytesView) }
    }

    func close() async {
        guard end == nil else { return }
        end = .failure(.cancelled)
        await transfer.end()
    }
}

/// One `write` at a time. `abort` can come at any time.
private actor UploadSink: ByteSink {
    private static let pieceSize = 64 * 1024

    private let transfer: RepeatableTransfer
    private var failure: VFSError?

    init(_ transfer: RepeatableTransfer) {
        self.transfer = transfer
    }

    func write(_ data: Data) async throws {
        try await attempt {
            var rest = data[...]
            while !rest.isEmpty {
                let piece = rest.prefix(Self.pieceSize)
                rest = rest.dropFirst(piece.count)
                try await transfer.write(ByteBuffer(bytes: piece))
            }
        }
    }

    func finish() async throws {
        try await attempt { try await transfer.finish() }
    }

    func abort() async {
        await transfer.abort()
    }

    /// The first failure stays, so that nothing is sent after a gap.
    private func attempt(_ body: () async throws -> Void) async throws {
        if let failure { throw failure }
        do {
            try await body()
        } catch {
            failure = vfsError(error)
            throw error
        }
    }
}

/// Everything here throws `VFSError` already.
private func vfsError(_ error: any Error) -> VFSError {
    error as? VFSError ?? .connectionLost
}
