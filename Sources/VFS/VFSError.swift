import Diagnostics

public enum VFSError: Error, Equatable, Codable, Sendable {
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
    case connectionLost, timedOut  // retryable, as the next
    /// `retryAfter` is the number of seconds that the server asked to be left alone, if it did.
    case serverBusy(retryAfter: Int? = nil)
    case hostNotFound(String)
    case connectionRefused  // connect-time failures; retried only by the pool's reconnect back-off
    case cancelled
    case protocolViolation(detail: String)  // server sent something we cannot parse
    case other(domain: String, code: Int, message: String)

    /// Of `ByteSink.finish`: the content is complete and in its place, but not the date or the permissions that
    /// `WriteOptions` asked for.
    public static let attributesNotSet = VFSError.other(
        domain: "VFS", code: 1, message: "The date or the permissions of the file could not be set")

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

    /// Says nothing about the item that was asked for: the connection could not be made, or the call was cancelled.
    /// Of a connection that was lost, see `isRetryable`.
    public var concernsConnection: Bool {
        switch self {
        case .authenticationFailed, .hostKeyRejected, .certificateRejected, .hostNotFound, .connectionRefused,
            .cancelled:
            true
        case .notFound, .alreadyExists, .permissionDenied, .notADirectory, .isADirectory, .directoryNotEmpty,
            .insufficientSpace, .quotaExceeded, .nameInvalid, .readOnly, .unsupported, .connectionLost, .timedOut,
            .serverBusy, .protocolViolation, .other:
            false
        }
    }

    /// Text is cleaned here too, because the app does not trust the engine to have done it.
    public init(from decoder: any Decoder) throws {
        self.init(try CodableForm(from: decoder))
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
        case .nameInvalid(let text): self = .nameInvalid(text.text)
        case .readOnly: self = .readOnly
        case .unsupported(let operation): self = .unsupported(operation: operation.text)
        case .authenticationFailed(let reason): self = .authenticationFailed(reason: reason.text)
        case .hostKeyRejected: self = .hostKeyRejected
        case .certificateRejected(let reason): self = .certificateRejected(reason: reason.text)
        case .connectionLost: self = .connectionLost
        case .timedOut: self = .timedOut
        case .serverBusy(let wait): self = .serverBusy(retryAfter: wait?.seconds)
        case .hostNotFound(let text): self = .hostNotFound(text.text)
        case .connectionRefused: self = .connectionRefused
        case .cancelled: self = .cancelled
        case .protocolViolation(let detail): self = .protocolViolation(detail: detail.text)
        case .other(let domain, let code, let message):
            self = .other(domain: domain.text, code: code, message: message.text)
        }
    }
}

/// Text that is cleaned however it is made, so no case of `CodableForm` can carry raw server text.
private struct CleanText: Codable {
    let text: String

    init(_ raw: String) { text = ServerText.cleaned(raw) }

    init(from decoder: any Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

/// Anything but a number of seconds is read as no wait, so that a damaged one costs neither the error nor the item.
private struct StatedWait: Codable {
    let seconds: Int?

    init(_ seconds: Int) { self.seconds = seconds < 0 ? nil : min(seconds, VFSError.maxRetryAfter) }

    init(from decoder: any Decoder) throws {
        let known = try? decoder.singleValueContainer().decode(Int.self)
        seconds = known.flatMap { Self($0).seconds }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(seconds)
    }
}

/// The same cases with synthesised Codable. Paths stay as they are, because they must keep their exact raw bytes.
private enum CodableForm: Codable {
    case notFound(VFSPath)
    case alreadyExists(VFSPath)
    case permissionDenied(VFSPath)
    case notADirectory(VFSPath)
    case isADirectory(VFSPath)
    case directoryNotEmpty(VFSPath)
    case insufficientSpace
    case quotaExceeded
    case nameInvalid(CleanText)
    case readOnly
    case unsupported(operation: CleanText)
    case authenticationFailed(reason: CleanText)
    case hostKeyRejected
    case certificateRejected(reason: CleanText)
    case connectionLost
    case timedOut
    case serverBusy(retryAfter: StatedWait?)
    case hostNotFound(CleanText)
    case connectionRefused
    case cancelled
    case protocolViolation(detail: CleanText)
    case other(domain: CleanText, code: Int, message: CleanText)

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
        case .nameInvalid(let text): self = .nameInvalid(CleanText(text))
        case .readOnly: self = .readOnly
        case .unsupported(let operation): self = .unsupported(operation: CleanText(operation))
        case .authenticationFailed(let reason): self = .authenticationFailed(reason: CleanText(reason))
        case .hostKeyRejected: self = .hostKeyRejected
        case .certificateRejected(let reason): self = .certificateRejected(reason: CleanText(reason))
        case .connectionLost: self = .connectionLost
        case .timedOut: self = .timedOut
        case .serverBusy(let seconds): self = .serverBusy(retryAfter: seconds.map(StatedWait.init))
        case .hostNotFound(let text): self = .hostNotFound(CleanText(text))
        case .connectionRefused: self = .connectionRefused
        case .cancelled: self = .cancelled
        case .protocolViolation(let detail): self = .protocolViolation(detail: CleanText(detail))
        case .other(let domain, let code, let message):
            self = .other(domain: CleanText(domain), code: code, message: CleanText(message))
        }
    }
}
