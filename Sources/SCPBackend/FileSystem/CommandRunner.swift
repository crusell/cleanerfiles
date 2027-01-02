import Foundation
import SSHTransport
import VFS

/// Runs a `ShellCommand` that has both markers on an exec channel of its own, and hands on only what the command printed
/// between them (protocols.md section 5.2).
struct CommandRunner: Sendable {
    /// What a command that does not list prints is far less.
    static let outputLimit = 1 << 20

    /// How a command ended.
    struct Ending {
        let status: Int32
        /// Standard error after the start marker.
        let errorText: Data
        /// The start marker came.
        let hasStarted: Bool
        /// The end marker came, so the output is whole.
        let hasEnded: Bool
    }

    let provider: any SSHChannelProvider
    var limits = SCPTimeLimits()

    /// All output between the markers. Throws the error of the status, and `protocolViolation` when the end marker is
    /// missing although the command succeeded. `name` is the program, for `unsupported`. `isSlow` for a command that
    /// can work for long before it ends.
    func run(_ command: ShellCommand, path: VFSPath, name: String, isSlow: Bool = false) async throws -> Data {
        var output = Data()
        let limit = isSlow ? limits.slowReply : nil
        let ending = try await stream(command, path: path, limit: limit) { bytes in
            output += bytes
            guard output.count <= Self.outputLimit else { throw VFSError.protocolViolation(detail: "output too long") }
        }
        try check(ending, path: path, name: name)
        return output
    }

    /// The error of a command that did not succeed.
    func check(_ ending: Ending, path: VFSPath, name: String) throws {
        if ending.status != 0 {
            if ending.status == 255, ending.errorText.isEmpty { throw VFSError.connectionLost }
            throw SCPFailure.error(ending.errorText, status: ending.status, path: path, command: name)
        }
        guard ending.hasEnded else { throw VFSError.protocolViolation(detail: "the end of the output is missing") }
    }

    /// Gives `consume` the output between the markers in pieces, and returns how the command ended. When `consume`
    /// throws, the channel is closed and the error of standard error is thrown in its place if it has one: a folder
    /// that cannot be read gives lines that a parser refuses. Any other error is thrown as it is, because standard
    /// error may then hold only what start-up files printed. `limit` is for each wait for more output, that of a reply if
    /// there is none.
    func stream(
        _ command: ShellCommand, path: VFSPath, limit: Duration? = nil, consume: (Data) throws -> Void
    ) async throws -> Ending {
        guard let endMarker = command.endMarker else { throw SCPFailure.misuse("A command without an end marker") }
        let channel = try await provider.openExec(Array(command.bytes))
        var marked = MarkedOutput(start: command.startMarker, end: endMarker)
        var status: Int32?
        let limit = limit ?? limits.reply
        do {
            while let bytes = try await within(limit, { try await channel.read(upTo: 64 << 10) }) {
                let body = try marked.append(bytes)
                if !body.isEmpty {
                    do { try consume(body) } catch { throw Refused(error: error) }
                }
            }
        } catch {
            status = await channel.close()
            if error is CancellationError || error as? VFSError == .cancelled || Task.isCancelled {
                throw VFSError.cancelled
            }
            if let refused = error as? Refused {
                let text = SCPFailure.text(ofStandardError: await channel.readError(), after: command.startMarker)
                throw SCPFailure.known(text, status: nil, path: path, command: "") ?? refused.error
            }
            // A remote command that ends with 255 and writes to standard error makes `read` throw this.
            guard case .other("ssh", 255, _)? = error as? VFSError else { throw error }
        }
        // Set only when `read` threw: then the output is not whole.
        let hasEnded = status == nil && marked.hasEnded
        let ending = if let status { status } else { await channel.close() }
        let text = SCPFailure.text(ofStandardError: await channel.readError(), after: command.startMarker)
        return Ending(status: ending, errorText: text, hasStarted: marked.hasStarted, hasEnded: hasEnded)
    }

    /// What `consume` threw.
    private struct Refused: Error {
        let error: any Error
    }
}

/// Cuts the output of a command out of what the channel gives: after the start marker and its newline, before the line
/// of the end marker. What start-up files of the shell print before the first is dropped, also text without a newline
/// at its end (`printf 'Welcome '`, `tput clear`), and so is anything after the second.
struct MarkedOutput {
    /// Far more than start-up files print (protocols.md section 5.4).
    static let noiseLimit = SCPRecordReader.maximumNoise

    private let start: Data
    private let end: Data
    private var buffer = Data()
    /// Whether the first byte of `buffer` begins a line.
    private var isAtLineStart = true
    private(set) var hasStarted = false
    private(set) var hasEnded = false

    /// The markers without their newlines.
    init(start: Data, end: Data) {
        self.start = start + Data("\n".utf8)
        self.end = end + Data("\n".utf8)
    }

    /// The bytes of the output that `bytes` makes certain.
    mutating func append(_ bytes: Data) throws -> Data {
        if hasEnded { return Data() }
        buffer += bytes
        if !hasStarted {
            guard let found = buffer.range(of: start) else {
                guard buffer.count <= Self.noiseLimit else {
                    throw VFSError.protocolViolation(detail: "too much text before the output")
                }
                return Data()
            }
            hasStarted = true
            buffer = Data(buffer[found.upperBound...])
            isAtLineStart = true
        }
        if let found = lineStart(of: end) {
            hasEnded = true
            defer { buffer = Data() }
            return Data(buffer[..<found.lowerBound])
        }
        // What could be the beginning of the end marker stays.
        let certain = max(buffer.count - end.count, 0)
        guard certain > 0 else { return Data() }
        let body = Data(buffer.prefix(certain))
        buffer = Data(buffer.dropFirst(certain))
        isAtLineStart = body.last == UInt8(ascii: "\n")
        return body
    }

    /// The first place where `marker` stands at the beginning of a line.
    private func lineStart(of marker: Data) -> Range<Data.Index>? {
        var from = buffer.startIndex
        while let found = buffer.range(of: marker, in: from..<buffer.endIndex) {
            let begins =
                found.lowerBound == buffer.startIndex
                ? isAtLineStart : buffer[buffer.index(before: found.lowerBound)] == UInt8(ascii: "\n")
            if begins { return found }
            from = buffer.index(after: found.lowerBound)
        }
        return nil
    }
}
