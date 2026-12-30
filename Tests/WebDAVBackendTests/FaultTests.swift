import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import WebDAVBackend

/// F04, F05 and F11 of `testing.md` section 8.2: the connection breaks in a transfer, and the queue tries again.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.davApache), .faultReset,
    .serverEvidence("httpd"))
struct Fault_WebDAV_Reset {
    private static let size = 4 << 20
    private static let content = SeededContent(seed: 13).bytes(at: 0, count: size)
    /// Bytes on the connection, with the heads of the messages.
    private static let limits = [0, 1, 262_144, size - 1]

    /// Slow enough that the reset comes in the middle of the 4 MiB.
    private static func reset(_ direction: Toxic.Direction) async throws {
        let toxiproxy = try #require(Toxiproxy.current)
        try await toxiproxy.add(.bandwidth(kilobytesPerSecond: 2_000, direction), to: proxy)
        try await toxiproxy.add(.resetPeer(after: .milliseconds(700), direction), to: proxy)
    }

    private static func limit(_ bytes: Int, _ direction: Toxic.Direction) async throws {
        try await #require(Toxiproxy.current).add(.limitData(bytes: bytes, direction), to: proxy)
    }

    @Test(arguments: limits) func aDownloadGoesOnWhereItBroke(after bytes: Int) async throws {
        try await download { try await Self.limit(bytes, .downstream) }
    }

    @Test func aDownloadGoesOnAfterAReset() async throws { try await download { try await Self.reset(.downstream) } }

    @Test(arguments: limits) func anUploadStartsAgain(after bytes: Int) async throws {
        try await upload { try await Self.limit(bytes, .upstream) }
    }

    @Test func anUploadStartsAgainAfterAReset() async throws { try await upload { try await Self.reset(.upstream) } }

    /// httpd ends what it is doing before it stops, so much more is left at the restart than the buffers on the way hold.
    /// Docker Desktop alone took 11 MiB from it while nobody read.
    @Test(arguments: [true, false]) func aRestartOfTheServer(isDownload: Bool) async throws {
        let content = SeededContent(seed: 18).bytes(at: 0, count: 64 << 20)
        let restart: @Sendable () async -> Void = {
            do { try await ComposeStack().restart("httpd") } catch { Issue.record(error) }
        }
        let early = (UInt64(8 << 20), restart)
        if isDownload { try await download(content, atBytes: early) } else { try await upload(content, atBytes: early) }
    }

    private func download(
        _ content: Data = content, atBytes: (UInt64, @Sendable () async -> Void)? = nil,
        _ fault: @escaping @Sendable () async throws -> Void = {}
    ) async throws {
        try await withFolder { files, folder in
            try await files.writeFile(path("f"), content)
            let memory = InMemoryFileSystem()
            let copy = FaultedCopy(memory: memory, dav: files.id, folder: folder, onStart: fault, atBytes: atBytes)
            let result = try await copy.run(from: files.id, size: UInt64(content.count))
            #expect(result.state == .completed)
            #expect(result.errors == [.connectionLost])
            // From the start again it would be more.
            #expect(result.blocks <= content.count / Int(FaultedCopy.block))
            #expect(try await memory.readAll(path("f")) == content)
            #expect(try await memory.entries(.root).map(\.name.display) == ["f"])
        }
    }

    private func upload(
        _ content: Data = content, atBytes: (UInt64, @Sendable () async -> Void)? = nil,
        _ fault: @escaping @Sendable () async throws -> Void = {}
    ) async throws {
        try await withFolder { files, folder in
            let memory = InMemoryFileSystem()
            try await memory.writeFile(path("f"), content)
            let copy = FaultedCopy(memory: memory, dav: files.id, folder: folder, onStart: fault, atBytes: atBytes)
            let result = try await copy.run(from: memory.id, size: UInt64(content.count))
            #expect(result.state == .completed)
            #expect(result.errors == [.connectionLost])
            #expect(try await files.readAll(path("f")) == content)
            #expect(try await files.entries(.root).map(\.name.display) == ["f"])
        }
    }
}

/// F06: the connection is open and nothing comes.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.davApache), .faultReset,
    .serverEvidence("httpd"))
struct Fault_WebDAV_Blackhole {
    private static let content = SeededContent(seed: 14).bytes(at: 0, count: 16 << 20)

    private func silence(_ direction: Toxic.Direction = .downstream) async throws {
        try await #require(Toxiproxy.current).add(.timeout(.zero, direction), to: proxy)
    }

    private func expectTimeOut(_ body: () async throws -> Void) async {
        let time = await ContinuousClock().measure { await #expect(throws: VFSError.timedOut) { try await body() } }
        #expect(time >= FaultTimeouts.reply - .milliseconds(100) && time <= FaultTimeouts.reply + .seconds(1))
    }

    @Test func connecting() async throws {
        try await silence()
        await expectTimeOut { _ = try await connect(.davApache, limits: faultLimits) }
    }

    @Test func aQuietBrowseSession() async throws {
        try await withFolder { files, _ in
            try await silence()
            await expectTimeOut { _ = try await files.entries(.root) }
        }
    }

    @Test func theMiddleOfADownload() async throws {
        try await withFolder { files, _ in
            try await files.writeFile(path("f"), Self.content)
            let source = try await files.openRead(path("f"), offset: 0)
            _ = try await source.read(upTo: 1)
            try await silence()
            await expectTimeOut { while try await source.read(upTo: 1 << 20) != nil {} }
        }
    }

    @Test func theMiddleOfAnUpload() async throws {
        try await withFolder { files, _ in
            let sink = try await files.openWrite(
                path("f"), options: WriteOptions(mode: .truncate, expectedSize: 1 << 30))
            try await sink.write(Self.content)
            // `timeout` would take the bytes and drop them. This takes 32 KiB in 32 s.
            try await #require(Toxiproxy.current).add(.bandwidth(kilobytesPerSecond: 1, .upstream), to: proxy)
            await #expect(throws: VFSError.timedOut) {
                try await withDeadline(.seconds(20)) { while true { try await sink.write(Self.content) } }
            }
            await sink.abort()
        }
    }

