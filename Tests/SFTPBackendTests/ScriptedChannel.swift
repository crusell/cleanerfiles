import Foundation
import SSHTransport
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// A channel to a server that does what the test says. It is as strict as the channel of `ssh`: cancelling a task within
/// `read` or `write` ends it for good, and so does `close()`.
final class ScriptedChannel: SSHChannel {
    fileprivate struct State {
        let answersHandshake: Bool
        var decoder = SFTPPacketDecoder<SFTPRequest>()
        var requests: [SFTPRequest] = []
        /// The payload of every request that has had no reply, by id. Without INIT.
        var unanswered: [UInt32: Int] = [:]
        var peakRequests = 0
        var peakPayload = 0
        var answer: (@Sendable (SFTPRequest) -> SFTPReply?)?

        /// What `read` still has to return, and then how it ends.
        var output: [Data] = []
        var outputEnd: Result<Data?, VFSError>?

        /// How many more writes go through; nil is any number.
        var allowedWrites: Int?
        var writeError: VFSError?
        var pendingWrites = 0

        /// Cancelled or closed.
        var hasEnded = false
        /// Ended by the cancellation of a task, as `ssh` is terminated then.
        var wasCancelled = false
        var closeCount = 0
        /// Each returns true once it is done.
        var waiters: [@Sendable (inout State) -> Bool] = []
    }

    private let state: Mutex<State>

    /// `answersHandshake` answers INIT with version 3 and no extensions.
    init(answersHandshake: Bool = true) {
        state = Mutex(State(answersHandshake: answersHandshake))
    }

    // MARK: What the client did

    /// Everything that arrived, INIT included.
    var requests: [SFTPRequest] { state.withLock { $0.requests } }
    var closeCount: Int { state.withLock { $0.closeCount } }
    var hasEnded: Bool { state.withLock { $0.hasEnded } }
    var wasCancelled: Bool { state.withLock { $0.wasCancelled } }
    /// The most requests without a reply at any time, without INIT. Those of cancelled callers count here too.
    var peakRequests: Int { state.withLock { $0.peakRequests } }
    /// The same for the bytes that these requests carry or ask for.
    var peakPayload: Int { state.withLock { $0.peakPayload } }

    /// Returns the first `count` requests, INIT included, once they have arrived.
    @discardableResult
    func waitForRequests(_ count: Int) async throws -> [SFTPRequest] {
        try await waitInTime { $0.requests.count >= count ? Array($0.requests.prefix(count)) : nil }
    }

    /// Returns once a `write` is held up by `blockWrites`. The writes before it have returned.
    func waitForBlockedWrite() async throws {
        try await waitInTime { $0.allowedWrites == 0 && $0.pendingWrites > 0 ? () : nil }
    }

    /// Returns once the channel was closed, or a task within `read` or `write` cancelled.
    func waitForEnd() async throws {
        try await waitInTime { $0.hasEnded ? () : nil }
    }

    /// A session that fails first cancels what it reads, which ends the channel too, and then closes it.
    func waitForClose() async throws {
        try await waitInTime { $0.closeCount > 0 ? () : nil }
    }

    // MARK: What the server does

    /// Answers each request from now on, unless it returns nil.
    func answer(with answer: (@Sendable (SFTPRequest) -> SFTPReply?)?) {
        change { $0.answer = answer }
    }

    func send(_ reply: SFTPReply) {
        change { $0.send(reply) }
    }

    /// One chunk as it is. The replies in it do not count for `peakRequests` and `peakPayload`.
    func send(bytes: Data) {
        change { $0.output.append(bytes) }
    }

    /// End of file, after what was sent.
    func end() {
        change { $0.outputEnd = .success(nil) }
    }

    /// `read` throws, after what was sent.
    func fail(_ error: VFSError) {
        change { $0.outputEnd = .failure(error) }
    }

    /// Lets `count` more writes through and holds up those after them.
    func blockWrites(after count: Int = 0) {
        change { $0.allowedWrites = count }
    }

    func unblockWrites() {
        change { $0.allowedWrites = nil }
    }

    func failWrites(_ error: VFSError) {
        change { $0.writeError = error }
    }

    // MARK: SSHChannel

    func write(_ data: Data) async throws {
        change { $0.pendingWrites += 1 }
        try await endingOnCancel {
            await self.wait { state -> Result<Void, VFSError>? in
                let result: Result<Void, VFSError>
                if state.hasEnded {
                    result = .failure(.connectionLost)
                } else if let error = state.writeError {
                    result = .failure(error)
                } else if state.allowedWrites == 0 {
                    return nil
                } else {
                    state.allowedWrites? -= 1
                    result = .success(state.receive(data))
                }
                state.pendingWrites -= 1
                return result
            }
        }
    }

