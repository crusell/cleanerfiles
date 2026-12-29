import Diagnostics
import Foundation
import SSHTransport
import VFS

/// What was agreed at the start of an SFTP session (protocols.md section 4.2). It never changes; all state is in the
/// actor `pipeline`.
struct SFTPSession: Sendable {
    let pipeline: SFTPPipeline
    let extensions: SFTPServerExtensions
    /// nil if the server does not offer limits@openssh.com or refuses it.
    let limits: SFTPLimits?
    /// The login folder, as the server names it.
    let home: [UInt8]

    /// Of one READ.
    var readLength: Int { Self.requestLength(limits?.readLength) }
    /// Of one WRITE.
    var writeLength: Int { Self.requestLength(limits?.writeLength) }

    /// Takes over the channel: after a failure it is closed. `serverVersion` is the SSH version string, nil if unknown
    /// (the system's ssh does not tell it). Throws only VFSError; `unsupported` when the server has no SFTP.
    static func open<C: Clock<Duration>>(
        on channel: any SSHChannel, serverVersion: String? = nil, timeLimits: SFTPTimeLimits = SFTPTimeLimits(),
        clock: C = ContinuousClock()
    ) async throws -> SFTPSession {
        let pipeline = SFTPPipeline(channel: channel, timeLimits: timeLimits, clock: clock)
        do {
            let (version, offered) = try await pipeline.handshake()
            let extensions = try SFTPServerExtensions(
                version: version, extensions: offered, serverVersion: serverVersion)
            let limits = extensions.supported.contains(.limits) ? try await limits(from: pipeline) : nil
            return SFTPSession(
                pipeline: pipeline, extensions: extensions, limits: limits, home: try await home(from: pipeline))
        } catch {
            let error = error as? VFSError ?? .connectionLost
            // For what was found in a reply. A cancellation is no failure of the server.
            if error != .cancelled { await pipeline.fail(error) }
            await pipeline.close()
            throw error
        }
    }

    private static func limits(from pipeline: SFTPPipeline) async throws -> SFTPLimits? {
        switch try await pipeline.request({ SFTPExtendedRequest.limits.request(id: $0) }) {
        case .extendedReply(_, let body): try SFTPLimits(body: body)
        case .status: nil
        default: throw VFSError.protocolViolation(detail: "SFTP reply of the wrong type to limits")
        }
    }

    private static func home(from pipeline: SFTPPipeline) async throws -> [UInt8] {
        switch try await pipeline.request({ .realpath(id: $0, path: Array(".".utf8)) }) {
        case .name(_, let names):
            guard names.count == 1, !names[0].filename.isEmpty else {
                throw VFSError.protocolViolation(detail: "SFTP reply to REALPATH without exactly one name")
            }
            return names[0].filename
        // The rows of protocols.md section 4.5 that need no path: there is none of the user's here.
        case .status(_, let code, let text):
            switch code {
            case .badMessage: throw VFSError.protocolViolation(detail: "SFTP server calls REALPATH a bad message")
            case .noConnection, .connectionLost: throw VFSError.connectionLost
            case .unsupported: throw VFSError.unsupported(operation: "realpath")
            default:
                throw VFSError.other(
                    domain: "sftp", code: Int(code.rawValue),
                    message: ServerText.cleaned(String(decoding: text?.message ?? [], as: UTF8.self)))
            }
        default: throw VFSError.protocolViolation(detail: "SFTP reply of the wrong type to REALPATH")
        }
    }

    private static func requestLength(_ limit: UInt64?) -> Int {
        guard let limit, limit > 0 else { return 32 << 10 }
        return Int(min(limit, UInt64(SFTPPipeline.maximumRequestPayload)))
    }
}
