import Diagnostics
import Foundation
import HTTPTransport
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// Against `seaweedfs`, and against `garage` in the nightly profile. Each test has a folder of its own in the bucket.
/// The configured region is wrong for Garage, so every test there also corrects it.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct Integration_S3_Basics {
    private enum Addressing { case pathStyle, virtualHosted }

    @Test(.requires(.s3Main)) func filesOnSeaweedFS() async throws { try await files(.s3Main, .pathStyle) }
    @Test(.requires(.s3Main)) func manyFilesOnSeaweedFS() async throws { try await manyFiles(.s3Main, .pathStyle) }
    @Test(.requires(.s3Second)) func filesOnGarage() async throws { try await files(.s3Second, .pathStyle) }
    @Test(.requires(.s3Second)) func manyFilesOnGarage() async throws { try await manyFiles(.s3Second, .pathStyle) }

    @Test(.requires(.s3Main), .bucketNameResolves) func filesOnVirtualHostedSeaweedFS() async throws {
        try await files(.s3Main, .virtualHosted)
    }

    @Test(.requires(.s3Main), .bucketNameResolves) func manyFilesOnVirtualHostedSeaweedFS() async throws {
        try await manyFiles(.s3Main, .virtualHosted)
    }

    @Test(.requires(.s3Second), .bucketNameResolves) func filesOnVirtualHostedGarage() async throws {
        try await files(.s3Second, .virtualHosted)
    }

    @Test(.requires(.s3Second), .bucketNameResolves) func manyFilesOnVirtualHostedGarage() async throws {
        try await manyFiles(.s3Second, .virtualHosted)
    }

    @Test(.requires(.s3Main)) func storedBytesOnSeaweedFS() async throws { try await codedObject(.s3Main) }
    @Test(.requires(.s3Second)) func storedBytesOnGarage() async throws { try await codedObject(.s3Second) }

    @Test(.requires(.s3Main)) func aWrongKeyIsRefused() async throws {
        await #expect(throws: VFSError.authenticationFailed(reason: "SignatureDoesNotMatch")) {
            _ = try await connect(.s3Main, .pathStyle, secret: "wrong")
        }
    }

    // MARK: - The tests

    /// Upload, ranged download, copy, rename, folders and names.
    private func files(_ server: TestServer, _ addressing: Addressing) async throws {
        try await withFolder(server, addressing) { files, folder in
            let size = 3 << 20
            let content = SeededContent(seed: 3).bytes(at: 0, count: size)
            let file = try folder.appending("a +%é?&'\"\\\u{1F600}")
            try await files.writeFile(file, content)
            #expect(try await files.readAll(file) == content)
            await #expect(throws: VFSError.alreadyExists(file)) { try await files.writeFile(file, Data()) }

            for offset in [1, size / 2, size - 1, size] {
                let source = try await files.openRead(file, offset: UInt64(offset))
                var rest = Data()
                while let part = try await source.read(upTo: 1 << 20) { rest += part }
                await source.close()
                #expect(rest == content.dropFirst(offset), "offset \(offset)")
            }

            let entry = try await files.stat(file, followSymlinks: true)
            #expect(entry.size == UInt64(size))
            let listed = try await files.entries(folder).first { $0.name == file.components.last }
            #expect(listed == entry)

            let copy = try folder.appending("copy")
            try await files.copyWithinFileSystem(file, to: copy, progress: nil)
            #expect(try await files.readAll(copy) == content)
            let renamed = try folder.appending("renamed")
            try await files.rename(copy, to: renamed, overwrite: false)
            await #expect(throws: VFSError.notFound(copy)) { try await files.stat(copy, followSymlinks: true) }
            #expect(try await files.readAll(renamed) == content)

            let inner = try folder.appending("inner")
            try await files.createDirectory(inner)
            #expect(try await files.stat(inner, followSymlinks: true).kind == .directory)
            #expect(try await files.entries(inner) == [])
            let empty = try inner.appending("empty")
            try await files.writeFile(empty, Data())
            #expect(try await files.readAll(empty) == Data())
            await #expect(throws: VFSError.directoryNotEmpty(inner)) { try await files.remove(inner) }
            await #expect(throws: VFSError.unsupported(operation: "rename folder")) {
                try await files.rename(inner, to: try folder.appending("other"), overwrite: false)
            }
            await #expect(throws: VFSError.alreadyExists(inner)) { try await files.createDirectory(inner) }
            await #expect(throws: VFSError.isADirectory(inner)) { try await files.writeFile(inner, Data()) }
            await #expect(throws: VFSError.alreadyExists(inner)) {
                try await files.rename(renamed, to: inner, overwrite: false)
            }
            try await files.remove(empty)
            try await files.remove(inner)
        }
    }

    /// More than one page and more than one DeleteObjects.
    private func manyFiles(_ server: TestServer, _ addressing: Addressing) async throws {
        try await withFolder(server, addressing) { files, folder in
            let paths = try (0..<1500).map { try folder.appending("file-\($0)") }
            try await withThrowingTaskGroup { group in
                for worker in 0..<8 {
                    group.addTask {
                        for index in stride(from: worker, to: paths.count, by: 8) {
                            try await files.writeFile(paths[index], Data([1]), options: WriteOptions(mode: .truncate))
                        }
                    }
                }
                try await group.waitForAll()
            }
            var batches: [Int] = []
            var names: Set<FileName> = []
            for try await batch in files.list(folder) {
                batches.append(batch.count)
                names.formUnion(batch.map(\.name))
            }
            #expect(batches.count > 1)
            #expect(batches.reduce(0, +) == paths.count)
            #expect(names == Set(paths.compactMap(\.components.last)))

            let missing = try folder.appending("missing")
            #expect(try await files.removeMany(paths + [missing]) == [:])
            #expect(try await files.entries(folder) == [])
        }
    }

    /// An object stored with a content coding is read as it is stored, or not at all (protocols.md section 7.3).
    private func codedObject(_ server: TestServer) async throws {
        try await withFolder(server, .pathStyle) { files, folder in
            // "hello hello hello hello" by gzip.
            let stored = try #require(Data(base64Encoded: "H4sIAAAAAAAC/8tIzcnJV8hAJwHjUT2NFwAAAA=="))
            let file = try folder.appending("coded")
            var request = S3Request(method: "PUT", bucket: file.components[0].raw)
            request.key = Data(file.components.dropFirst().map(\.raw).joined(separator: Data("/".utf8)))
            request.headers = [("Content-Encoding", "gzip"), ("Content-Type", "text/plain")]
            request.body = stored
            try await files.client.head(request)

            #expect(try await files.readAll(file) == stored)
            for offset in [1, 10, stored.count - 1] {
                let source = try await files.openRead(file, offset: UInt64(offset))
                var rest = Data()
                while let part = try await source.read(upTo: 100) { rest += part }
                #expect(rest == stored.dropFirst(offset), "offset \(offset)")
            }
            #expect(try await files.stat(file, followSymlinks: true).size == UInt64(stored.count))
        }
    }

    // MARK: - Helpers

    private func withFolder(
        _ server: TestServer, _ addressing: Addressing, _ body: (S3FileSystem, VFSPath) async throws -> Void
    ) async throws {
        let files = try await connect(server, addressing)
        defer { files.disconnect() }
        #expect(try await files.entries(.root).map(\.name.display).contains("cfmtest"))
        let folder = path("cfmtest/basics-\(UUID().uuidString)")
        try await files.createDirectory(folder)
        let result: Result<Void, any Error>
        do { result = .success(try await body(files, folder)) } catch { result = .failure(error) }
        try? await files.removeTree(folder)
        try result.get()
    }

    private func connect(
        _ server: TestServer, _ addressing: Addressing, secret: String? = nil
    ) async throws -> S3FileSystem {
        let address = try #require(TestEndpoints.current.value(for: server.key))
        let port = try #require(address.split(separator: ":").last)
        let host = addressing == .pathStyle ? "127.0.0.1" : "s3.localhost"
        var configuration = S3Configuration(
            endpoint: try #require(URL(string: "http://\(host):\(port)")),
            accessKeyID: try #require(TestEndpoints.s3AccessKey))
        configuration.usesPathStyle = addressing == .pathStyle
        let key = try secret ?? #require(TestEndpoints.s3SecretKey)
        return try await S3FileSystem.connect(configuration, id: .connection(UUID())) { _ in
            Secret(bytes: Array(key.utf8))
        }
    }
}

extension Trait where Self == ConditionTrait {
    /// `scripts/test-servers hosts` says what to do where it does not.
    fileprivate static var bucketNameResolves: Self {
        .enabled("cfmtest.s3.localhost does not resolve") {
            var addresses: UnsafeMutablePointer<addrinfo>?
            defer { if let addresses { freeaddrinfo(addresses) } }
            return getaddrinfo("cfmtest.s3.localhost", nil, nil, &addresses) == 0
        }
    }
}
