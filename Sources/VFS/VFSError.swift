import Diagnostics

public enum VFSError: Error, Codable, Sendable {
    case notFound(VFSPath)
    case alreadyExists(VFSPath)
    case permissionDenied(VFSPath)
    case notADirectory(VFSPath)
    case isADirectory(VFSPath)
    case directoryNotEmpty(VFSPath)
    case insufficientSpace, quotaExceeded
    case nameInvalid(String)
    case readOnly
    case unsupported(operation: String)
    case authenticationFailed(reason: String)
    case hostKeyRejected
    case certificateRejected(reason: String)
    case connectionLost, timedOut, serverBusy  // retryable
    case hostNotFound(String)
    case connectionRefused  // connect-time failures; retried only by the pool's reconnect back-off
    case cancelled
    case protocolViolation(detail: String)  // server sent something we cannot parse
    case other(domain: String, code: Int, message: String)

    public var isRetryable: Bool {
        switch self {
        case .connectionLost, .timedOut, .serverBusy: true
        case .notFound, .alreadyExists, .permissionDenied, .notADirectory, .isADirectory, .directoryNotEmpty,
            .insufficientSpace, .quotaExceeded, .nameInvalid, .readOnly, .unsupported, .authenticationFailed,
            .hostKeyRejected, .certificateRejected, .hostNotFound, .connectionRefused, .cancelled,
            .protocolViolation, .other:
            false
        }
    }

    /// Text is cleaned here too, because the app does not trust the engine to have done it.
    public init(from decoder: any Decoder) throws {
        let received = VFSError(try CodableForm(from: decoder))
        self.init(CodableForm(received))
    }

    /// Text is cleaned here, so nothing a server sent leaves the process as it came.
    public func encode(to encoder: any Encoder) throws {
        try CodableForm(self).encode(to: encoder)
    }

    private init(_ form: CodableForm) {
        switch form {
        case .notFound(let path): self = .notFound(path)
        case .alreadyExists(let path): self = .alreadyExists(path)
        case .permissionDenied(let path): self = .permissionDenied(path)
        case .notADirectory(let path): self = .notADirectory(path)
        case .isADirectory(let path): self = .isADirectory(path)
        case .directoryNotEmpty(let path): self = .directoryNotEmpty(path)
        case .insufficientSpace: self = .insufficientSpace
        case .quotaExceeded: self = .quotaExceeded
        case .nameInvalid(let text): self = .nameInvalid(text)
        case .readOnly: self = .readOnly
        case .unsupported(let operation): self = .unsupported(operation: operation)
        case .authenticationFailed(let reason): self = .authenticationFailed(reason: reason)
        case .hostKeyRejected: self = .hostKeyRejected
        case .certificateRejected(let reason): self = .certificateRejected(reason: reason)
        case .connectionLost: self = .connectionLost
        case .timedOut: self = .timedOut
        case .serverBusy: self = .serverBusy
        case .hostNotFound(let text): self = .hostNotFound(text)
        case .connectionRefused: self = .connectionRefused
        case .cancelled: self = .cancelled
        case .protocolViolation(let detail): self = .protocolViolation(detail: detail)
        case .other(let domain, let code, let message): self = .other(domain: domain, code: code, message: message)
        }
    }
}

/// The same cases with synthesised Codable.
private enum CodableForm: Codable {
    case notFound(VFSPath)
    case alreadyExists(VFSPath)
    case permissionDenied(VFSPath)
    case notADirectory(VFSPath)
    case isADirectory(VFSPath)
    case directoryNotEmpty(VFSPath)
    case insufficientSpace
    case quotaExceeded
    case nameInvalid(String)
    case readOnly
    case unsupported(operation: String)
    case authenticationFailed(reason: String)
    case hostKeyRejected
    case certificateRejected(reason: String)
    case connectionLost
    case timedOut
    case serverBusy
    case hostNotFound(String)
    case connectionRefused
    case cancelled
    case protocolViolation(detail: String)
    case other(domain: String, code: Int, message: String)

    /// Cleans every text. Paths stay as they are, because they must keep their exact raw bytes.
    init(_ error: VFSError) {
        switch error {
        case .notFound(let path): self = .notFound(path)
        case .alreadyExists(let path): self = .alreadyExists(path)
        case .permissionDenied(let path): self = .permissionDenied(path)
        case .notADirectory(let path): self = .notADirectory(path)
        case .isADirectory(let path): self = .isADirectory(path)
        case .directoryNotEmpty(let path): self = .directoryNotEmpty(path)
        case .insufficientSpace: self = .insufficientSpace
        case .quotaExceeded: self = .quotaExceeded
        case .nameInvalid(let text): self = .nameInvalid(ServerText.cleaned(text))
        case .readOnly: self = .readOnly
        case .unsupported(let operation): self = .unsupported(operation: ServerText.cleaned(operation))
        case .authenticationFailed(let reason): self = .authenticationFailed(reason: ServerText.cleaned(reason))
        case .hostKeyRejected: self = .hostKeyRejected
        case .certificateRejected(let reason): self = .certificateRejected(reason: ServerText.cleaned(reason))
        case .connectionLost: self = .connectionLost
        case .timedOut: self = .timedOut
        case .serverBusy: self = .serverBusy
        case .hostNotFound(let text): self = .hostNotFound(ServerText.cleaned(text))
        case .connectionRefused: self = .connectionRefused
        case .cancelled: self = .cancelled
        case .protocolViolation(let detail): self = .protocolViolation(detail: ServerText.cleaned(detail))
        case .other(let domain, let code, let message):
            self = .other(domain: ServerText.cleaned(domain), code: code, message: ServerText.cleaned(message))
        }
    }
}
