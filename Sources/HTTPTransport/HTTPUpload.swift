import Foundation
import Synchronization
import VFS

/// Moves the bytes of a source into the body of a request, no faster than the session takes them.
final class HTTPUpload: Sendable {
    enum Progress: Sendable {
        case waitingForSource, sending
        case sent(UInt64)
    }

    private struct State {
        var pump: Task<Void, Never>?
        var hasEnded = false
    }

    private let source: any ByteSource
    private let length: UInt64?
    private let pipe = HTTPBodyPipe()
    private let state = Mutex(State())

    /// Small, because the session and the kernel hold up to 0.9 MiB more, and all of it is lost when the server stops.
    private static let chunkSize = 16 << 10

    init(source: any ByteSource, length: UInt64?) {
        self.source = source
        self.length = length
    }

    /// The body for the request, to be used once.
    var stream: InputStream { pipe.stream }

    func start(
        onProgress: @escaping @Sendable (Progress) -> Void, onFailure: @escaping @Sendable (VFSError) -> Void
    ) {
        state.withLock { state in
            guard !state.hasEnded else { return }
            state.pump = Task { [self] in
                do {
                    try await send(onProgress)
                } catch is HTTPBodyPipe.Closed {
                    // The session wants no more. It tells why.
                } catch {
                    onFailure(vfsError(error, host: ""))
                }
                await source.close()
            }
        }
    }

    func taskHasCompleted() { pipe.taskHasCompleted() }

    /// Stops reading the source and closes it. Safe to call twice.
    func end() {
        let (isFirst, pump) = state.withLock { state in
            defer { state.hasEnded = true }
            return (!state.hasEnded, state.pump)
        }
        guard isFirst else { return }
        pipe.close()
        if let pump { pump.cancel() } else { Task { [source] in await source.close() } }
    }

    private func send(_ onProgress: (Progress) -> Void) async throws {
        var count: UInt64 = 0
        // The last chunk waits until the source has ended, so that a server never gets a complete body of a source
        // that has more.
        var held: Data?
        while true {
            onProgress(.waitingForSource)
            let next = try await source.read(upTo: Self.chunkSize)
            count += UInt64(next?.count ?? 0)
            if let length, next == nil ? count != length : count > length {
                throw VFSError.other(domain: "http", code: 0, message: "The size of the source has changed")
            }
            onProgress(.sending)
            if let held { try await pipe.write(held) }
            guard let next else { break }
            held = next
        }
        pipe.finish()
        onProgress(.sent(count))
    }
}
