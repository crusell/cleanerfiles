import VFS

/// For which saved connections the user has accepted that the password travels unencrypted (security.md section 7.4),
/// for whoever owns the library that the app has open.
public protocol UnencryptedAcknowledgementStore: Sendable {
    /// Only if the saved connection still has the protocol, host and port of `spec`.
    func hasAcknowledgedUnencrypted(_ spec: ConnectionSpec) async -> Bool
    /// Does nothing if the saved connection has another protocol, host or port than `spec`, for which the user accepted
    /// it.
    func acknowledgeUnencrypted(acceptedFor spec: ConnectionSpec) async throws
}
