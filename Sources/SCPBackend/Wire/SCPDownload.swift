import Foundation
import SSHTransport
import VFS

/// The answer to `scp -f` for one file (protocols.md section 5.4).
package actor SCPDownload: ByteSource {
    package nonisolated let size: UInt64
    package nonisolated let permissions: UInt16
    /// In seconds since 1970, when the server sent it.
    package nonisolated let modified: Int64?

    private let scp: SCPRecordReader
    private var remaining: UInt64
    private var isReading = false
    /// The server has confirmed that all of the file was sent.
    private var isComplete = false

    /// Returns when the server has announced the file. Owns the channel from the call on: any failure has closed it.
    package static func start(
        _ path: VFSPath, on channel: any SSHChannel, startMarker: Data
    ) async throws -> SCPDownload {
        let scp = SCPRecordReader(channel, path: path, startMarker: startMarker)
        do {
            try await scp.skipToMarker()
            try await scp.write(success)
            var type = try await scp.recordType()
            var modified: Int64?
            if type == UInt8(ascii: "T") {
                modified = try modificationTime(await scp.line())
                try await scp.write(success)
                type = try await scp.recordType()
            }
            // Only one file was asked for, so neither a folder nor a second time fits.
            guard type == UInt8(ascii: "C") else { throw scp.unexpected("scp sent no valid file record") }
            let (permissions, size) = try file(await scp.line())
            try await scp.write(success)
            return SCPDownload(scp, size: size, permissions: permissions, modified: modified)
        } catch {
            throw await scp.failure(error)
        }
    }

    private init(_ scp: sending SCPRecordReader, size: UInt64, permissions: UInt16, modified: Int64?) {
        self.scp = scp
        self.size = size
        self.permissions = permissions
        self.modified = modified
        remaining = size
    }

    /// nil only after exactly `size` bytes and the server's word that they are all, because scp reports there that it
    /// could not read the file.
    package func read(upTo count: Int) async throws -> Data? {
        if isComplete { return nil }
        guard !scp.isClosed else { throw VFSError.connectionLost }
        guard !isReading else { throw VFSError.other(domain: "scp", code: 0, message: "Two reads at once") }
        guard count > 0 else { return Data() }
        isReading = true
        defer { isReading = false }
        do {
            if remaining > 0 {
                let data = try await scp.content(upTo: Int(min(UInt64(count), remaining)))
                remaining -= UInt64(data.count)
                return data
            }
            try await scp.success()
            try await scp.write(success)
        } catch {
            throw await scp.failure(error)
        }
        isComplete = true
        await scp.close()
        return nil
    }

    package func close() async {
        await scp.close()
    }
}

let success = Data([0])

/// `<seconds> <microseconds> <seconds> <microseconds>`, of the last change and the last access.
private func modificationTime(_ record: Data) throws -> Int64 {
    let fields = record.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false).map(number)
    guard fields.count == 4, !fields.contains(nil), let modified = fields[0].flatMap(Int64.init(exactly:)) else {
        throw VFSError.protocolViolation(detail: "Malformed time record from scp")
    }
    return modified
}

/// `<mode> <size> <name>`. The name is ignored (security.md section 4.2).
private func file(_ record: Data) throws -> (permissions: UInt16, size: UInt64) {
    let fields = record.split(separator: UInt8(ascii: " "), maxSplits: 2, omittingEmptySubsequences: false)
    guard fields.count == 3, fields[0].count == 4, fields[0].allSatisfy((0x30...0x37).contains),
        let size = number(fields[1])
    else { throw VFSError.protocolViolation(detail: "Malformed file record from scp") }
    return (fields[0].reduce(0) { $0 << 3 | UInt16($1 & 7) }, size)
}

/// Decimal digits and nothing else; nil also when the number does not fit.
private func number(_ digits: Data) -> UInt64? {
    guard !digits.isEmpty else { return nil }
    var number: UInt64 = 0
    for digit in digits {
        guard (0x30...0x39).contains(digit) else { return nil }
        let (product, overflows) = number.multipliedReportingOverflow(by: 10)
        let (sum, carries) = product.addingReportingOverflow(UInt64(digit & 0x0F))
        guard !overflows, !carries else { return nil }
        number = sum
    }
    return number
}
