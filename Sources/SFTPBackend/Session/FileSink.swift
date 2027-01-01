import Diagnostics
import Foundation
import Synchronization
import VFS

private let log = Log(.sftpBackend)

/// Paths whose length is no proof of their content. Outlives the sessions of a connection.
package final class SFTPGapRecord: Sendable {
    private enum Entry: Equatable {
        /// This sink was given up, and its ending still waits for replies.
        case unsettled(by: ObjectIdentifier)
        case gap
    }

    private let entries = Mutex<[[UInt8]: Entry]>([:])

    package init() {}

    /// Then the file must not be continued by its length.
    func contains(_ path: VFSPath) -> Bool {
        entries.withLock { $0[path.sftpBytes] != nil }
    }

    /// False while that is not known yet.
    func hasGap(_ path: VFSPath) -> Bool {
        entries.withLock { $0[path.sftpBytes] == .gap }
    }

    func markUnsettled(_ path: VFSPath, by sink: ObjectIdentifier) {
        entries.withLock { $0[path.sftpBytes] = .unsettled(by: sink) }
    }

    func markGap(_ path: VFSPath) {
        entries.withLock { $0[path.sftpBytes] = .gap }
    }

    /// Changes nothing if the path has got another file, or another sink, since `markUnsettled`.
    func settle(_ path: VFSPath, by sink: ObjectIdentifier, hasGap: Bool) {
        entries.withLock { entries in
            guard entries[path.sftpBytes] == .unsettled(by: sink) else { return }
            entries[path.sftpBytes] = hasGap ? .gap : nil
        }
    }

    /// After an OPEN that made the file or emptied it. What an earlier sink has sent goes to the old file if this one is
    /// new, but can still reach one that was only emptied.
    func opened(_ path: VFSPath, isNew: Bool) {
        entries.withLock { entries in
            if isNew || entries[path.sftpBytes] == .gap { entries[path.sftpBytes] = nil }
        }
    }
}

extension SFTPSession {
    /// `window` as in openRead. `syncsOnFinish` is sftp.fsyncAfterUpload.
    func openWrite(
        _ path: VFSPath, options: WriteOptions, syncsOnFinish: Bool, gaps: SFTPGapRecord,
        window: Int = SFTPPipeline.maximumRequests
    ) async throws -> SFTPFileSink {
        precondition(window > 0)
        var attributes = SFTPAttributes(permissions: options.permissions.map { UInt32($0 & 0o777) })
        var isDateLost = false
        if let modified = options.modified {
            if let seconds = UInt32(exactly: modified.seconds) {
                attributes.times = .init(accessed: seconds, modified: seconds)
            } else {
                log.warning("SFTP cannot hold the modification time of an upload, so it is not set")
                isDateLost = true
            }
        }

        // With permissions of its own, a new file is private until `finish` sets them.
        let initial = SFTPAttributes(permissions: options.permissions == nil ? nil : 0o600)
        var offset: UInt64 = 0
        let handle: [UInt8]
        switch options.mode {
        case .create:
            handle = try await pipeline.createFile(path, initial)
            gaps.opened(path, isNew: true)
        case .truncate:
            handle = try await pipeline.openFile(path, [.write, .create, .truncate], initial)
            gaps.opened(path, isNew: false)
        case .resume(let length):
            guard !gaps.contains(path) else { throw VFSError.unsupported(operation: "resume") }
            do {
                handle = try await pipeline.openFile(path, .write)
            } catch VFSError.permissionDenied {
                // `finish` may have made it read-only before the connection was lost.
                throw VFSError.unsupported(operation: "resume")
            }
            do {
                guard try await pipeline.attributes(of: handle, path: path).size == length else {
                    throw VFSError.unsupported(operation: "resume")
                }
            } catch {
                pipeline.closeFile(handle)
                throw error
            }
            offset = length
        }
        let upload = SFTPUpload(session: self, path: path, handle: handle, offset: offset, window: window, gaps: gaps)
        return SFTPFileSink(
            upload, attributes: attributes == SFTPAttributes() ? nil : attributes, isDateLost: isDateLost,
            syncs: syncsOnFinish && extensions.supported.contains(.fsync))
    }
}

