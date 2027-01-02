import Foundation
import SSHTransport
import VFS

/// What the C record, and the T record before it, announce.
package struct SCPUploadHeader: Equatable, Sendable {
    package let size: UInt64
    package let permissions: UInt16
    /// In seconds since 1970. nil when not asked for or before 1970, which scp cannot carry.
    package let modified: Int64?

    package init(_ options: WriteOptions) throws {
        if case .resume = options.mode { throw VFSError.unsupported(operation: "resume") }
        guard let size = options.expectedSize else {
            throw VFSError.unsupported(operation: "upload of unknown size")
        }
        self.size = size
        permissions = (options.permissions ?? 0o644) & 0o7777
        modified = options.modified.flatMap { $0.seconds >= 0 ? $0.seconds : nil }
    }
}

/// One file for `scp -t` (protocols.md section 5.4).
package actor SCPUpload: ByteSink {
    private let scp: SCPRecordReader
    private let limits: SCPTimeLimits
    private var remaining: UInt64
    private var isWriting = false

    /// Returns when the server has accepted the header. Owns the channel from the call on: any failure has closed it.
    package static func start(
        _ header: SCPUploadHeader, to path: VFSPath, on channel: any SSHChannel, startMarker: Data,
        limits: SCPTimeLimits = SCPTimeLimits()
    ) async throws -> SCPUpload {
        let scp = SCPRecordReader(channel, path: path, startMarker: startMarker, limit: limits.reply)
        do {
            try await scp.skipToMarker()
            try await scp.success()
            if let modified = header.modified {
                try await scp.write(Data("T\(modified) 0 \(modified) 0\n".utf8))
                try await scp.success()
            }
            let mode = padded(header.permissions, to: 4, radix: 8)
            // The server ignores the name, because the target is the path of a file.
            try await scp.write(Data("C\(mode) \(header.size) f\n".utf8))
            try await scp.success()
            scp.limit = limits.dataStall
            return SCPUpload(scp, size: header.size, limits: limits)
        } catch {
            throw await scp.failure(error)
        }
    }

    private init(_ scp: sending SCPRecordReader, size: UInt64, limits: SCPTimeLimits) {
        self.scp = scp
        self.limits = limits
        remaining = size
    }

    package func write(_ data: Data) async throws {
        try begin()
        defer { isWriting = false }
        do {
            guard UInt64(data.count) <= remaining else { throw SCPFailure.misuse("More bytes than announced") }
            remaining -= UInt64(data.count)
            try await scp.write(data)
        } catch {
            throw await scp.failure(error)
        }
    }

    /// The server's answer to the last 0x00 is the proof that it has the file, so the exit status does not count.
    package func finish() async throws {
        try begin()
        defer { isWriting = false }
        do {
            guard remaining == 0 else { throw SCPFailure.misuse("Fewer bytes than announced") }
            try await scp.write(success)
            scp.limit = limits.lastAnswer
            try await scp.success()
        } catch {
            throw await scp.failure(error)
        }
        // Not before the answer: `close()` gives scp only 500 ms.
        await scp.close()
    }

    /// What the server has of the file stays there.
    package func abort() async {
        await scp.close()
    }

    /// A `finish` within a `write` would put its 0x00 into the data.
    private func begin() throws {
        guard !scp.isClosed else { throw VFSError.connectionLost }
        guard !isWriting else { throw SCPFailure.misuse("Two writes at once") }
        isWriting = true
    }
}
