import Foundation
import TestSupport
import Testing
import VFS

/// The rules of `expectTheRulesOfTheFTPPool` with vsftpd. `Unit_Engine_FTPPool` has the same with a server in this
/// process, and everything else.
@Suite(
    .serialized, .tags(.ftp), .requires(.ftpMain), .timeLimit(.minutes(3)), .serverEvidence("vsftpd-tls12"))
struct Integration_FTP_Pool {
    @Test func oneQuestionKeepAliveAndNoPasswordAtTheEnd() async throws {
        let address = try #require(TestEndpoints.ftpMain).split(separator: ":")
        let port = try #require(UInt16(address[1]))
        let user = try #require(TestEndpoints.user)
        var spec = ConnectionSpec(protocol: .ftp, host: String(address[0]))
        spec.port = port
        spec.user = user
        spec.maxTransferSessions = 3
        let endpoint = FTPPoolEndpoint(spec: spec, password: try #require(TestEndpoints.password))
        #expect(try await expectTheRulesOfTheFTPPool(endpoint) == [1, 1, 1, 1])
    }
}
