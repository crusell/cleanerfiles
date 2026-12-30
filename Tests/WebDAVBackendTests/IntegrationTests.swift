import Diagnostics
import Foundation
import HTTPTransport
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

#if canImport(Darwin)
    import Security
#endif

/// Against `httpd`, which has a listener for each way to log in.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct Integration_WebDAV_Auth {
    /// Everybody may read `/public/`, and nobody may write there.
    @Test(.requires(.davApache)) func nobodyIsAskedInAPublicFolder() async throws {
        let prompts = Recorder<CredentialRequest>()
        let files = try await connect(.davApache, "public/", prompts: prompts)
        #expect(try await files.entries(.root).map(\.name.display) == ["hello.txt"])
        files.disconnect()
        #expect(prompts.values.isEmpty)
    }

    @Test(.requires(.davApache)) func basicOverHTTP() async throws { try await logIn(.davApache) }
    @Test(.requires(.davApache)) func aWrongPasswordOverHTTP() async throws { try await beRefused(.davApache) }

    // The certificate is of the test servers' own authority, and only macOS has the hook that accepts it.
    #if canImport(Darwin)
        @Test(.requires(.davApacheTLS)) func basicOverHTTPS() async throws { try await logIn(.davApacheTLS) }
        @Test(.requires(.davApacheTLS)) func aWrongPasswordOverHTTPS() async throws {
            try await beRefused(.davApacheTLS)
        }
    #endif
}

// The challenge hook is not called for Digest on Linux (testing.md section 20, S8).
#if canImport(Darwin)
    @Suite(.serialized, .timeLimit(.minutes(2)))
    struct Integration_WebDAV_DigestAuth {
        @Test(.requires(.davApacheDigest), arguments: [WebDAVConfiguration.Authentication.automatic, .digest])
        func digest(authentication: WebDAVConfiguration.Authentication) async throws {
            try await logIn(.davApacheDigest, authentication)
        }

        @Test(.requires(.davApacheDigest)) func aWrongPassword() async throws { try await beRefused(.davApacheDigest) }

        @Test(.requires(.davApacheDigest)) func digestIsNotAnsweredWithBasic() async throws {
            let prompts = Recorder<CredentialRequest>()
            await #expect(throws: VFSError.authenticationFailed(reason: "HTTP 401")) {
                _ = try await connect(.davApacheDigest, authentication: .basic, prompts: prompts)
            }
            #expect(prompts.values.isEmpty)
        }
    }
#endif

