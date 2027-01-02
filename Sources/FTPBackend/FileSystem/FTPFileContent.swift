import Foundation
import VFS

/// Counts what is sent. `finish` lets `check` look at the file that the server has then.
actor FTPUpload: ByteSink {
    private let content: any ByteSink
    private let failure: @Sendable (any Error) async -> VFSError
    private let check: @Sendable (_ sent: UInt64) async throws -> Void
    private var sent: UInt64 = 0

    /// `failure` gives the error of a refusal that comes after the first data.
    init(
        _ content: any ByteSink, failure: @escaping @Sendable (any Error) async -> VFSError,
        check: @escaping @Sendable (_ sent: UInt64) async throws -> Void
    ) {
        self.content = content
        self.failure = failure
        self.check = check
    }

    func write(_ data: Data) async throws {
        do { try await content.write(data) } catch { throw await failure(error) }
        sent += UInt64(data.count)
    }

    func finish() async throws {
        do { try await content.finish() } catch { throw await failure(error) }
        try await check(sent)
    }

    func abort() async { await content.abort() }

    var leavesGap: Bool { get async { await content.leavesGap } }
}

/// Counts what comes. At the end `check` compares it with the file on the server. `failure` gives the error of a refusal
/// that comes after the first reply.
actor FTPDownload: ByteSource {
    private let content: any ByteSource
    private let failure: @Sendable (any Error) async -> VFSError
    private let check: @Sendable (_ received: UInt64) async throws -> Void
    private var received: UInt64 = 0
    private var isChecked = false

    init(
        _ content: any ByteSource, failure: @escaping @Sendable (any Error) async -> VFSError,
        check: @escaping @Sendable (_ received: UInt64) async throws -> Void
    ) {
        self.content = content
        self.failure = failure
        self.check = check
    }

    func read(upTo count: Int) async throws -> Data? {
        do {
            if let data = try await content.read(upTo: count) {
                received += UInt64(data.count)
                return data
            }
            if !isChecked { try await check(received) }
            isChecked = true
            return nil
        } catch { throw await failure(error) }
    }

    func close() async { await content.close() }
}

/// What is behind the end of a file.
struct NoBytes: ByteSource {
    func read(upTo count: Int) -> Data? { nil }
    func close() {}
}
