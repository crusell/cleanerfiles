import Foundation
import VFS

/// Counts what is sent. `finish` lets `check` look at the file that the server has then.
actor FTPUpload: ByteSink {
    private let content: any ByteSink
    private let check: @Sendable (_ sent: UInt64) async throws -> Void
    private var sent: UInt64 = 0

    init(_ content: any ByteSink, check: @escaping @Sendable (_ sent: UInt64) async throws -> Void) {
        self.content = content
        self.check = check
    }

    func write(_ data: Data) async throws {
        try await content.write(data)
        sent += UInt64(data.count)
    }

    func finish() async throws {
        try await content.finish()
        try await check(sent)
    }

    func abort() async { await content.abort() }

    var leavesGap: Bool { get async { await content.leavesGap } }
}

/// What is behind the end of a file.
struct NoBytes: ByteSource {
    func read(upTo count: Int) -> Data? { nil }
    func close() {}
}