/// Writes at explicit offsets, with a limited number of WRITEs without a reply.
///
/// What it leaves for `.resume(at:)` has no gap, or SFTPGapRecord has the path. A server can refuse a WRITE and carry out
/// the later ones, so before the refusal is thrown the file is cut where the refused WRITE began.
///
/// One write at a time. `abort` may be called while one runs. After an error the caller calls `abort` before it touches
/// the file: a cancelled call returns while the ending may still cut or remove it.
actor SFTPFileSink: ByteSink {
    private let upload: SFTPUpload
    /// To set on finish; nil if nothing was asked for.
    private let attributes: SFTPAttributes?
    /// A date was asked for that SFTP cannot hold.
    private let isDateLost: Bool
    private let syncs: Bool

    fileprivate init(_ upload: SFTPUpload, attributes: SFTPAttributes?, isDateLost: Bool, syncs: Bool) {
        self.upload = upload
        self.attributes = attributes
        self.isDateLost = isDateLost
        self.syncs = syncs
    }

    /// Nobody waits any more, so the file is left as it is. After the end of the sink this does nothing.
    deinit {
        upload.giveUp()
        _ = upload.end()
    }

    /// Returns when the last piece was started, so the wait for room in the window is the back-pressure.
    ///
    /// Data that was not written is missing from the file, so after any error, also `cancelled`, this and `finish`
    /// throw the same one.
    func write(_ data: Data) async throws {
        do {
            try upload.check(.open)
            var rest = data
            while !rest.isEmpty {
                let piece = rest.prefix(upload.session.writeLength)
                while let oldest = upload.oldestPiece(ifNoRoomFor: piece.count) {
                    try await acknowledge(oldest, in: .open)
                }
                let (reply, offset) = try upload.addPiece(of: piece.count)
                await upload.session.pipeline.start(reply) { [handle = upload.handle] in
                    .write(id: $0, handle: handle, offset: offset, data: piece)
                }
                try upload.check(.open)
                rest = rest.dropFirst(piece.count)
            }
        } catch {
            throw await upload.failed(error, operation: "write")
        }
    }

    /// The sink has ended also when this throws. Attributes that the server refuses are only missing: the file is closed
    /// like any other.
    func finish() async throws {
        let (handle, pipeline) = (upload.handle, upload.session.pipeline)
        var isIncomplete = isDateLost
        do {
            try upload.startFinishing()
            while let oldest = upload.oldestPiece() { try await acknowledge(oldest, in: .finishing) }
            if syncs {
                let reply = try await upload.request(isSlow: true) {
                    SFTPExtendedRequest.fsync(handle: handle).request(id: $0)
                }
                try await upload.checkContent(reply, operation: "fsync")
            }
            if let attributes {
                let reply = try await upload.request {
                    .fsetstat(id: $0, handle: handle, attributes: attributes)
                }
                guard case .status(_, let code, _) = reply else {
                    throw await pipeline.violation("SFTP reply of the wrong type to FSETSTAT")
                }
                // If the connection is lost, CLOSE finds out.
                if code != .ok { isIncomplete = true }
            }
            let close = try upload.claimClose()
            await pipeline.start(close) { .close(id: $0, handle: handle) }
            // A server may report only here that a WRITE has failed.
            try await upload.checkContent(try await close.value(), operation: "CLOSE")
            try upload.succeed()
        } catch {
            throw await upload.failed(error, operation: "finish")
        }
        if isIncomplete { throw VFSError.attributesNotSet }
    }

    /// Keeps what was written, because a paused transfer continues it with `.resume(at:)`.
    ///
    /// Returns after 500 ms also when the server has not answered. `ssh` can hold about 2 MiB of WRITEs that nobody can
    /// recall, and on a slow uplink they take longer. Ending the session would also end the other transfers on it.
    func abort() async {
        guard let ending = upload.end() else { return }
        if await !upload.session.pipeline.endsInTime(ending) { upload.giveUp() }
    }

    /// Not while the ending still waits for replies, as after every pause on a slow uplink: the mark in the journal would
    /// stay when they turn out to be good. Until then SFTPGapRecord refuses to resume (protocols.md section 4.3).
    var leavesGap: Bool { upload.leavesGap }

    /// Waits for the reply to the oldest piece, so the first refusal found is the one with the lowest offset.
    private func acknowledge(_ piece: SFTPUpload.Piece, in phase: SFTPUpload.Phase) async throws {
        let reply = try await piece.reply.value()
        try upload.check(phase)
        try await upload.session.pipeline.checkStatus(reply, path: upload.path, operation: "WRITE")
        upload.remove(piece)
    }
}