/// Each operation on each server, in a folder of its own.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct Integration_WebDAV_Operations {
    @Test(.requires(.davApache)) func apache() async throws { try await operations(.davApache) }
    @Test(.requires(.davNginx)) func nginx() async throws { try await operations(.davNginx) }
    @Test(.requires(.davHacdias)) func hacdias() async throws { try await operations(.davHacdias) }
    @Test(.requires(.davSFTPGo)) func sftpgo() async throws { try await operations(.davSFTPGo) }
    @Test(.requires(.davNextcloud)) func nextcloud() async throws { try await operations(.davNextcloud) }

    private func operations(_ server: TestServer) async throws {
        let files = try await connect(server)
        defer { files.disconnect() }
        let folder = path("operations-\(UUID().uuidString)")
        try await files.createDirectory(folder)
        try await withCleanup {
            try await operations(files, in: folder)
        } cleanup: {
            try? await files.removeTree(folder)
        }
    }

    private func operations(_ files: WebDAVFileSystem, in folder: VFSPath) async throws {
        #expect(try await files.entries(folder) == [])
        let size = 3 << 20
        let content = SeededContent(seed: 3).bytes(at: 0, count: size)
        let file = try folder.appending("a +%é&'\u{1F600}")
        for (name, options) in [
            (file, WriteOptions(mode: .create, expectedSize: UInt64(size))),
            (try folder.appending("unknown size"), WriteOptions(mode: .create)),
        ] {
            try await files.writeFile(name, content, options: options)
            #expect(try await files.readAll(name) == content)
        }
        await #expect(throws: VFSError.alreadyExists(file)) { try await files.writeFile(file, Data()) }
        for offset in [1, size - 1, size] {
            let source = try await files.openRead(file, offset: UInt64(offset))
            var rest = Data()
            while let part = try await source.read(upTo: 1 << 20) { rest += part }
            await source.close()
            #expect(rest == content.dropFirst(offset), "offset \(offset)")
        }
        let entry = try await files.stat(file, followSymlinks: true)
        #expect(entry.size == UInt64(size))
        #expect(try await files.entries(folder).first { $0.name == file.components.last } == entry)
        await #expect(throws: VFSError.notADirectory(file)) { try await files.entries(file) }

        let copy = try folder.appending("copy")
        try await files.copyWithinFileSystem(file, to: copy, progress: nil)
        await #expect(throws: VFSError.alreadyExists(copy)) {
            try await files.copyWithinFileSystem(file, to: copy, progress: nil)
        }
        try await files.writeFile(copy, Data("new".utf8), options: WriteOptions(mode: .truncate, expectedSize: 3))
        await #expect(throws: VFSError.alreadyExists(file)) {
            try await files.rename(copy, to: file, overwrite: false)
        }
        try await files.rename(copy, to: file, overwrite: true)
        #expect(try await files.readAll(file) == Data("new".utf8))
        await #expect(throws: VFSError.notFound(copy)) { try await files.stat(copy, followSymlinks: true) }

        let inner = try folder.appending("inner é")
        try await files.createDirectory(inner)
        await #expect(throws: VFSError.alreadyExists(inner)) { try await files.createDirectory(inner) }
        await #expect(throws: VFSError.isADirectory(inner)) { try await files.readAll(inner) }
        await #expect(throws: VFSError.isADirectory(inner)) { try await files.writeFile(inner, Data()) }
        await #expect(throws: VFSError.isADirectory(inner)) {
            try await files.rename(file, to: inner, overwrite: true)
        }
        let empty = try inner.appending("empty")
        try await files.writeFile(empty, Data(), options: WriteOptions(mode: .create, expectedSize: 0))
        #expect(try await files.readAll(empty) == Data())
        await #expect(throws: VFSError.directoryNotEmpty(inner)) { try await files.remove(inner) }
        let moved = try folder.appending("moved")
        try await files.rename(inner, to: moved, overwrite: false)
        #expect(try await files.entries(moved).map(\.name.display) == ["empty"])

        // What an aborted upload leaves would stop the next one.
        let half = try folder.appending("half")
        let sink = try await files.openWrite(half, options: WriteOptions(mode: .create, expectedSize: UInt64(size)))
        try await sink.write(content.prefix(size / 2))
        await sink.abort()
        try await files.writeFile(half, content, options: WriteOptions(mode: .create, expectedSize: UInt64(size)))
        #expect(try await files.readAll(half) == content)

        try await files.remove(moved.appending("empty"))
        try await files.remove(moved)
        await #expect(throws: VFSError.notFound(moved)) { try await files.remove(moved) }
    }
}

