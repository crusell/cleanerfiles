import Foundation
import NIOCore
import VFS

// Downloads and uploads (protocols.md section 6.3). The turn of the session is taken before the first command and is
// given back when the final reply has come or the control connection is lost, so no other command can get that reply.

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
    ) async throws -> Transfer {
        // A data connection in clear text would break `PROT P`. M5-T08 replaces this with TLS.
        guard !isSecure else { throw VFSError.unsupported(operation: "FTPS data connections") }
        let line = try Self.line(command, argument)
        let before = try preparations.map { ($0, try $0.line) }
        try await takeTurn()
        let transfer: Transfer
        var opened: DataConnection?
        do {
            let data = try await mode == .passive ? openPassively(direction) : listenActively(direction)
            opened = data
            if let (reply, index) = try await exchange(before), reply.code >= 400, !preparations[index].canBeRefused {
                throw reply.refusal(of: preparations[index].name)
            }
            // The server can keep the offset of a `REST` for the next transfer.
            let (first, last) = try await exchange(isPrepared: !before.isEmpty) { try await connection.start(line) }
            guard first.code < 300 else { throw first.refusal(of: command) }
            transfer = Transfer(session: self, data: data, last: last, command: command)
            observe(last, of: data, direction, command: command)
        } catch {
            // `observe` has not been called.
            opened?.end(.connectionLost)
            endTurn()
            throw error
        }
        // The server can dial before or after its first reply. From here on the final reply gives the turn back.
        if mode == .active { try await transfer.waitForDial() }
        return transfer
    }

    private func openPassively(_ direction: DataConnection.Direction) async throws -> DataConnection {
        let port = try await passivePort()
        let target = passiveTarget(peer: try await connection.addresses().peer, port: port)
        let data = DataConnection(direction, on: connection.loop)
        try await withLimit(
            limits.connect, by: clock, ending: { data.end($0) }, { try await data.connect(to: target) })
        return data
    }

    private func passivePort() async throws -> Int {
        if !refusesEPSV {
            let reply = try await exchange { try await connection.send(CommandLine("EPSV")) }
            if reply.code == 229 { return try reply.passivePort() }
            refusesEPSV = true
        }
        let reply = try await exchange { try await connection.send(CommandLine("PASV")) }
        guard reply.code == 227 else { throw reply.refusal(of: "PASV") }
        return try reply.passivePort()
    }

    /// Returns before the server has dialled, which it does only after the command that starts the transfer.
    private func listenActively(_ direction: DataConnection.Direction) async throws -> DataConnection {
        let (local, peer) = try await connection.addresses()
        let data = DataConnection(direction, on: connection.loop)
        do {
            let port = try await data.listen(on: local, for: peer)
            try await announce(local, port: port)
        } catch {
            data.end(.connectionLost)
            throw error
        }
        return data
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
        _ last: EventLoopFuture<Reply>, of data: DataConnection, _ direction: DataConnection.Direction, command: String
    ) {
        let keepAlive = Task { [connection, clock, interval = limits.keepAlive, isOn = keepsAliveDuringTransfers] in
            while isOn {
                try await clock.sleep(for: interval)
                connection.sendKeepAlive()
            }
        }
        last.whenComplete { [weak self] result in
            keepAlive.cancel()
            switch result {
            case .success(let reply) where reply.code >= 300: data.end(reply.refusal(of: command))
            // Does nothing if the upload has closed the data connection. If not, the file cannot be complete.
            case .success: if direction == .upload { data.end(.connectionLost) }
            case .failure(let error): data.end(vfsError(error))
            }
            let isLost = if case .failure = result { true } else { false }
            Task { await self?.endTransfer(isLost: isLost) }
        }
    }
}

/// A running transfer. Every call that throws has also abandoned it.
private struct Transfer {
    /// Kept, because the session closes its connection when nobody uses it.
    let session: FTPSession
    let data: DataConnection
    let last: EventLoopFuture<Reply>
    let command: String

    /// Active mode: waits until the server has opened the data connection.
    func waitForDial() async throws {
        try await waitForData(session.limits.connect) { try await data.opened() }
    }

    /// The next bytes of a download. nil at the end of the data, which is not yet the success of the transfer.
    func read() async throws -> ByteBuffer? {
        try await waitForData { try await data.read() }
    }

    func write(_ bytes: ByteBuffer) async throws {
        // A slow connection can need longer than the limit for one piece.
        try await waitForData(unless: data.hasMoved) { try await data.write(bytes) }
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
                ending: { [connection = session.connection] in if $0 == .timedOut { connection.end($0) } },
                finalReply)
        } catch {
            abandon(vfsError(error))
            throw error
        }
        guard reply.code < 300 else { throw reply.refusal(of: command) }
    }

    /// Closes the data connection at once, without `ABOR`. The final reply, whatever it says, still gives the turn
    /// back. If it does not come in time, the control connection ends.
    func abandon(_ error: VFSError) {
        data.end(error)
        let limit = Task { [connection = session.connection, clock = session.clock, time = session.limits.abort] in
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
            guard error != .cancelled, error != .timedOut else { throw error }
            // The server can say why it closed the data connection.
            if let reply = try? await finalReply(), reply.code >= 300 { throw reply.refusal(of: command) }
            throw Task.isCancelled ? .cancelled : error
        }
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

/// One `read` at a time. `close` can come at any time.
private actor DownloadSource: ByteSource {
    private let transfer: Transfer
    /// What is left of the last piece.
    private var rest = ByteBuffer()
    /// nil while the transfer runs.
    private var end: Result<Void, VFSError>?
    private var isReading = false

    init(_ transfer: Transfer) {
        self.transfer = transfer
    }

    /// Without `close`, or the session would never get its turn back.
    deinit {
        if end == nil { transfer.abandon(.cancelled) }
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
                    try await transfer.waitForSuccess()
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

    func close() {
        guard end == nil else { return }
        end = .failure(.cancelled)
        transfer.abandon(.cancelled)
    }
}

/// One `write` at a time. `abort` can come at any time.
private actor UploadSink: ByteSink {
    private static let pieceSize = 64 * 1024

    private let transfer: Transfer
    private var failure: VFSError?
    private var isComplete = false

    init(_ transfer: Transfer) {
        self.transfer = transfer
    }

    /// Without `finish` or `abort`, or the session would never get its turn back.
    deinit {
        if !isComplete, failure == nil { transfer.abandon(.cancelled) }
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
        try await attempt {
            try await transfer.closeData()
            try await transfer.waitForSuccess()
            isComplete = true
        }
    }

    func abort() async {
        transfer.abandon(.cancelled)
        _ = try? await transfer.last.get()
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