    @Test func aCancelEndsTheWait() async throws {
        try await withFolder { files, _ in
            try await silence()
            let request = Task { try await files.stat(.root, followSymlinks: true) }
            try await Task.sleep(for: .milliseconds(500))
            let time = await ContinuousClock().measure {
                request.cancel()
                await #expect(throws: VFSError.cancelled) { _ = try await request.value }
            }
            #expect(time < .seconds(1))
        }
    }
}

/// F07: the end of an upload is the answer of the server, not the last byte that has left.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(1)), .faultTier, .requires(.davApache), .faultReset,
    .serverEvidence("httpd"))
struct Fault_WebDAV_SlowClose {
    /// Longer than the limit for a reply here, because an upload has its own.
    private static let delay = Duration.seconds(3)

    @Test(arguments: [Toxic.slowClose(delay), .latency(delay)]) func anUploadEndsWithTheAnswer(_ toxic: Toxic)
        async throws
    {
        // From 1 MiB on the server is asked first, and this waits for the answer to that too.
        let content = SeededContent(seed: 15).bytes(at: 0, count: 1 << 19)
        try await withFolder { files, _ in
            let sink = try await files.openWrite(
                path("f"), options: WriteOptions(mode: .create, expectedSize: UInt64(content.count)))
            let toxiproxy = try #require(Toxiproxy.current)
            try await toxiproxy.add(toxic, to: proxy)
            try await sink.write(content)
            let time = try await ContinuousClock().measure { try await sink.finish() }
            // `slow_close` holds back only the end of the connection, which HTTP does not wait for.
            if toxic.type == "latency" { #expect(time >= Self.delay - .milliseconds(200)) }
            try await toxiproxy.remove(toxic, from: proxy)
            #expect(try await files.readAll(path("f")) == content)
        }
    }
}

/// F08: the connection ends in order before the body does.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(1)), .faultTier, .requires(.davApache), .faultReset,
    .serverEvidence("httpd"))
struct Fault_WebDAV_Truncation {
    @Test func aShortBodyIsALostConnection() async throws {
        let content = SeededContent(seed: 16).bytes(at: 0, count: 4 << 20)
        try await withFolder { files, _ in
            try await files.writeFile(path("f"), content)
            let toxic = Toxic.limitData(bytes: 1 << 20)
            let toxiproxy = try #require(Toxiproxy.current)
            try await toxiproxy.add(toxic, to: proxy)
            var received = Data()
            let source = try await files.openRead(path("f"), offset: 0)
            await #expect(throws: VFSError.connectionLost) {
                while let data = try await source.read(upTo: 64 << 10) { received += data }
            }
            #expect(!received.isEmpty && received.count < content.count)
            try await toxiproxy.remove(toxic, from: proxy)

            let rest = try await files.openRead(path("f"), offset: UInt64(received.count))
            while let data = try await rest.read(upTo: 64 << 10) { received += data }
            #expect(received == content)
        }
    }
}

/// F16: the disk of `/full/` has 16 MB.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(1)), .faultTier, .requires(.davApache), .faultReset,
    .serverEvidence("httpd"))
struct Fault_WebDAV_DiskFull {
    @Test func theUploadFailsOnceAndLeavesNothing() async throws {
        let size = 32 << 20
        try await withFolder(in: "full/") { files, folder in
            let memory = InMemoryFileSystem()
            try await memory.writeFile(path("f"), SeededContent(seed: 17).bytes(at: 0, count: size))
            let copy = FaultedCopy(memory: memory, dav: files.id, folder: folder)
            let result = try await copy.run(from: memory.id, size: UInt64(size))
            // The queue waits until the user has made room.
            #expect(result.state == .paused)
            #expect(result.errors == [.insufficientSpace])
            #expect(result.runs == 1)
            #expect(try await files.entries(.root).isEmpty)
        }
    }
}

#if canImport(Darwin)
    /// F13, over HTTPS. Linux has no server-trust hook (section 20, S8).
    @Suite(
        .tags(.fault, .security), .serialized, .timeLimit(.minutes(1)), .faultTier, .faultReset,
        .serverEvidence("httpd"))
    struct Fault_WebDAV_Certificates {
        private static let bad: [TestServer] = [.tlsSelfSigned, .tlsWrongHost, .tlsExpired]

        /// The password is not even asked for, so nothing can have sent it.
        @Test(.requires(.tlsSelfSigned), arguments: bad) func aBadCertificateEndsTheConnection(
            _ server: TestServer
        ) async throws {
            let prompts = Recorder<CredentialRequest>()
            await #expect(throws: VFSError.certificateRejected(reason: "not of the test servers")) {
                _ = try await connect(server, prompts: prompts)
            }
            #expect(prompts.values.isEmpty)
        }

        @Test(.requires(.tls12Only), arguments: [TestServer.tls12Only, .tls13Only]) func eachVersionOfTLS(
            _ server: TestServer
        ) async throws {
            let prompts = Recorder<CredentialRequest>()
            let files = try await connect(server, prompts: prompts)
            defer { files.disconnect() }
            #expect(try await !files.entries(.root).isEmpty)
            #expect(prompts.values.count == 1)
        }
    }
#endif