/// The state of a sink and its ending. Not in the actor, because the ending goes on when nobody holds the sink any more.
private final class SFTPUpload: Sendable {
    struct Piece {
        let reply: SFTPPendingReply
        let offset: UInt64
        let count: Int
    }

    /// The sink has ended, failed or is being finished. `failed` replaces it by the error for the caller.
    private struct WrongPhase: Error {}

    enum Phase {
        case open, finishing
        /// The ending runs. Nothing more is started for the caller.
        case ending
        /// By a successful finish or by the ending: it is decided whether there is a gap.
        case settled
    }

    private struct State {
        var phase = Phase.open
        /// Of the next piece.
        var offset: UInt64
        /// In the order of their offsets, without those that the server has acknowledged. A piece is here before its
        /// WRITE is started, so that the ending finds it.
        var pieces: [Piece] = []
        /// fsync or FSETSTAT of `finish`.
        var step: Task<SFTPReply, any Error>?
        /// Of CLOSE; nil until somebody has claimed it.
        var close: SFTPPendingReply?
        /// What write and finish throw from now on.
        var failure: VFSError?

        var ending: Task<Void, Never>?
        /// What the ending found out, which is better than what its caller knew.
        var endingError: VFSError?
        /// fsync or CLOSE was refused, so bytes may be missing although the length is right.
        var hasGap = false
        /// Nobody waits for the ending.
        var isGivenUp = false
    }

    let session: SFTPSession
    let path: VFSPath
    let handle: [UInt8]
    private let window: Int
    private let gaps: SFTPGapRecord
    /// SFTPGapRecord is changed under this lock, so that `giveUp` and `settle` cannot overtake each other.
    private let state: Mutex<State>

    init(session: SFTPSession, path: VFSPath, handle: [UInt8], offset: UInt64, window: Int, gaps: SFTPGapRecord) {
        self.session = session
        self.path = path
        self.handle = handle
        self.window = window
        self.gaps = gaps
        state = Mutex(State(offset: offset))
    }

    // MARK: For write and finish

    /// After every await: throws if the ending was started or the caller cancelled meanwhile.
    func check(_ phase: Phase) throws {
        try state.withLock { try Self.check(phase, $0) }
        if Task.isCancelled { throw VFSError.cancelled }
    }

    private static func check(_ phase: Phase, _ state: State) throws {
        guard state.failure == nil, state.phase == phase else { throw WrongPhase() }
    }

    /// The bound of the sink itself: the pipeline takes any number of requests and lets them wait.
    func oldestPiece(ifNoRoomFor count: Int) -> Piece? {
        state.withLock { state in
            let isFull =
                state.pieces.count >= window
                || state.pieces.reduce(count) { $0 + $1.count } > SFTPPipeline.maximumPayload
            return isFull ? state.pieces.first : nil
        }
    }

    func oldestPiece() -> Piece? {
        state.withLock { $0.pieces.first }
    }

    func addPiece(of count: Int) throws -> (reply: SFTPPendingReply, offset: UInt64) {
        try state.withLock { state in
            try Self.check(.open, state)
            let piece = Piece(reply: SFTPPendingReply(), offset: state.offset, count: count)
            state.pieces.append(piece)
            state.offset += UInt64(count)
            return (piece.reply, piece.offset)
        }
    }

