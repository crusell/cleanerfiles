import NIOSSL
import Synchronization

/// The TLS of one control connection and its data connections. Strict servers refuse a data connection that does not
/// resume the session of its control connection (ADR 0007).
///
/// No certificate is checked on a resumed connection, so a session must never leave the control connection that
/// received it (security.md section 7.1). That is why this type does not expose it and serves one control connection only.
package final class TLSSession: Sendable {
    private let context: NIOSSLContext
    private let serverHostname: String?
    private let hasControlConnection = Atomic(false)
    private let received = Mutex<NIOSSLClientSession?>(nil)

    /// `serverHostname` is the name that the certificate is checked against, on every connection.
    package init(context: NIOSSLContext, serverHostname: String?) {
        self.context = context
        self.serverHostname = serverHostname
    }

    /// The handler for the control connection. The newest session that the server issues on it is kept. A second call
    /// is a fatal error, because data connections could then resume the session of the first control connection.
    package func controlHandler() throws -> NIOSSLClientHandler {
        precondition(!hasControlConnection.exchange(true, ordering: .relaxed), "Make a new TLSSession")
        let handler = try NIOSSLClientHandler(context: context, serverHostname: serverHostname)
        handler.configureSessionResumption(offering: nil) { session in
            self.received.withLock { $0 = session }
        }
        return handler
    }

    /// The handler for a data connection. It offers the control connection's session, if the server has issued one.
    /// Whether the server accepted it is in the handler's `resumedSession` once the handshake has completed; if not,
    /// the certificate is checked as usual.
    package func dataHandler() throws -> NIOSSLClientHandler {
        let handler = try NIOSSLClientHandler(context: context, serverHostname: serverHostname)
        handler.configureSessionResumption(offering: received.withLock { $0 })
        return handler
    }
}
