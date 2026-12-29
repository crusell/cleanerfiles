import Foundation
import SSHTransport
import Synchronization
import TestSupport
import Testing
import VFS

/// Bytes that are made when they are needed, so that a large file is never held.
struct SCPBytes: Sendable {
    let count: Int
    let slice: @Sendable (_ offset: Int, _ count: Int) -> Data

    init(_ data: Data) {
        let data = Data(data)
        count = data.count
        slice = { data.subdata(in: $0..<$0 + $1) }
    }

    init(_ content: SeededContent, count: Int) {
        self.count = count
        slice = { content.bytes(at: UInt64($0), count: $1) }
    }
}

/// A channel to a server that follows a script. It is as strict as the channel of `ssh`: cancelling a task within `read`
/// or `write` ends it for good, and so does `close()`; standard error is complete only after `close()`.
final class SCPChannelDouble: SSHChannel {
    enum Step: Sendable {
        /// The server sends this. The client must have read all of it before it writes.
        case send(SCPBytes)
        /// The server waits for exactly these bytes.
        case expect(SCPBytes)
        /// End of file, or `read` throws.
        case end(VFSError? = nil)

        static func send(_ data: Data) -> Step { .send(SCPBytes(data)) }
        static func send(_ text: String) -> Step { .send(Data(text.utf8)) }
        static func expect(_ text: String) -> Step { .expect(SCPBytes(Data(text.utf8))) }
    }

    struct Options: Sendable {
        var status: Int32 = 0
        var standardError = Data()
        /// The most bytes that one `read` returns.
        var pieceSize = Int.max
        /// Whether a `read` returns whole pieces, whatever was asked for.
        var ignoresCount = false
        /// Whether what the client writes is accepted unread.
        var ignoresWrites = false
        /// Throws in place of the first write that begins after this many bytes.
        var writeFailure: (after: Int, error: VFSError)?
        /// Holds up every write that begins after this many bytes.
        var blocksWritesAfter: Int?
    }

    fileprivate struct State {
        var steps: ArraySlice<Step>
        /// Of the first step.
        var offset = 0
        var written = 0
        /// Cancelled or closed.
        var hasEnded = false
        var wasCancelled = false
        var closeCount = 0
        /// Each returns true once it is done.
        var waiters: [@Sendable (inout State) -> Bool] = []
    }

    private let options: Options
    private let state: Mutex<State>

    init(_ steps: [Step], options: Options = Options()) {
        self.options = options
        // A real `read` never returns empty data.
        let steps = steps.filter {
            switch $0 {
            case .send(let bytes), .expect(let bytes): bytes.count > 0
            case .end: true
            }
        }
        state = Mutex(State(steps: steps[...]))
    }

    var closeCount: Int { state.withLock { $0.closeCount } }
    /// Calls of `read` and `write` that have not returned.
    var waiting: Int { state.withLock { $0.waiters.count } }
    /// Whether the client did all that the script asks for.
    var isFinished: Bool {
        state.withLock { state in
            state.steps.allSatisfy { if case .end = $0 { true } else { false } }
        }
    }

    // MARK: SSHChannel

    func write(_ data: Data) async throws {
        try await endingOnCancel {
            await self.wait { [options] state -> Result<Void, VFSError>? in
                if state.hasEnded { return .failure(.connectionLost) }
                if let failure = options.writeFailure, state.written >= failure.after {
                    return .failure(failure.error)
                }
                if let limit = options.blocksWritesAfter, state.written >= limit { return nil }
                if !options.ignoresWrites { state.receive(data) }
                state.written += data.count
                return .success(())
            }
        }
    }

    func read(upTo count: Int) async throws -> Data? {
        #expect(count > 0)
        return try await endingOnCancel {
            await self.wait { [options] state -> Result<Data?, VFSError>? in
                if state.hasEnded { return .failure(.connectionLost) }
                switch state.steps.first {
                case .send(let bytes):
                    let wanted = options.ignoresCount ? options.pieceSize : min(count, options.pieceSize)
                    let length = min(wanted, bytes.count - state.offset)
                    let data = bytes.slice(state.offset, length)
                    state.advance(by: length, of: bytes)
                    // The indices of the pieces of a real channel need not begin at 0.
                    return .success((Data([0xEE]) + data).dropFirst())
                case .expect, nil: return nil
                case .end(nil): return .success(nil)
                case .end(let error?): return .failure(error)
                }
            }
        }
    }

    func readError() async -> Data {
        closeCount > 0 ? options.standardError : Data()
    }

    func close() async -> Int32 {
        change { state in
            state.closeCount += 1
            state.hasEnded = true
            return state.wasCancelled ? 255 : options.status
        }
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

    @discardableResult
    private func change<T: Sendable>(_ body: (inout State) -> T) -> T {
        state.withLock { state in
            let result = body(&state)
            // Again when one was done, because it may have changed what another waits for.
            var count: Int
            repeat {
                let waiters = state.waiters
                count = waiters.count
                state.waiters = []
                state.waiters = waiters.filter { !$0(&state) }
            } while state.waiters.count < count
            return result
        }
    }
}

extension SCPChannelDouble.State {
    fileprivate mutating func advance(by length: Int, of bytes: SCPBytes) {
        offset += length
        guard offset == bytes.count else { return }
        steps = steps.dropFirst()
        offset = 0
    }

    fileprivate mutating func receive(_ data: Data) {
        var rest = data[...]
        while !rest.isEmpty {
            guard case .expect(let bytes) = steps.first else {
                Issue.record("The client wrote \(rest.count) bytes before it was its turn")
                return
            }
            let part = rest.prefix(bytes.count - offset)
            guard part == bytes.slice(offset, part.count) else {
                Issue.record("The client wrote \(part.prefix(64).map { $0 }), which the script does not expect")
                return
            }
            rest = rest.dropFirst(part.count)
            advance(by: part.count, of: bytes)
        }
    }
}
