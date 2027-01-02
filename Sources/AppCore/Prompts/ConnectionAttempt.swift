import Credentials
import Diagnostics
import EngineProtocol
import Foundation
import VFS

/// One attempt of the engine to log in, and what has been asked during it. A new attempt is a new object, so whoever
/// comes back from a wait can tell whether it is still the same one.
@MainActor
final class ConnectionAttempt {
    /// A typed secret that is stored when the connection is connected.
    struct Remembered {
        let secret: Secret
        let reference: CredentialReference
        let name: String
    }

    /// Two prompts of ssh for passphrases are about one key if their text is the same.
    private struct Subject: Hashable {
        let kind: CredentialKind
        let prompt: String?
    }

    var origin: PromptOrigin
    /// It belongs to a `connect` of the app whose first `connecting` the engine has not reported yet.
    var awaitsEngine: Bool
    /// It has other values than the login that the engine still has. Until that one has ended, a question is its question,
    /// and would get the secret of the new address.
    var followsOtherValues = false
    /// How many times `connect` was sent for it. Only the end of the last one counts.
    var connects = 0
    /// The state of the connection has changed since the attempt began.
    var hasReport = false
    var remembered: Remembered?
    /// The connection whose password may be sent unencrypted in this attempt.
    var acceptedUnencrypted: ConnectionSpec?
    /// Typed with the secret key, for the request that follows it. Never stored.
    var sessionToken: Secret?
    /// The requests for passwords and passphrases so far. It never goes back.
    private(set) var secretRequests = 0
    private var counts: [Subject: Int] = [:]
    private var answeredByKeychain: Set<CredentialKind> = []

    init(origin: PromptOrigin, awaitsEngine: Bool) {
        self.origin = origin
        self.awaitsEngine = awaitsEngine
    }

    /// The engine logs in from the start again.
    func beginAnew() {
        remembered = nil
        acceptedUnencrypted = nil
        sessionToken = nil
        counts = [:]
        answeredByKeychain = []
    }

    /// How often this secret has been asked for, this time included.
    func count(_ request: CredentialRequest) -> Int {
        secretRequests += 1
        let subject = Subject(kind: request.kind, prompt: request.kind == .keyPassphrase ? request.prompt : nil)
        counts[subject, default: 0] += 1
        return counts[subject, default: 0]
    }

    func mayUseKeychain(for kind: CredentialKind) -> Bool { !answeredByKeychain.contains(kind) }

    /// Whether the Keychain may answer. It may once for each kind.
    func takeKeychainAnswer(_ kind: CredentialKind) -> Bool {
        answeredByKeychain.insert(kind).inserted
    }
}

extension CredentialRequest {
    /// The path in the exact prompt of ssh for a passphrase. nil for any other text, which must not reach the Keychain
    /// (security.md section 5.7).
    public var keyPath: String? {
        // By scalars, because a path can begin with one that joins the quotation mark before it.
        let (start, end) = ("Enter passphrase for key '".unicodeScalars, "': ".unicodeScalars)
        let text = prompt.unicodeScalars
        guard kind == .keyPassphrase, text.count > start.count + end.count, text.starts(with: start),
            text.suffix(end.count).elementsEqual(end)
        else { return nil }
        return String(String.UnicodeScalarView(text.dropFirst(start.count).dropLast(end.count)))
    }
}

extension ConnectionSpec {
    /// nil when no secret of this kind may be stored for the connection, or looked up.
    func credentialReference(for request: CredentialRequest) -> CredentialReference? {
        switch request.kind {
        case .password: passwordReference
        case .keyPassphrase: request.keyPath.flatMap(passphraseReference)
        case .s3SecretKey: `protocol` == .s3 ? accountReference : nil
        case .oneTimeCode, .s3SessionToken, .archivePassword: nil
        }
    }

    /// nil when the password may not be stored, and for an anonymous login, which has none.
    var passwordReference: CredentialReference? {
        guard options.ssh?.authentication != .askEachTime, options.ftp?.anonymous != true else { return nil }
        return accountReference
    }

    /// What a password or the secret key of S3 is bound to, whatever the login is now: it may become one with a password
    /// again. For S3 the user is the access key ID (security.md section 9).
    var accountReference: CredentialReference? {
        let endpoint = endpoint
        return CredentialProtocol(rawValue: `protocol`.rawValue).flatMap {
            .connection(id, protocol: $0, host: endpoint.host, port: endpoint.port, user: user)
        }
    }

    /// `keyPath`: as ssh names it in its prompt, without `~`. nil when the passphrase may not be stored.
    func passphraseReference(keyPath: String) -> CredentialReference? {
        options.ssh?.authentication == .askEachTime ? nil : .keyPassphrase(path: keyPath)
    }

    /// The name of the item in the Keychain: that of the connection, or of the key file.
    func credentialName(for request: CredentialRequest) -> String { credentialName(keyPath: request.keyPath) }

    func credentialName(keyPath: String?) -> String {
        keyPath.map { ($0 as NSString).lastPathComponent } ?? name
    }
}
