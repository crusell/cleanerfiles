import Foundation
import SSHTransport
import VFS

/// What an upload and a download have in common: one exec channel that runs scp, read through a buffer (protocols.md
/// section 5.4), and the search for the reason when it fails (section 5.6). The server is not trusted, so every text has
/// a limit. Belongs to one actor.
final class SCPRecordReader {
    /// Of what start-up files of the shell print before the marker.
    static let maximumNoise = 64 << 10
    /// Of a record or an error text, without its first byte and the newline.
    static let maximumLine = 8 << 10
    /// What one write hands over, so that the limit counts from the last piece that the server took.
    private static let pieceSize = 64 << 10

    /// What went wrong where only the exit status and standard error can say why.
    private enum Interruption: Error {
        /// A record 0x01 or 0x02 with its text.
        case refused(type: UInt8, text: Data)
        case unexpected(String)
        case ended
    }

    private let channel: any SSHChannel
    private let path: VFSPath
    private let startMarker: Data
    /// Read from the channel and not used yet.
    private var buffer = Data()
    private(set) var isClosed = false
    /// For each wait for the server.
    var limit: Duration

    init(_ channel: any SSHChannel, path: VFSPath, startMarker: Data, limit: Duration) {
        self.channel = channel
        self.limit = limit
        self.path = path
        self.startMarker = startMarker
    }

    // MARK: Reading

    nonisolated(nonsending) func skipToMarker() async throws {
        let line = startMarker + [newline]
        var skipped = 0
        while true {
            if let found = buffer.range(of: line) {
                skipped += found.lowerBound - buffer.startIndex
                guard skipped <= Self.maximumNoise else { break }
                buffer = buffer[found.upperBound...]
                return
            }
            // The rest cannot be the beginning of the marker.
            let kept = buffer.suffix(line.count - 1)
            skipped += buffer.count - kept.count
            guard skipped <= Self.maximumNoise else { break }
            buffer = Data(kept)
            guard try await fill() else { throw Interruption.ended }
        }
        throw VFSError.protocolViolation(detail: "Too much text before the output of scp")
    }

    /// The first byte of a record. Throws when it is an error, with its text.
    nonisolated(nonsending) func recordType() async throws -> UInt8 {
        while buffer.isEmpty {
            guard try await fill() else { throw Interruption.ended }
        }
        let type = buffer.removeFirst()
        guard type == 1 || type == 2 else { return type }
        throw Interruption.refused(type: type, text: try await line(mayEnd: true))
    }

    /// Waits for the 0x00 that means success.
    nonisolated(nonsending) func success() async throws {
        guard try await recordType() == 0 else { throw unexpected("scp sent no valid answer") }
    }

    /// Up to the next newline, without it. With `mayEnd` the end of the output counts as one.
    nonisolated(nonsending) func line(mayEnd: Bool = false) async throws -> Data {
        var line = Data()
        while true {
            let end = buffer.firstIndex(of: newline)
            let part = buffer[..<(end ?? buffer.endIndex)]
            guard part.count <= Self.maximumLine - line.count else {
                throw VFSError.protocolViolation(detail: "Too long a line from scp")
            }
            line.append(part)
            if let end {
                buffer = buffer[(end + 1)...]
                return line
            }
            buffer = Data()
            guard try await fill() else {
                guard mayEnd else { throw Interruption.ended }
                return line
            }
        }
    }

    /// Between 1 and `count` bytes of the file. `count` is positive.
    nonisolated(nonsending) func content(upTo count: Int) async throws -> Data {
        while buffer.isEmpty {
            guard try await fill(count) else { throw Interruption.ended }
        }
        // The usual case, without a copy: the channel has returned no more than was asked for.
        if buffer.count <= count {
            defer { buffer = Data() }
            return buffer
        }
        let data = Data(buffer.prefix(count))
        buffer = buffer.dropFirst(count)
        return data
    }

    /// Returns false at the end of the output.
    private nonisolated(nonsending) func fill(_ count: Int = 64 << 10) async throws -> Bool {
        let data = try await within(limit) { [channel] in try await channel.read(upTo: count) }
        guard let data else { return false }
        if buffer.isEmpty { buffer = data } else { buffer.append(data) }
        return true
    }

    // MARK: Writing

    nonisolated(nonsending) func write(_ data: Data) async throws {
        do {
            var rest = data[...]
            while !rest.isEmpty {
                let piece = rest.prefix(Self.pieceSize)
                try await within(limit) { [channel] in try await channel.write(piece) }
                rest = rest.dropFirst(piece.count)
            }
        } catch let loss as VFSError where isLoss(loss) {
            // scp may have said why before it ended.
            do {
                _ = try await recordType()
            } catch Interruption.ended {
            } catch let error as VFSError where isLoss(error) {
            }
            throw loss
        }
    }

    // MARK: The end

    /// For a byte that does not fit the state.
    func unexpected(_ detail: String) -> any Error { Interruption.unexpected(detail) }

    /// The status of scp. Does nothing after the first call.
    @discardableResult
    nonisolated(nonsending) func close() async -> Int32 {
        guard !isClosed else { return 255 }
        isClosed = true
        return await channel.close()
    }

    /// Closes the channel and turns what one of the calls above has thrown into the error for the caller.
    nonisolated(nonsending) func failure(_ error: any Error) async -> VFSError {
        // Closed by the caller, who has not waited for the call that now fails.
        let isCancelled = error is CancellationError || error as? VFSError == .cancelled
        if isClosed { return isCancelled ? .cancelled : .connectionLost }
        let status = await close()
        if isCancelled { return .cancelled }
        switch error {
        case Interruption.refused(let type, let text):
            // Such a record has no status, so it never means that scp is missing.
            return SCPFailure.known(text, status: nil, path: path, command: command)
                ?? SCPFailure.other(text, code: Int(type))
        case let error as VFSError where !isLoss(error):
            return error
        default:
            break
        }

        let text = SCPFailure.text(ofStandardError: await channel.readError(), after: startMarker)
        if let known = SCPFailure.known(text, status: status, path: path, command: command) { return known }
        return switch (error, status) {
        case (let error as VFSError, _): error
        case (Interruption.unexpected(let detail), _): .protocolViolation(detail: detail)
        case (_, 0): .protocolViolation(detail: "scp ended too early")
        case (_, 255): .connectionLost
        default: SCPFailure.other(text, code: Int(status))
        }
    }

    /// Whether the channel says no more than that scp or the connection is gone.
    private func isLoss(_ error: VFSError) -> Bool {
        switch error {
        case .connectionLost, .other("ssh", 255, _): true
        default: false
        }
    }
}

private let newline = UInt8(ascii: "\n")
private let command = "scp"
