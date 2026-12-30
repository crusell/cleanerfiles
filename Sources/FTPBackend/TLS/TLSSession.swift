import NIOCore
import NIOSSL
import Synchronization
import VFS

/// The TLS of one control connection and its data connections. Strict servers refuse a data connection that does not
/// resume the session of its control connection (ADR 0007).
///
/// No certificate is checked on a resumed connection, so a session must never leave the control connection that
/// received it (security.md section 7.1). That is why this type does not expose it and serves one control connection
/// only, with a context of its own.
package final class TLSSession: Sendable {
    private let context: NIOSSLContext
    private let serverHostname: String?
    private let offersSession: Bool
    private let hasControlConnection = Atomic(false)
    private let received = Mutex<NIOSSLClientSession?>(nil)
    /// The certificate of the server on the control connection.
    private let controlLeaf = Mutex<NIOSSLCertificate?>(nil)
    private let resumed = Atomic(0)

    /// `serverHostname` is the name that the certificate is checked against, on every connection. The minimum version
    /// of `configuration` is raised to TLS 1.2 (security.md section 4.1). `offersSession` false is the test hook of
    /// testing.md F12: data connections then offer no session.
    package init(configuration: TLSConfiguration, serverHostname: String?, offersSession: Bool = true) throws {
        var configuration = configuration
        if configuration.minimumTLSVersion != .tlsv13 { configuration.minimumTLSVersion = .tlsv12 }
        context = try NIOSSLContext(configuration: configuration)
        self.serverHostname = serverHostname
        self.offersSession = offersSession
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
    /// Call `checkDataConnection` when its handshake has completed.
    package func dataHandler() throws -> NIOSSLClientHandler {
        let handler = try NIOSSLClientHandler(context: context, serverHostname: serverHostname)
        if offersSession { handler.configureSessionResumption(offering: received.withLock { $0 }) }
        return handler
    }

    /// Call on the handler's event loop when the handshake of the control connection has completed.
    package func controlHandshakeCompleted(_ handler: NIOSSLClientHandler) {
        let certificate = handler.peerCertificate
        controlLeaf.withLock { $0 = certificate }
    }

    /// Call on the handler's event loop when a data handshake has completed, before any data is used. A server that
    /// did not resume the session must show the certificate of the control connection (security.md section 7.2).
    package func checkDataConnection(_ handler: NIOSSLClientHandler) throws(VFSError) {
        if handler.resumedSession {
            resumed.add(1, ordering: .relaxed)
            return
        }
        guard let expected = controlLeaf.withLock({ $0 }), handler.peerCertificate == expected else {
            throw VFSError.certificateRejected(reason: "the data connection has another certificate")
        }
    }

    /// Test hook: how many data connections have resumed the session.
    package var resumedConnections: Int { resumed.load(ordering: .relaxed) }
}

extension ChannelHandlerContext {
    /// Closes the socket at once. From the context of the TLS handler the close does not pass through that handler, which
    /// would wait for the server.
    func closeWithoutTLS() {
        let tls = try? pipeline.syncOperations.context(handlerType: NIOSSLClientHandler.self)
        (tls ?? self).close(promise: nil)
    }
}
