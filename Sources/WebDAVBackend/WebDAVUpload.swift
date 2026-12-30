import Foundation
import Synchronization
import VFS

/// Hands what is written to the request that sends it. The server has the file when `finish` returns.
final class WebDAVUpload: ByteSink {
    /// Thrown by `send` if `abort` must leave what is there: the server has refused the file and has no part of it, or
    /// it has all of the file and only something beside the content is missing.
    struct NothingToRemove: Error { let error: VFSError }

    private let content = UploadContent()
    private let request: Task<Void, any Error>
    private let removeRemains: (@Sendable (_ sent: UInt64) async -> Void)?

    /// `send` reads the source to its end and returns when the server has the file. `removeRemains` gets the most that
    /// the server can have, and removes what an upload can have left that did not get to its end; without it that stays.
    init(
        _ send: @escaping @Sendable (any ByteSource) async throws -> Void,
        removeRemains: (@Sendable (_ sent: UInt64) async -> Void)?
    ) {
        self.removeRemains = removeRemains
        request = Task { [content] in
            defer { content.close() }
            try await send(content)
        }
    }

    func write(_ data: Data) async throws {
        do { try await content.write(data) } catch is UploadContent.Closed {
            // The server has answered before the end. It tells why.
            try await answer()
            throw VFSError.protocolViolation(detail: "an answer before the end of the upload")
        }
    }

    func finish() async throws {
        content.finish()
        try await answer()
    }

    func abort() async {
        request.cancel()
        guard case .failure(let error) = await request.result, !(error is NothingToRemove), let removeRemains else {
            return
        }
        // Also if the task of the caller is cancelled.
        await Task { await removeRemains(content.taken) }.value
    }

    private func answer() async throws {
        try await withTaskCancellationHandler {
            do { try await request.value } catch let end as NothingToRemove { throw end.error }
        } onCancel: {
            request.cancel()
        }
    }
}

/// Holds one piece at a time. `write` returns when all of it was read.
private final class UploadContent: ByteSource {
    struct Closed: Error {}

    private struct State {
        var piece = Data()
        var taken: UInt64 = 0
        var isComplete = false
        var end: (any Error)?
        var reader: CheckedContinuation<Void, Never>?
        var writer: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    /// How many bytes were read.
    var taken: UInt64 { state.withLock { $0.taken } }

    func write(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            let reader = state.withLock { state in
                state.piece = data
                return state.reader.take()
            }
            reader?.resume()
            await withCheckedContinuation { writer in
                let isRead = state.withLock { state in
                    if state.piece.isEmpty || state.end != nil { return true }
                    state.writer = writer
                    return false
                }
                if isRead { writer.resume() }
            }
            if let end = state.withLock({ $0.end }) { throw end }
        } onCancel: {
            end(VFSError.cancelled)
        }
    }

    func finish() {
        let reader = state.withLock { state in
            state.isComplete = true
            return state.reader.take()
        }
        reader?.resume()
    }

    func read(upTo count: Int) async throws -> Data? {
        try await withTaskCancellationHandler {
            while true {
                let (next, isComplete, writer) = try state.withLock { state in
                    if let end = state.end { throw end }
                    let next = Data(state.piece.prefix(count))
                    state.piece = state.piece.dropFirst(count)
                    state.taken += UInt64(next.count)
                    return (next, state.isComplete, state.piece.isEmpty ? state.writer.take() : nil)
                }
                writer?.resume()
                if !next.isEmpty { return next }
                if isComplete { return nil }
                await withCheckedContinuation { reader in
                    let isReady = state.withLock { state in
                        if !state.piece.isEmpty || state.isComplete || state.end != nil { return true }
                        state.reader = reader
                        return false
                    }
                    if isReady { reader.resume() }
                }
            }
        } onCancel: {
            // The request has ended. It tells why.
            close()
        }
    }

    func close() { end(Closed()) }

    /// The first end counts.
    private func end(_ error: any Error) {
        let waiting = state.withLock { state in
            state.end = state.end ?? error
            return [state.reader.take(), state.writer.take()]
        }
        for one in waiting { one?.resume() }
    }
}
