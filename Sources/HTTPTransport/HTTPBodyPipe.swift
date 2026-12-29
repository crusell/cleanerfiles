import Foundation
import Synchronization

#if canImport(Darwin)
    /// A pair of bound streams. All state belongs to `queue`.
    final class HTTPBodyPipe: NSObject, StreamDelegate, @unchecked Sendable {
        /// The reader is gone.
        struct Closed: Error {}

        let stream: InputStream
        private let output: OutputStream
        private let queue = DispatchQueue(label: "HTTPBodyPipe")
        private var rest = Data()
        private var writer: CheckedContinuation<Void, any Error>?
        private var isOpen = false
        private var hasEnded = false
        /// Itself, while the session still reads.
        private var held: HTTPBodyPipe?

        override init() {
            var input: InputStream?
            var output: OutputStream?
            Stream.getBoundStreams(withBufferSize: 16 << 10, inputStream: &input, outputStream: &output)
            guard let input, let output else { fatalError("no bound streams") }
            stream = input
            self.output = output
        }

        /// Returns when the session has room for all of `data`. One call at a time.
        func write(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { writer in
                queue.async { self.begin(data, writer) }
            }
        }

        private func begin(_ data: Data, _ writer: CheckedContinuation<Void, any Error>) {
            guard !hasEnded else { return writer.resume(throwing: Closed()) }
            self.writer = writer
            rest = data
            open()
            flush()
        }

        private func open() {
            guard !isOpen else { return }
            isOpen = true
            output.delegate = self
            CFWriteStreamSetDispatchQueue(output as CFWriteStream, queue)
            output.open()
        }

        deinit { detach() }

        /// The output keeps no strong reference to its delegate.
        private func detach() {
            output.delegate = nil
            CFWriteStreamSetDispatchQueue(output as CFWriteStream, nil)
        }

        /// The end of the body.
        func finish() {
            queue.async { [self] in
                guard !hasEnded else { return }
                end()
                // Without this the reader waits for ever if nothing was written.
                open()
                detach()
                output.close()
            }
        }

        /// Gives the body up. The stream stays open, because the session would take its end for the end of the body and
        /// complete the request. Safe to call twice.
        func close() { queue.async { [self] in end() } }

        /// To be called when the task has completed. Its connection can go on reading for a moment, so a body that was
        /// given up stays until the session has closed its side.
        func taskHasCompleted() {
            queue.async { [self] in
                switch stream.streamStatus {
                case .notOpen, .closed, .error: detach()
                default:
                    guard output.streamStatus != .closed else { return }
                    held = self
                    open()
                }
            }
        }

        func stream(_ stream: Stream, handle event: Stream.Event) {
            switch event {
            case .hasSpaceAvailable: flush()
            case .errorOccurred, .endEncountered:
                end()
                detach()
                held = nil
            default: break
            }
        }

        private func flush() {
            while !rest.isEmpty, output.hasSpaceAvailable {
                let count = rest.withUnsafeBytes { bytes in
                    output.write(bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), maxLength: bytes.count)
                }
                guard count > 0 else { return end() }
                rest = rest.dropFirst(count)
            }
            if rest.isEmpty {
                writer?.resume()
                writer = nil
            }
        }

        private func end() {
            guard !hasEnded else { return }
            hasEnded = true
            writer?.resume(throwing: Closed())
            writer = nil
        }
    }
#else
    /// FoundationNetworking has no bound streams. It reads the body on the one queue that all sessions of the process
    /// share, and waits there (spike S8).
    final class HTTPBodyPipe: Sendable {
        /// The reader is gone.
        struct Closed: Error {}

        private struct State {
            var rest = Data()
            var writer: CheckedContinuation<Void, any Error>?
            var isFinished = false
            var isClosed = false
        }

        private let state = Mutex(State())
        private let changed = DispatchSemaphore(value: 0)

        var stream: InputStream { PipeStream(self) }

        /// Returns when the session has taken all of `data`. One call at a time.
        func write(_ data: Data) async throws {
            guard !data.isEmpty else { return }
            try await withCheckedThrowingContinuation { writer in
                let isClosed = state.withLock { state in
                    guard !state.isClosed else { return true }
                    state.rest = data
                    state.writer = writer
                    return false
                }
                if isClosed { return writer.resume(throwing: Closed()) }
                changed.signal()
            }
        }

        /// The end of the body.
        func finish() {
            state.withLock { $0.isFinished = true }
            changed.signal()
        }

        /// Safe to call twice.
        func close() {
            let writer = state.withLock { state in
                defer { state.writer = nil }
                state.isClosed = true
                return state.writer
            }
            writer?.resume(throwing: Closed())
            changed.signal()
        }

        func taskHasCompleted() {}

        /// Waits for data. 0 at the end, -1 after `close`.
        fileprivate func read(into buffer: UnsafeMutablePointer<UInt8>, upTo count: Int) -> Int {
            while true {
                let (result, writer) = state.withLock { state -> (Int?, CheckedContinuation<Void, any Error>?) in
                    if state.isClosed { return (state.isFinished ? 0 : -1, nil) }
                    if state.rest.isEmpty { return (state.isFinished ? 0 : nil, nil) }
                    let part = state.rest.prefix(count)
                    part.copyBytes(to: buffer, count: part.count)
                    state.rest = state.rest.dropFirst(part.count)
                    guard state.rest.isEmpty else { return (part.count, nil) }
                    defer { state.writer = nil }
                    return (part.count, state.writer)
                }
                writer?.resume()
                if let result { return result }
                changed.wait()
            }
        }
    }

    private final class PipeStream: InputStream {
        private let pipe: HTTPBodyPipe
        private var status = Stream.Status.notOpen

        init(_ pipe: HTTPBodyPipe) {
            self.pipe = pipe
            super.init(data: Data())
        }

        override var hasBytesAvailable: Bool { true }
        override var streamStatus: Stream.Status { status }
        override func open() { status = .open }
        override func close() { status = .closed }
        override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength count: Int) -> Int {
            pipe.read(into: buffer, upTo: count)
        }
    }
#endif
