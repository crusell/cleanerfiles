import Diagnostics
import VFS

/// One pooled session with its file system, the only door of this module for `EngineService`.
package struct FTPConnection: Sendable {
    package let fileSystem: any FileSystem
    let session: FTPSession

    /// Logs in with the options of `spec`, whose case must be `.ftp`; else nameInvalid("options"). Throws only
    /// `VFSError`. `reusesTLSSession` false is for tests.
    package static func open(
        _ spec: ConnectionSpec, verifyCertificate: CertificateVerifier?,
        needCredential: @escaping @Sendable (CredentialRequest) async throws -> Secret,
        limits: FTPTimeLimits = FTPTimeLimits(), clock: any Clock<Duration> = SuspendingClock(),
        reusesTLSSession: Bool = true
    ) async throws -> FTPConnection {
        guard let options = spec.options.ftp else { throw VFSError.nameInvalid(ConnectionField.options.rawValue) }
        let session = try await FTPSession.connect(
            to: spec, anonymously: options.anonymous, mode: options.mode,
            keepsAliveDuringTransfers: options.keepAliveDuringTransfers, asksForUTF8: options.encoding == .utf8,
            verifyCertificate: verifyCertificate, needCredential: needCredential, limits: limits, clock: clock,
            reusesTLSSession: reusesTLSSession)
        return FTPConnection(
            fileSystem: FTPFileSystem(id: .connection(spec.id), session: session, options: options),
            session: session)
    }

    /// The control connection has ended, and the next command would fail.
    package var isLost: Bool {
        get async { await session.isLost }
    }

    /// Forgets the password and closes the control connection.
    package func disconnect() async { await session.disconnect() }

    /// Test hook.
    package var holdsPassword: Bool {
        get async { await session.holdsPassword }
    }

    /// Test hook: how many commands wait for their turn on this control connection.
    package var waitingCommands: Int {
        get async { await session.waitingCommands }
    }

    /// Test hook: how many keep-alive NOOPs the server has answered on this control connection.
    package var answeredKeepAlives: Int {
        get async { await session.answeredKeepAlives }
    }
}
