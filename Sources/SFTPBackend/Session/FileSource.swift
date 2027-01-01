import Foundation
import VFS

extension SFTPSession {
    /// `window`: how many READs may be outstanding or waiting to be read by the engine; a test passes 1.
    func openRead(
        _ path: VFSPath, offset: UInt64, window: Int = SFTPPipeline.maximumRequests
    ) async throws -> SFTPFileSource {
        let handle = try await pipeline.openFile(path, .read)
        do {
            let attributes = try await pipeline.attributes(of: handle, path: path)
            // S_IFMT and S_IFDIR. Some servers open a directory and refuse only the READ.
            if let mode = attributes.permissions, mode & 0o170000 == 0o040000 { throw VFSError.isADirectory(path) }
            return await SFTPFileSource(
                pipeline: pipeline, handle: handle, path: path, size: attributes.size ?? 0, offset: offset,
                readLength: readLength, window: window)
        } catch {
            pipeline.closeFile(handle)
            throw error
        }
    }
}

/// Reads a file ahead of the engine, in chunks of one READ each. What was asked for and what has come but was not read
/// yet are together at most `window` chunks and 8 MiB; the pipeline itself bounds only what has no reply.
///
/// The size from FSTAT only says how far to read ahead. What ends the file is the EOF of the server, so a file that has
/// grown or shrunk, or whose size the server does not know, is read to its real end. That costs one READ beyond the
/// size, which is sent with the others.
///
/// One call of `read` at a time, as the engine makes them. `close` can come at any time.
actor SFTPFileSource: ByteSource {
    private struct Chunk {
        let length: Int
        /// Does not hold the source, so that one that is released without `close` ends.
        let task: Task<Fetched, Never>
    }

    private let pipeline: SFTPPipeline
    private let handle: [UInt8]
    private let path: VFSPath
    private let size: UInt64
    private let readLength: Int
    private let window: Int

    /// In the order of the file. A chunk stays until its last byte was read, and the one that has the end for good.
    /// Empty only for an offset that no file has, and after `stop`.
    private var chunks: [Chunk] = []
    /// What is left of the first chunk; nil while nobody has waited for it.
    private var rest: Fetched?
    /// Of the next chunk.
    private var nextOffset: UInt64
    /// Closed, or a read was cancelled. Every read then throws `cancelled`.
    private var isStopped = false
    private var isClosed = false

    fileprivate init(
        pipeline: SFTPPipeline, handle: [UInt8], path: VFSPath, size: UInt64, offset: UInt64, readLength: Int,
        window: Int
    ) async {
        self.pipeline = pipeline
        self.handle = handle
        self.path = path
        self.size = size
        self.readLength = readLength
        self.window = window
        nextOffset = offset
        // No file is longer than Int64.max, and a server refuses a READ beyond that instead of answering EOF.
        if offset <= UInt64(Int64.max) - UInt64(readLength) { readAhead() }
    }

    deinit {
        for chunk in chunks { chunk.task.cancel() }
        if !isClosed { pipeline.closeFile(handle) }
    }

    /// The bytes that came before an error are given out first, and then every call throws the error. A cancelled call
    /// throws `cancelled` at once, and so do all calls after it: only `close` is left then.
    func read(upTo count: Int) async throws -> Data? {
        precondition(count > 0)
        try checkStop()
        guard let chunk = chunks.first else { return nil }
        if rest == nil {
            let fetched = await withTaskCancellationHandler {
                await chunk.task.value
            } onCancel: {
                chunk.task.cancel()
            }
            // Again, because `close` can have come in between.
            try checkStop()
            rest = fetched
            if fetched.end != nil { cancelChunks(from: 1) }
        }
        guard let fetched = rest, !fetched.data.isEmpty else {
            // Only the chunk with the end can have no bytes left.
            if case .failure(let error) = rest?.end { throw error }
            return nil
        }
        let part = fetched.data.prefix(count)
        let left = fetched.data.dropFirst(count)
        if left.isEmpty, fetched.end == nil {
            rest = nil
            chunks.removeFirst()
            readAhead()
        } else {
            rest?.data = left
        }
        // The engine may count the bytes from 0.
        return part.startIndex == 0 ? part : Data(part)
    }

    /// Does not wait for the reply to CLOSE. It can tell nothing about a file that was only read, and the engine closes
    /// the source right after an abort of the sink, which may already have used half of the second that a cancellation
    /// has.
    func close() async {
        stop()
        guard !isClosed else { return }
        isClosed = true
        // Behind every READ: those that are not with the pipeline yet are cancelled and never sent.
        pipeline.closeFile(handle)
    }

    private func checkStop() throws {
        if Task.isCancelled { stop() }
        if isStopped { throw VFSError.cancelled }
    }

    private func stop() {
        isStopped = true
        cancelChunks(from: 0)
        rest = nil
    }

    private func cancelChunks(from first: Int) {
        for chunk in chunks.dropFirst(first) { chunk.task.cancel() }
        chunks.removeLast(max(0, chunks.count - first))
    }

    /// Asks for as many chunks as the bounds allow, and always for at least one. Beyond the size there is one at a time.
    private func readAhead() {
        while chunks.isEmpty || chunks.count < window {
            if nextOffset > size, !chunks.isEmpty { return }
            let length = nextOffset < size ? Int(min(UInt64(readLength), size - nextOffset)) : readLength
            guard chunks.reduce(length, { $0 + $1.length }) <= SFTPPipeline.maximumPayload else { return }
            let task = pipeline.startFetch(length, at: nextOffset, of: handle, path: path)
            chunks.append(Chunk(length: length, task: task))
            nextOffset += UInt64(length)
        }
    }
}

/// The bytes of one chunk.
private struct Fetched {
    var data = Data()
    /// Why nothing comes after `data`: the end of the file, or an error. nil when the chunk is complete.
    var end: Result<Void, VFSError>?
}

extension SFTPPipeline {
    /// Tasks that one caller starts one after the other send their READs in that order. Not isolated to the caller, whom
    /// the task would hold.
    fileprivate nonisolated func startFetch(
        _ length: Int, at offset: UInt64, of handle: [UInt8], path: VFSPath
    ) -> Task<Fetched, Never> {
        Task.immediate { await self.fetch(length, at: offset, of: handle, path: path) }
    }

    /// A server may answer a READ with fewer bytes, so the remainder is asked for until the chunk is full.
    ///
    /// Isolated, because another executor on the way could change the order of the calls.
    fileprivate func fetch(
        _ length: Int, at offset: UInt64, of handle: [UInt8], path: VFSPath
    ) async -> Fetched {
        var fetched = Fetched()
        do {
            while fetched.data.count < length {
                let position = offset + UInt64(fetched.data.count)
                let missing = length - fetched.data.count
                let reply = try await request {
                    .read(id: $0, handle: handle, offset: position, length: UInt32(missing))
                }
                switch reply {
                case .data(_, let data):
                    // An empty one would be asked for again and again.
                    guard !data.isEmpty, data.count <= missing else {
                        throw await violation("SFTP server answers READ with the wrong number of bytes")
                    }
                    if fetched.data.isEmpty { fetched.data = data } else { fetched.data.append(data) }
                case .status(_, .endOfFile, _):
                    fetched.end = .success(())
                    return fetched
                case .status(_, let code, let text) where code != .ok:
                    throw VFSError(code, text, path: path, operation: "READ")
                default:
                    throw await violation("SFTP reply of the wrong type to READ")
                }
            }
        } catch {
            fetched.end = .failure(error as? VFSError ?? .connectionLost)
        }
        return fetched
    }
}
