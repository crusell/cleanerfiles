import Foundation
import Testing

@testable import TestSupport

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_TestEndpoints {
    private let key = TestServer.sshMain.key
    private let missing = URL(filePath: "/nonexistent/.env.generated")

    private func withEnvFile(_ text: String, _ body: (URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "env-\(UUID().uuidString)")
        try Data(text.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url)
    }

    @Test func environmentComesBeforeTheFile() async throws {
        try await withEnvFile("# comment\n\(key)=file:22\nOTHER=a=b\n") { file in
            let both = TestEndpoints(environment: [key: "env:22"], envFile: file)
            #expect(both.value(for: key) == "env:22")
            let fileOnly = TestEndpoints(environment: [:], envFile: file)
            #expect(fileOnly.value(for: key) == "file:22")
            #expect(fileOnly.value(for: "OTHER") == "a=b")
            #expect(fileOnly.value(for: "ABSENT") == nil)
        }
    }

    @Test func anEmptyValueMeansNoServer() async throws {
        try await withEnvFile("\(key)=file:22\nEMPTY=\n") { file in
            let endpoints = TestEndpoints(environment: [key: ""], envFile: file)
            #expect(endpoints.value(for: key) == nil)
            #expect(endpoints.value(for: "EMPTY") == nil)
        }
    }

    @Test func missingFileMeansNoValues() {
        #expect(TestEndpoints(environment: [:], envFile: missing).value(for: key) == nil)
    }

    @Test func currentFileIsLocatedFromThePackageRoot() {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #expect(TestEndpoints.current.envFile.path == root.path + "/Tests/Servers/.env.generated")
    }

    @Test func theKeysAreThoseThatTheScriptWrites() throws {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appending(path: "scripts/test-servers"), encoding: .utf8)
        let servers: [TestServer] = [
            .sshMain, .sshBastion, .sshBastionNoForward, .sshTOTP, .sshSwap, .sshNoSFTP, .sshDropbear, .ftpMain,
            .ftpSelfSigned, .ftpWrongHost, .ftpExpired,
            .s3Main, .s3Second, .davApache, .davApacheDigest, .davApacheTLS, .davNginx, .davHacdias, .davSFTPGo,
            .davNextcloud, .tlsSelfSigned, .tlsWrongHost, .tlsExpired, .tls12Only, .tls13Only,
        ]
        for server in servers {
            // A key ends its row: a new line follows, or the quote that closes the list.
            let row = ["\n", "'", "\""].contains { script.contains(" \(server.key)\($0)") }
            #expect(row, "\(server.name)")
        }
        #expect(TestEndpoints.s3AccessKey == TestEndpoints.current.value(for: "CFM_TEST_S3_ACCESS_KEY"))
        #expect(TestEndpoints.s3SecretKey == TestEndpoints.current.value(for: "CFM_TEST_S3_SECRET_KEY"))
        #expect(TestEndpoints.sshSwap == TestEndpoints.current.value(for: "CFM_TEST_SSH_SWAP"))
        #expect(TestEndpoints.user == TestEndpoints.current.value(for: "CFM_TEST_USER"))
        #expect(TestEndpoints.password == TestEndpoints.current.value(for: "CFM_TEST_PASSWORD"))
        #expect(TestEndpoints.keyDirectory == TestEndpoints.current.value(for: "CFM_TEST_KEY_DIR"))
        for key in [
            "CFM_TEST_USER", "CFM_TEST_PASSWORD", "CFM_TEST_KEY_DIR", "CFM_TEST_S3_ACCESS_KEY",
            "CFM_TEST_S3_SECRET_KEY",
        ] {
            #expect(script.contains("echo \"\(key)="), "\(key)")
        }
    }

    @Test func requiresIsMetWhenTheKeyHasAValue() async throws {
        let endpoints = TestEndpoints(environment: [key: "127.0.0.1:2201"], envFile: missing)
        let trait: ConditionTrait = .requires(.sshMain, endpoints: endpoints)
        #expect(try await trait.evaluate())
    }

    @Test func requiresSkipsWithTheReason() async throws {
        let endpoints = TestEndpoints(environment: [:], envFile: missing)
        let trait: ConditionTrait = .requires(.sshMain, endpoints: endpoints)
        #expect(try await trait.evaluate() == false)
        #expect(trait.comments.map(\.rawValue) == ["server sshMain not running"])
    }

    @Test func requiresThrowsWhenServersAreRequired() async {
        let endpoints = TestEndpoints(environment: ["CFM_TEST_REQUIRE_SERVERS": "1"], envFile: missing)
        let trait: ConditionTrait = .requires(.sshMain, endpoints: endpoints)
        await #expect(throws: (any Error).self) { try await trait.evaluate() }
    }
}