    func remove(_ piece: Piece) {
        state.withLock { $0.pieces.removeAll { $0.reply === piece.reply } }
    }

    func startFinishing() throws {
        try check(.open)
        try state.withLock { state in
            try Self.check(.open, state)
            state.phase = .finishing
        }
    }

    /// For a step of `finish`. In a task of its own, which the ending can cancel and wait for: nothing with the handle may
    /// be sent after CLOSE.
    func request(
        isSlow: Bool = false, _ make: @escaping @Sendable (UInt32) -> SFTPRequest
    ) async throws -> SFTPReply {
        let step = try state.withLock { state in
            try Self.check(.finishing, state)
            let step = Task { [session] in try await session.pipeline.request(isSlow: isSlow, make) }
            state.step = step
            return step
        }
        let reply = try await withTaskCancellationHandler {
            try await step.value
        } onCancel: {
            step.cancel()
        }
        try check(.finishing)
        return reply
    }

    /// For a request that says whether the server has the content.
    func checkContent(_ reply: SFTPReply, operation: String) async throws {
        do {
            try await session.pipeline.checkStatus(reply, path: path, operation: operation)
        } catch {
            state.withLock { $0.hasGap = true }
            throw error
        }
    }

    /// The caller has to start CLOSE with this.
    func claimClose() throws -> SFTPPendingReply {
        try state.withLock { state in
            try Self.check(.finishing, state)
            let close = SFTPPendingReply()
            state.close = close
            return close
        }
    }

    func succeed() throws {
        try state.withLock { state in
            try Self.check(.finishing, state)
            state.phase = .settled
        }
    }

    /// Returns what write or finish has to throw, from now on every time. Returns after the ending, so that the file has
    /// no gap when the caller sees the error; but at once if the caller is cancelled. After a cancelled write the ending
    /// is left to `abort`.
    func failed(_ error: any Error, operation: String) async -> VFSError {
        let isWrongPhase = error is WrongPhase
        let error = error as? VFSError ?? .connectionLost
        let ending = state.withLock { state -> Task<Void, Never>? in
            guard !isWrongPhase, state.failure == nil, state.phase == .open || state.phase == .finishing else {
                return nil
            }
            guard error == .cancelled else { return startEnding(&state) }
            state.failure = error
            if state.phase == .finishing { _ = startEnding(&state) }
            return nil
        }
        if let ending {
            // `value` alone would ignore the cancellation.
            let (end, continuation) = AsyncStream.makeStream(of: Never.self)
            Task {
                await ending.value
                continuation.finish()
            }
            for await _ in end {}
            state.withLock { $0.failure = Task.isCancelled ? .cancelled : $0.endingError ?? error }
        }
        // An ending that was faster than the cancellation has left no failure.
        return state.withLock { $0.failure } ?? (Task.isCancelled ? .cancelled : .unsupported(operation: operation))
    }

    var leavesGap: Bool { gaps.hasGap(path) }

    // MARK: The ending

    /// Starts the ending if nobody has. nil when there is nothing left to wait for.
    func end() -> Task<Void, Never>? {
        state.withLock { $0.phase == .settled ? nil : startEnding(&$0) }
    }

    /// The caller of the sink goes on without waiting for the ending, and may then delete the file or open it again. So
    /// from now on the ending does not change the file. Until it knows whether there is a gap, a resume starts from
    /// zero, and `.create` makes a new file that the old handle cannot reach.
    func giveUp() {
        state.withLock { state in
            guard state.phase != .settled, !state.isGivenUp else { return }
            state.isGivenUp = true
            gaps.markUnsettled(path, by: ObjectIdentifier(self))
        }
    }

    private func startEnding(_ state: inout State) -> Task<Void, Never> {
        if let ending = state.ending { return ending }
        // Before anything is awaited, so that write and finish start nothing more.
        state.phase = .ending
        // Not cancelled with the caller: a cancelled task can send nothing.
        let ending = Task { await runEnding() }
        state.ending = ending
        return ending
    }