/// What only Nextcloud does.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct Integration_WebDAV_Nextcloud {
    private static let size = 80 << 20
    private static let date = Timestamp(seconds: 1_500_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
    private static let large = WriteOptions(mode: .create, expectedSize: UInt64(size), modified: date)

    @Test(.requires(.davNextcloud)) func aLargeFileWithItsDate() async throws {
        let app = try await askAdministrator("GET", "core/getapppassword")
        let password = try #require(app["apppassword"] as? String)
        let files = try await connect(.davNextcloud, password: password)
        defer { files.disconnect() }
        #expect(files.profile == .nextcloud)
        let folder = path("nextcloud-\(UUID().uuidString)")
        try await files.createDirectory(folder)
        try await withCleanup {
            let content = SeededContent(seed: 7).bytes(at: 0, count: Self.size)
            // As the engine does it: under another name first. One that ends in ".part" is refused.
            let part = try folder.appending(".é.cfmpart")
            try await files.writeFile(part, content, options: Self.large)
            let file = try folder.appending("é")
            try await files.rename(part, to: file, overwrite: false)
            #expect(try await files.readAll(file) == content)
            #expect(try await files.stat(file, followSymlinks: true).modified == Self.date)

            await #expect(throws: VFSError.alreadyExists(file)) {
                try await files.writeFile(file, content, options: Self.large)
            }
            let changed = SeededContent(seed: 8).bytes(at: 0, count: Self.size)
            var options = Self.large
            options.mode = .truncate
            try await files.writeFile(file, changed, options: options)
            #expect(try await files.readAll(file) == changed)

            let small = try folder.appending("small")
            try await files.writeFile(small, Data("x".utf8), options: WriteOptions(mode: .create, modified: Self.date))
            #expect(try await files.stat(small, followSymlinks: true).modified == Self.date)

            let aborted = named("cleaner-files-aborted", files)
            let sink = try await aborted.openWrite(folder.appending("aborted"), options: Self.large)
            try await sink.write(content.prefix(Self.size / 2))
            await sink.abort()
            #expect(try await files.entries(folder).count == 2)
            try await expectNoFolder(named: "cleaner-files-aborted", files)
        } cleanup: {
            try? await files.removeTree(folder)
        }
    }

    @Test(.requires(.davNextcloud)) func aFullQuotaIsNoFullDisk() async throws {
        let user = "quota-\(UUID().uuidString.lowercased())"
        let password = UUID().uuidString
        try await askAdministrator("POST", "cloud/users", ["userid": user, "password": password, "quota": "1 MB"])
        try await withCleanup {
            let files = named("large", try await connect(.davNextcloud, user: user, password: password))
            defer { files.disconnect() }
            for size in [2 << 20, Self.size] {
                await #expect(throws: VFSError.quotaExceeded, "\(size)") {
                    try await files.writeFile(
                        path("large"), Data(count: size),
                        options: WriteOptions(mode: .create, expectedSize: UInt64(size)))
                }
            }
            #expect(try await files.entries(.root).contains { $0.name.display == "large" } == false)
            try await expectNoFolder(named: "large", files)
        } cleanup: {
            try await askAdministrator("DELETE", "cloud/users/\(user)")
        }
    }

    /// The same with a known name for the folder of an upload.
    private func named(_ name: String, _ files: WebDAVFileSystem) -> WebDAVFileSystem {
        WebDAVFileSystem(
            id: files.id, client: files.client, profile: files.profile, hasFreeSpace: true, uploadName: { name })
    }

    private func expectNoFolder(named name: String, _ files: WebDAVFileSystem) async throws {
        let folder = try #require(try CloudPaths(files.client.address.full(.root))?.uploads).appending(name)
        await #expect(throws: WebDAVRefusal(status: 404)) {
            try await files.client.at(folder).properties(["resourcetype"], of: .root, isFolder: true)
        }
    }

    /// Returns the data of the answer. The user of the test servers is the administrator.
    @discardableResult
    private func askAdministrator(
        _ method: String, _ path: String, _ values: [String: String] = [:]
    ) async throws -> [String: Any] {
        let address = try #require(TestEndpoints.current.value(for: TestServer.davNextcloud.key))
        let login = Data("\(try #require(TestEndpoints.user)):\(try #require(TestEndpoints.password))".utf8)
        let transport = HTTPTransport()
        defer { transport.invalidate() }
        let answer = try await transport.send(
            HTTPRequest(
                method, try #require(URL(string: "http://\(address)/ocs/v2.php/\(path)?format=json")),
                headers: [
                    "Authorization": "Basic " + login.base64EncodedString(), "OCS-APIRequest": "true",
                    "Content-Type": "application/json",
                ], body: values.isEmpty ? nil : .data(try JSONEncoder().encode(values))))
        var data = Data()
        while let part = try await answer.body.read(upTo: 1 << 16) { data += part }
        try #require(answer.status == 200, "\(path): \(answer.status)")
        let document = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]
        return document?["ocs"]?["data"] as? [String: Any] ?? [:]
    }
}

