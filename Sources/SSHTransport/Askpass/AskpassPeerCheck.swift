import Foundation

#if os(macOS)
    import Security
#endif

/// Decides whether the process at the other end of the askpass socket may ask (security.md section 5.6). The token
/// alone is not enough, because every process of the user can read it in the environment of `ssh`.
public struct AskpassPeerCheck: Sendable {
    let accepts: @Sendable (_ descriptor: Int32) -> Bool

    private init(accepts: @escaping @Sendable (Int32) -> Bool) { self.accepts = accepts }

    /// Only for Linux, for tests, and for an engine that is built for a bundle signed ad hoc and passes it explicitly
    /// (security.md section 13.1). The server's check of the process group applies all the same.
    package static let none = AskpassPeerCheck(accepts: { _ in true })

    #if os(macOS)
        /// Accepts only the `cfm-askpass` of the team that signed this process. Without a team it accepts nothing.
        public static let sameTeam = AskpassPeerCheck(team: ownTeam())

        package init(team: String?) {
            let requirement = team.flatMap(Self.requirement)
            accepts = { descriptor in
                guard let requirement, let code = Self.peer(of: descriptor) else { return false }
                return SecCodeCheckValidity(code, [], requirement.value) == errSecSuccess
            }
        }

        // @unchecked: a requirement never changes.
        struct Requirement: @unchecked Sendable { let value: SecRequirement }

        static func requirement(team: String) -> Requirement? {
            let text = """
                anchor apple generic and identifier "org.crusell.cleanerfiles.askpass" \
                and certificate leaf[subject.OU] = "\(team)"
                """
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
                return nil
            }
            return requirement.map(Requirement.init)
        }

        /// By the audit token: a process identifier could belong to another program by the time it is looked up.
        private static func peer(of descriptor: Int32) -> SecCode? {
            var token = audit_token_t()
            var size = socklen_t(MemoryLayout<audit_token_t>.size)
            guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 else { return nil }
            let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
            var code: SecCode?
            return SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess ? code : nil
        }

        private static func ownTeam() -> String? {
            var code: SecCode?
            var staticCode: SecStaticCode?
            var information: CFDictionary?
            guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
                SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
                SecCodeCopySigningInformation(
                    staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
            else { return nil }
            return (information as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
        }
    #endif
}