    private func runEnding() async {
        let pipeline = session.pipeline
        let (pieces, step) = state.withLock { ($0.pieces, $0.step) }
        step?.cancel()
        _ = await step?.result
        // One start can still be on its way. It sends nothing then, because its reply is among these.
        await pipeline.withdraw(pieces.map(\.reply))

        var refusal: (reply: SFTPReply, offset: UInt64)?
        var error: VFSError?
        for piece in pieces {
            do {
                let reply = try await piece.reply.value()
                if case .status(_, .ok, _) = reply { continue }
                if refusal == nil { refusal = (reply, piece.offset) }
            } catch VFSError.cancelled {
                // Withdrawn, as are all after it.
            } catch let lost {
                error = lost as? VFSError ?? .connectionLost
            }
        }
        var hasGap = false
        if let refusal { (error, hasGap) = await repair(after: refusal.reply, at: refusal.offset) }

        // Last, and with no WRITE under way: OpenSSH gives a handle out again, and a WRITE after CLOSE could reach
        // another file.
        let (close, isClaimed) = state.withLock { state in
            if let close = state.close { return (close, true) }
            let close = SFTPPendingReply()
            state.close = close
            return (close, false)
        }
        if !isClaimed { await pipeline.start(close) { [handle] in .close(id: $0, handle: handle) } }
        // As in `finish`, a refusal is a gap.
        if let reply = try? await close.value() { try? await checkContent(reply, operation: "CLOSE") }
        settle(hasGap: hasGap, error)
    }

    /// Cuts the file where the refused WRITE began, because later ones can have left a gap there, or removes it. Returns
    /// the error for the caller and whether there may still be a gap.
    private func repair(after reply: SFTPReply, at cut: UInt64) async -> (VFSError, hasGap: Bool) {
        let pipeline = session.pipeline
        do {
            guard case .status(_, let code, let text) = reply else {
                throw await pipeline.violation("SFTP reply of the wrong type to WRITE")
            }
            var error = VFSError(code, text, path: path, operation: "WRITE")
            // Before the cut, which frees space.
            if code == .failure, mayChangeFile, try await isDiskFull() { error = .insufficientSpace }

            func changes(_ operation: String, _ make: @Sendable (UInt32) -> SFTPRequest) async throws -> Bool {
                guard mayChangeFile else { return false }
                guard case .status(_, let code, _) = try await pipeline.request(make) else {
                    throw await pipeline.violation("SFTP reply of the wrong type to \(operation)")
                }
                return code == .ok
            }
            let (handle, bytes) = (handle, path.sftpBytes)
            if try await changes(
                "FSETSTAT", { .fsetstat(id: $0, handle: handle, attributes: SFTPAttributes(size: cut)) })
            {
                return (error, false)
            }
            return (error, try await !changes("REMOVE") { .remove(id: $0, path: bytes) })
        } catch {
            // The session has ended. Its error and not the refusal, because it is retried: then the engine comes back
            // soon, while the record still knows of the gap.
            return (error as? VFSError ?? .connectionLost, true)
        }
    }

    /// Asked directly before each change.
    private var mayChangeFile: Bool { state.withLock { !$0.isGivenUp } }

    /// False if the server cannot tell.
    private func isDiskFull() async throws -> Bool {
        guard session.extensions.supported.contains(.statvfs) else { return false }
        let request = SFTPExtendedRequest.statvfs(path: path.sftpBytes)
        guard case .extendedReply(_, let body) = try await session.pipeline.request({ request.request(id: $0) }) else {
            return false
        }
        return (try? SFTPFileSystemStatistics(body: body))?.availableBlocks == 0
    }

    private func settle(hasGap: Bool, _ error: VFSError?) {
        let hasGap = state.withLock { state in
            let hasGap = hasGap || state.hasGap
            state.endingError = error
            state.phase = .settled
            if state.isGivenUp {
                gaps.settle(path, by: ObjectIdentifier(self), hasGap: hasGap)
            } else if hasGap {
                gaps.markGap(path)
            }
            return hasGap
        }
        if hasGap { log.warning("A partial upload cannot be resumed: its length does not prove its content") }
    }
}