// MARK: - Helpers

func connect(
    _ server: TestServer, _ folder: String = "", id: FileSystemID = .local,
    authentication: WebDAVConfiguration.Authentication = .automatic,
    user: String? = nil, password: String? = nil, limits: WebDAVTimeLimits = WebDAVTimeLimits(),
    prompts: Recorder<CredentialRequest> = Recorder()
) async throws -> WebDAVFileSystem {
    let address = try #require(TestEndpoints.current.value(for: server.key))
    let user = try user ?? #require(TestEndpoints.user)
    let scheme = server.key == TestServer.davApacheTLS.key || server.key.hasPrefix("CFM_TEST_TLS_") ? "https" : "http"
    let root = server.key == TestServer.davNextcloud.key ? "remote.php/dav/files/\(user)/" : ""
    var configuration = WebDAVConfiguration(
        url: try #require(URL(string: "\(scheme)://\(address)/\(root)\(folder)")), user: user)
    configuration.authentication = authentication
    let password = try password ?? #require(TestEndpoints.password)
    var checkServer: HTTPTransport.ServerTrustHook?
    #if canImport(Darwin)
        if scheme == "https" { checkServer = try testAuthority() }
    #endif
    return try await WebDAVFileSystem.connect(configuration, id: id, limits: limits, checkServer: checkServer) {
        request in
        prompts.append(request)
        return secret(password)
    }
}

#if canImport(Darwin)
    /// Trusts what the authority of the test servers has signed, and nothing else.
    private func testAuthority() throws -> HTTPTransport.ServerTrustHook {
        let folder = try #require(TestEndpoints.current.value(for: "CFM_TEST_PKI_DIR"))
        let text = try String(contentsOf: URL(filePath: folder).appending(path: "ca.pem"), encoding: .utf8)
        let lines = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }
        let authority = try #require(Data(base64Encoded: lines.joined()))
        return { identity in
            let chain = identity.certificates.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            let anchor = SecCertificateCreateWithData(nil, authority as CFData)
            var trust: SecTrust?
            SecTrustCreateWithCertificates(
                chain as CFArray, SecPolicyCreateSSL(true, identity.host as CFString), &trust)
            guard let trust, let anchor, SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
                SecTrustEvaluateWithError(trust, nil)
            else { throw VFSError.certificateRejected(reason: "not of the test servers") }
        }
    }
#endif

/// Reads and writes, and is asked for the password once.
private func logIn(
    _ server: TestServer, _ authentication: WebDAVConfiguration.Authentication = .automatic
) async throws {
    let prompts = Recorder<CredentialRequest>()
    let files = try await connect(server, authentication: authentication, prompts: prompts)
    defer { files.disconnect() }
    let file = path("login-\(UUID().uuidString)")
    let content = SeededContent(seed: 5).bytes(at: 0, count: 2 << 20)
    try await files.writeFile(
        file, content, options: WriteOptions(mode: .create, expectedSize: UInt64(content.count)))
    #expect(try await files.readAll(file) == content)
    try await files.remove(file)
    #expect(prompts.values.count == 1)
}

private func beRefused(_ server: TestServer) async throws {
    let prompts = Recorder<CredentialRequest>()
    await #expect(throws: VFSError.authenticationFailed(reason: "HTTP 401")) {
        _ = try await connect(server, password: "wrong", prompts: prompts)
    }
    #expect(prompts.values.count == 1)
}
