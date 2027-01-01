import Foundation

// The questions a backend can ask the user, and the answers. The engine sends them to the app.

/// The engine-initiated request `confirmHostKey` (security.md sections 6.2 and 6.3).
public struct HostKeyRequest: Codable, Sendable, Equatable {
    public var connection: ConnectionID
    public var host: String
    public var port: UInt16
    public var keyType: String
    public var fingerprint: String
    public var state: HostKeyState

    public init(
        connection: ConnectionID, host: String, port: UInt16, keyType: String, fingerprint: String, state: HostKeyState
    ) {
        self.connection = connection
        self.host = host
        self.port = port
        self.keyType = keyType
        self.fingerprint = fingerprint
        self.state = state
    }
}

public enum HostKeyState: Codable, Sendable, Equatable {
    case unknown
    case changed(TrustedHostKey)
}

/// The key that was trusted before, and where it is stored.
public struct TrustedHostKey: Codable, Sendable, Equatable {
    public var fingerprint: String?
    public var trustedAt: Date?
    public var file: String
    public var line: Int
    /// False when the old key is not in the app-owned file, which is the only file we write.
    public var isReplaceable: Bool

    public init(fingerprint: String?, trustedAt: Date?, file: String, line: Int, isReplaceable: Bool) {
        self.fingerprint = fingerprint
        self.trustedAt = trustedAt
        self.file = file
        self.line = line
        self.isReplaceable = isReplaceable
    }
}

public enum HostKeyDecision: String, Codable, Sendable {
    case trust, connectOnce, replace, cancel
}

/// The engine-initiated request `confirmCertificate` (security.md section 7.2).
/// A failure for which no exception is offered is never sent to the app.
public struct CertificateRequest: Codable, Sendable, Equatable {
    public var connection: ConnectionID
    public var host: String
    public var port: UInt16
    /// Leaf first.
    public var chain: [CertificateSummary]
    public var problem: CertificateProblem

    public init(
        connection: ConnectionID, host: String, port: UInt16, chain: [CertificateSummary], problem: CertificateProblem
    ) {
        self.connection = connection
        self.host = host
        self.port = port
        self.chain = chain
        self.problem = problem
    }
}

public struct CertificateSummary: Codable, Sendable, Equatable {
    public var subject: String
    public var issuer: String
    public var notBefore: Date
    public var notAfter: Date
    /// Of the certificate in DER form.
    public var sha256: Data

    public init(subject: String, issuer: String, notBefore: Date, notAfter: Date, sha256: Data) {
        self.subject = subject
        self.issuer = issuer
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.sha256 = sha256
    }
}

public enum CertificateProblem: String, Codable, Sendable {
    case untrustedIssuer, hostNameMismatch, notValidNow, pinChanged
}

public enum CertificateDecision: String, Codable, Sendable {
    case accept, cancel
}

/// One entry of the app-owned known-hosts file.
public struct KnownHost: Codable, Sendable, Equatable {
    public var hostPattern: String
    public var keyType: String
    public var fingerprint: String
    public var trustedAt: Date?

    public init(hostPattern: String, keyType: String, fingerprint: String, trustedAt: Date?) {
        self.hostPattern = hostPattern
        self.keyType = keyType
        self.fingerprint = fingerprint
        self.trustedAt = trustedAt
    }

    /// The name of a host in known_hosts: `[host]:port` for any port but 22.
    package static func pattern(host: String, port: UInt16) -> String {
        port == SSHOptions.defaultPort ? host : "[\(host)]:\(port)"
    }
}

/// The secrets the engine can ask the app for (protocols.md section 2.2).
public enum CredentialKind: String, Codable, Sendable {
    case password
    case keyPassphrase
    case oneTimeCode
    case s3SecretKey
    case s3SessionToken  // asked for together with `s3SecretKey`; the app answers both from one sheet
    case archivePassword
}

/// The engine-initiated request `needCredential`.
public struct CredentialRequest: Codable, Sendable, Equatable {
    public var kind: CredentialKind
    public var fileSystem: FileSystemID  // a connection, or an archive for `archivePassword`
    public var prompt: String

    public init(kind: CredentialKind, fileSystem: FileSystemID, prompt: String) {
        self.kind = kind
        self.fileSystem = fileSystem
        self.prompt = prompt
    }
}
