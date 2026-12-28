import Foundation
import VFS

/// The kinds of question in the table of security.md section 5.7.
public enum PromptClass: Sendable, Equatable {
    case password
    /// With the path of the key, which names the stored passphrase.
    case keyPassphrase(path: String)
    case hostKey(HostKeyQuestion)
    /// A question about a host key that is always answered with `no`: the short one that follows a wrong fingerprint,
    /// and one without a readable key type and fingerprint.
    case refusedHostKey
    /// The PIN of a security key.
    case securityKeyPIN
    /// Text that the server chose, in a keyboard-interactive login.
    case oneTimeCode
    /// Needs no answer.
    case notice
    case unknown

    public var mayAnswerFromKeychain: Bool {
        switch self {
        case .password, .keyPassphrase: true
        case .hostKey, .refusedHostKey, .securityKeyPIN, .oneTimeCode, .notice, .unknown: false
        }
    }
}

public struct HostKeyQuestion: Sendable, Equatable {
    /// As `ssh` names it, with the address in brackets. It can be a jump host.
    public let host: String
    public let keyType: String
    /// `SHA256:` and 43 characters.
    public let fingerprint: String
}

/// Classifies the prompts of one connection attempt, in the order in which `ssh` asks them. A form counts only when the
/// whole prompt equals it, byte for byte. In doubt a prompt is unknown.
public struct PromptClassifier: Sendable {
    private let target: SSHResolvedHost
    private let authentication: SSHAuthentication
    private let targetIsUnambiguous: Bool
    private var hasAskedForSecret = false

    /// `jumpHosts` has a value for every name in `SSHResolvedHost.jumpHosts`, of the target and of the jump hosts
    /// themselves. If one is missing, no prompt counts as the target's password.
    public init(
        target: SSHResolvedHost, jumpHosts: [String: SSHResolvedHost] = [:], authentication: SSHAuthentication
    ) {
        self.target = target
        self.authentication = authentication
        let hosts = [target] + jumpHosts.values
        targetIsUnambiguous =
            hosts.allSatisfy { host in
                !host.hasUnknownProxy && host.jumpHosts.allSatisfy { jumpHosts[$0] != nil }
            }
            && !jumpHosts.values.contains { $0.user == target.user && $0.name == target.name }
    }

    public mutating func classify(_ prompt: AskpassPrompt) -> PromptClass {
        if prompt.hint == Data("none".utf8) { return .notice }
        // `ssh` sets no hint for any other form.
        let result = prompt.hint == nil ? classify(prompt.text) : .unknown
        switch result {
        case .hostKey, .refusedHostKey: break
        default: hasAskedForSecret = true
        }
        return result
    }

    private func classify(_ text: Data) -> PromptClass {
        func isExactly(_ form: String) -> Bool { text.elementsEqual(form.utf8) }

        if isExactly("Please type 'yes', 'no' or the fingerprint: ") { return .refusedHostKey }
        if text.starts(with: "The authenticity of host '".utf8) {
            return HostKeyQuestion(text).map { .hostKey($0) } ?? .refusedHostKey
        }
        // A key's secret goes to `ssh` on this Mac and to no host, so these come before the check of the jump hosts. Keys
        // that only a jump host uses do not count.
        for path in target.keyPaths {
            if isExactly("Enter passphrase for key '\(path)': ") { return .keyPassphrase(path: path) }
            if let type = text.between("Enter PIN for ", " key \(path): "), type[...].isWord(allowing: "-") {
                return .securityKeyPIN
            }
        }

        guard targetIsUnambiguous else { return .unknown }
        let account = "\(target.user)@\(target.name)"
        if isExactly("\(account)'s password: ") { return .password }
        // `ssh` puts the account in front of every text that a server chooses.
        guard let question = text.between("(\(account)) ", "") else { return .unknown }
        // The server of macOS asks without the space.
        if ["Password: ", "Password:"].contains(question), authentication == .password, !hasAskedForSecret {
            return .password
        }
        // A server that asks for a password in its own words is not asking for a code.
        let words = question.lowercased()
        return words.contains("password") || words.contains("passphrase") ? .unknown : .oneTimeCode
    }
}

extension HostKeyQuestion {
    fileprivate init?(_ text: Data) {
        let lines = text.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        guard let first = lines.first, let last = lines.last,
            last.elementsEqual("Are you sure you want to continue connecting (yes/no/[fingerprint])? ".utf8),
            let host = first.between("The authenticity of host '", "' can't be established.")
                // This form goes on in the next line: "but keys of different type are already known for this host."
                ?? first.between("The authenticity of host '", "' can't be established")
        else { return nil }
        let keys = lines.compactMap { line -> (type: String, fingerprint: String)? in
            guard let key = line.between("", "")?.split(separator: " key fingerprint is: ", maxSplits: 1),
                key.count == 2, key[0].isWord(allowing: "-"),
                key[1].utf8.starts(with: "SHA256:".utf8), key[1].utf8.count == 50,
                key[1].dropFirst(7).isWord(allowing: "+/")
            else { return nil }
            return (String(key[0]), String(key[1]))
        }
        guard keys.count == 1 else { return nil }
        self.init(host: host, keyType: keys[0].type, fingerprint: keys[0].fingerprint)
    }
}

extension Data {
    /// The text between a prefix and a suffix, or nil when one is missing or the rest is not UTF-8.
    fileprivate func between(_ prefix: String, _ suffix: String) -> String? {
        guard count >= prefix.utf8.count + suffix.utf8.count, starts(with: prefix.utf8),
            self.suffix(suffix.utf8.count).elementsEqual(suffix.utf8)
        else { return nil }
        return String(bytes: dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count), encoding: .utf8)
    }
}