    func read(upTo count: Int) async throws -> Data? {
        try await endingOnCancel {
            await self.wait { state -> Result<Data?, VFSError>? in
                if state.hasEnded { return .failure(.connectionLost) }
                guard let chunk = state.output.first else { return state.outputEnd }
                if chunk.count > count {
                    state.output[0] = chunk.dropFirst(count)
                } else {
                    state.output.removeFirst()
                }
                return .success(chunk.prefix(count))
            }
        }
    }

    func readError() async -> Data { Data() }

    func close() async -> Int32 {
        change { state in
            state.closeCount += 1
            state.hasEnded = true
        }
        return 0
    }

    private func endingOnCancel<T: Sendable>(
        _ transfer: @Sendable () async -> Result<T, VFSError>
    ) async throws -> T {
        func cancel() {
            change { state in
                state.hasEnded = true
                state.wasCancelled = true
            }
        }
        let result = await withTaskCancellationHandler(operation: transfer) { cancel() }
        if Task.isCancelled {
            cancel()
            throw VFSError.cancelled
        }
        return try result.get()
    }

    // MARK: Waiting

    /// `wait` for the test itself. The time limit of a suite does not end a test that waits for a continuation.
    private func waitInTime<T: Sendable>(for value: @escaping @Sendable (inout State) -> T?) async throws -> T {
        try await withDeadline(.seconds(30)) { await self.wait(for: value) }
    }

    /// Asks after every change until there is a value.
    private func wait<T: Sendable>(for value: @escaping @Sendable (inout State) -> T?) async -> T {
        await withCheckedContinuation { continuation in
            change { state in
                state.waiters.append { state in
                    guard let value = value(&state) else { return false }
                    continuation.resume(returning: value)
                    return true
                }
            }
        }
    }

    private func change(_ body: (inout State) -> Void) {
        state.withLock { state in
            body(&state)
            // Again when one was done, because it may have changed what another waits for.
            var count: Int
            repeat {
                let waiters = state.waiters
                count = waiters.count
                state.waiters = []
                state.waiters = waiters.filter { !$0(&state) }
            } while state.waiters.count < count
        }
    }
}

extension ScriptedChannel.State {
    fileprivate mutating func receive(_ data: Data) {
        decoder.append(data)
        do {
            while let request = try decoder.next() {
                requests.append(request)
                guard let id = request.id else {
                    if answersHandshake { send(.version(version: 3, extensions: [])) }
                    continue
                }
                if unanswered[id] != nil { Issue.record("The id \(id) is still in use") }
                unanswered[id] =
                    switch request {
                    case .read(_, _, _, let length): Int(length)
                    case .write(_, _, _, let data): data.count
                    default: 0
                    }
                peakRequests = max(peakRequests, unanswered.count)
                peakPayload = max(peakPayload, unanswered.values.reduce(0, +))
                if let reply = answer?(request) { send(reply) }
            }
        } catch {
            Issue.record(error)
        }
    }

    fileprivate mutating func send(_ reply: SFTPReply) {
        output.append(reply.encoded())
        if let id = reply.id { unanswered[id] = nil }
    }
}

func expect<T>(
    _ error: VFSError, sourceLocation: SourceLocation = #_sourceLocation, from body: () async throws -> T
) async {
    await #expect(throws: error, sourceLocation: sourceLocation) { _ = try await body() }
}

extension Task where Failure == any Error {
    /// The value, but a call that never ends fails the test and does not hang it.
    var valueInTime: Success {
        get async throws { try await withDeadline(.seconds(30)) { try await value } }
    }
}

extension SFTPRequest {
    /// nil for INIT.
    var id: UInt32? {
        switch self {
        case .initialize: nil
        case .open(let id, _, _, _), .close(let id, _), .read(let id, _, _, _), .write(let id, _, _, _),
            .lstat(let id, _), .fstat(let id, _), .setstat(let id, _, _), .fsetstat(let id, _, _),
            .opendir(let id, _), .readdir(let id, _), .remove(let id, _), .mkdir(let id, _, _), .rmdir(let id, _),
            .realpath(let id, _), .stat(let id, _), .rename(let id, _, _), .readlink(let id, _),
            .symlink(let id, _, _), .extended(let id, _, _):
            id
        }
    }
}
