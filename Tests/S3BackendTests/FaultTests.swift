import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import S3Backend

private let mebibyte = 1 << 20

/// Copies `content` with a fault in the first run, and expects a whole copy in the end. `error` are
/// the errors that the run may end with.
private func download(
    _ content: Data, error: [VFSError] = [.connectionLost], atBytes: (UInt64, @Sendable () async -> Void)? = nil,
    afterFailure: @escaping @Sendable () async throws -> Void = { try await Toxiproxy.current?.reset() },
    onStart: @escaping @Sendable () async throws -> Void = {}
) async throws {
    try await withFaultFolder { files, folder in
        try await files.writeFile(try folder.appending("f"), content)
        let memory = InMemoryFileSystem()
        let copy = FaultedCopy(
            memory: memory, s3: files.id, folder: folder, onStart: onStart, atBytes: atBytes,
            afterFailure: afterFailure)
        let result = try await copy.run(fromMemory: false, size: UInt64(content.count))
        #expect(result.state == .completed)
        #expect(result.errors.count == 1 && result.errors.allSatisfy(error.contains))
        // From the start again it would be more.
        #expect(result.blocks <= content.count / Int(FaultedCopy.block))
        #expect(try await memory.readAll(path("f")) == content)
        #expect(try await memory.entries(.root).map(\.name.display) == ["f"])
    }
}

/// Returns what the copy did. No object may have the name before the upload ends, and no upload may be left.
@discardableResult
private func upload(
    _ content: Data, error: [VFSError] = [.connectionLost], atBytes: (UInt64, @Sendable () async -> Void)? = nil,
    afterFailure: @escaping @Sendable (_ folder: VFSPath) async throws -> Void = { _ in
        try await Toxiproxy.current?.reset()
    },
    onStart: @escaping @Sendable () async throws -> Void = {}
) async throws -> FaultedCopy.Result {
    var known: FaultedCopy.Result?
    try await withFaultFolder { files, folder in
        let memory = InMemoryFileSystem()
        try await memory.writeFile(path("f"), content)
        let copy = FaultedCopy(
            memory: memory, s3: files.id, folder: folder, onStart: onStart, atBytes: atBytes,
            afterFailure: {
                try await afterFailure(folder)
                try await waitForStore()
                #expect(try await names(in: folder).isEmpty)
            })
        let result = try await copy.run(fromMemory: true, size: UInt64(content.count))
        #expect(result.state == .completed)
        #expect(result.errors.count == 1 && result.errors.allSatisfy(error.contains))
        #expect(try await files.readAll(try folder.appending("f")) == content)
        #expect(try await names(in: folder) == ["f"])
        #expect(try await uploads(files.client, in: folder).isEmpty)
        known = result
    }
    return try #require(known)
}

private func names(in folder: VFSPath) async throws -> [String] {
    let files = try await connect(.s3Main)
    defer { files.disconnect() }
    do { return try await files.entries(folder).map(\.name.display) } catch VFSError.notFound { return [] }
}

/// F04: the connection breaks in a transfer, and the queue goes on.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(5)), .faultTier, .requires(.s3Main), .faultReset,
    .serverEvidence("seaweedfs"))
struct Fault_S3_Resume {
    /// Two parts and a short one.
    private static let size = 12 * mebibyte
    private static let content = SeededContent(seed: 21).bytes(at: 0, count: size)
    /// Bytes on one connection, with the heads of the messages.
    private static let limits = [0, 1, 262_144, size - 1]

    /// In the middle of the data. From the start it would meet the small requests before it, which `URLSession` sends again
    /// by itself until the limit for a reply.
    private static func reset(at bytes: Int, _ direction: Toxic.Direction) -> (UInt64, @Sendable () async -> Void) {
        (
            UInt64(bytes),
            {
                do { try await #require(Toxiproxy.current).add(.resetPeer(direction), to: proxy) } catch {
                    Issue.record(error)
                }
            }
        )
    }

    private static func limit(_ bytes: Int, _ direction: Toxic.Direction) async throws {
        try await #require(Toxiproxy.current).add(.limitData(bytes: bytes, direction), to: proxy)
    }

    @Test(arguments: limits) func aDownloadGoesOnWhereItBroke(after bytes: Int) async throws {
        try await download(Self.content, onStart: { try await Self.limit(bytes, .downstream) })
    }

    @Test func aDownloadGoesOnAfterAReset() async throws {
        // More than the buffers on the way hold.
        let content = SeededContent(seed: 25).bytes(at: 0, count: 64 * mebibyte)
        try await download(content, atBytes: Self.reset(at: 12 * mebibyte, .downstream))
    }

    @Test(arguments: limits) func anUploadGoesOnWithTheNextPart(after bytes: Int) async throws {
        let result = try await upload(Self.content, onStart: { try await Self.limit(bytes, .upstream) })
        expectOnlyTheRest(result)
    }

    @Test func anUploadGoesOnAfterAReset() async throws {
        expectOnlyTheRest(try await upload(Self.content, atBytes: Self.reset(at: 6 * mebibyte, .upstream)))
    }

    /// At most the part that broke is read, and so sent, again.
    private func expectOnlyTheRest(_ result: FaultedCopy.Result) {
        #expect(result.blocks <= (Self.size + faultSizes.part) / Int(FaultedCopy.block))
    }
}

/// F06: the connection is open and nothing comes.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.s3Main), .faultReset,
    .serverEvidence("seaweedfs"))
struct Fault_S3_Blackhole {
    private static let content = SeededContent(seed: 22).bytes(at: 0, count: 16 * mebibyte)

    private func silence() async throws {
        try await #require(Toxiproxy.current).add(.timeout(.zero, .downstream), to: proxy)
    }

    private func expectTimeOut(_ body: () async throws -> Void) async {
        let time = await ContinuousClock().measure { await #expect(throws: VFSError.timedOut) { try await body() } }
        #expect(time >= FaultTimeouts.reply - .milliseconds(100) && time <= FaultTimeouts.reply + .seconds(1))
    }

    @Test func connecting() async throws {
        try await silence()
        await expectTimeOut { _ = try await connect(.s3Main, limits: faultLimits) }
    }

    @Test func aQuietBrowseSession() async throws {
        try await withFaultFolder { files, _ in
            try await silence()
            await expectTimeOut { _ = try await files.entries(.root) }
        }
    }

    @Test func theMiddleOfADownload() async throws {
        try await withFaultFolder { files, folder in
            let file = try folder.appending("f")
            try await files.writeFile(file, Self.content)
            let source = try await files.openRead(file, offset: 0)
            _ = try await source.read(upTo: 1)
            try await silence()
            await expectTimeOut { while try await source.read(upTo: mebibyte) != nil {} }
        }
    }

    /// The answer to a part does not come.
    @Test func theMiddleOfAnUpload() async throws {
        try await withFaultFolder { files, folder in
            let file = try folder.appending("f")
            let sink = try await files.openWrite(file, options: WriteOptions(mode: .create, expectedSize: 1 << 30))
            try await sink.write(Self.content.prefix(faultSizes.part))
            try await silence()
            await expectTimeOut { try await sink.write(Self.content.prefix(faultSizes.part)) }
            await sink.abort()
            try await Toxiproxy.current?.reset()
            #expect(try await uploads(files.client, in: folder).count == 1)
            #expect(try await names(in: folder).isEmpty)
            #expect(
                try await files.resumableWriteOffset(file, uploadID: #require(await sink.uploadID))
                    .map { $0 % UInt64(faultSizes.part) } == 0)
        }
    }

    @Test func aCancelEndsTheWait() async throws {
        try await withFaultFolder { files, _ in
            try await silence()
            let request = Task { try await files.check() }
            try await Task.sleep(for: .milliseconds(500))
            let time = await ContinuousClock().measure {
                request.cancel()
                await #expect(throws: VFSError.cancelled) { try await request.value }
            }
            #expect(time < .seconds(1))
        }
    }
}

/// F09: the store is frozen for 5 s in the middle of a transfer.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.s3Main), .faultReset,
    .serverEvidence("seaweedfs"))
struct Fault_S3_Stall {
    @Test(arguments: [true, false]) func theTransferGoesOnAfterTheStall(isDownload: Bool) async throws {
        // More than the buffers on the way hold.
        let content = SeededContent(seed: 23).bytes(at: 0, count: 64 * mebibyte)
        let frozen = Recorder<ContinuousClock.Instant>()
        let noticed = Recorder<ContinuousClock.Instant>()
        let pause: @Sendable () async -> Void = {
            do { try await ComposeStack().pause("seaweedfs") } catch { Issue.record(error) }
            frozen.append(.now)
        }
        let goOn: @Sendable () async throws -> Void = {
            noticed.append(.now)
            try await Task.sleep(until: try #require(frozen.values.first) + .seconds(5), clock: .continuous)
            try await ComposeStack().unpause("seaweedfs")
            try await waitForStore()
        }
        let early = (UInt64(12 * mebibyte), pause)
        if isDownload {
            try await download(content, error: [.timedOut], atBytes: early, afterFailure: goOn)
        } else {
            let result = try await upload(
                content, error: [.timedOut], atBytes: early, afterFailure: { _ in try await goOn() })
            #expect(result.blocks <= (content.count + faultSizes.part) / Int(FaultedCopy.block))
        }
        let time = try #require(noticed.values.first) - #require(frozen.values.first)
        #expect(time <= .seconds(3))
    }
}

/// F11: the store starts again in the middle of a transfer.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(5)), .faultTier, .requires(.s3Main), .faultReset,
    .serverEvidence("seaweedfs"))
struct Fault_S3_ServerRestart {
    private static let content = SeededContent(seed: 24).bytes(at: 0, count: 64 * mebibyte)
    private static let restart: @Sendable () async -> Void = {
        do { try await ComposeStack().restart("seaweedfs") } catch { Issue.record(error) }
    }

    @Test func aDownloadGoesOn() async throws {
        try await download(
            Self.content, atBytes: (UInt64(12 * mebibyte), Self.restart), afterFailure: { try await waitForStore() })
    }

    /// The store still knows the upload, or somebody has aborted it meanwhile.
    @Test(arguments: [true, false]) func anUploadGoesOnIfTheStoreStillKnowsIt(isKnown: Bool) async throws {
        let half = UInt64(Self.content.count / 2)
        let before = Recorder<String>()
        let after: @Sendable (VFSPath) async throws -> Void = { folder in
            try await waitForStore()
            let files = try await connect(.s3Main)
            defer { files.disconnect() }
            for upload in try await uploads(files.client, in: folder) {
                before.append(upload.upload)
                guard !isKnown else { continue }
                let place = try #require(Place(upload.key))
                try await ObjectUploads(client: files.client, place: place).abort(upload.upload)
            }
        }
        let result = try await upload(
            Self.content, error: [.connectionLost, .timedOut], atBytes: (half, Self.restart), afterFailure: after)
        #expect(before.values.count == 1)
        let size = Self.content.count
        let block = Int(FaultedCopy.block)
        if isKnown {
            #expect(result.blocks <= (size + faultSizes.part) / block)
        } else {
            // All of it once more.
            #expect(result.blocks >= (size + Int(half)) / block)
        }
    }
}

/// F15: the keys are no longer good, or the clock of the Mac is wrong.
@Suite(
    .tags(.fault), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.s3Main), .faultReset,
    .serverEvidence("seaweedfs"))
struct Fault_S3_AuthExpiry {
    @Test func aRevokedKeyIsRefusedAtOnce() async throws {
        // Made here and good for this test only.
        let user = "fault-\(UUID().uuidString)"
        let key = "FAULT\(UUID().uuidString.prefix(8))"
        let secret = UUID().uuidString
        try await shell("s3.user.create -name \(user) -access_key \(key) -secret_key \(secret)")
        try await withCleanup {
            try await shell("s3.configure -user=\(user) -actions=Read,Write,List -buckets=cfmtest -apply")
            var configuration = try localConfiguration(.s3Main)
            configuration.accessKeyID = key
            configuration.bucket = "cfmtest"
            let files = S3FileSystem(id: .local, client: client(configuration, secret: secret) { Date() })
            defer { files.disconnect() }
            // The gateway learns of a new key a little later.
            try await withDeadline(.seconds(20)) {
                while (try? await files.check()) == nil { try await Task.sleep(for: .milliseconds(100)) }
            }
            try await shell("s3.accesskey.delete -user \(user) -access_key \(key)")
            let error = try await withDeadline(.seconds(20)) { () async throws -> VFSError in
                while true {
                    do { try await files.check() } catch { return try #require(error as? VFSError) }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            #expect(error == .authenticationFailed(reason: "InvalidAccessKeyId"))
            #expect(!error.isRetryable)
        } cleanup: {
            try await shell("s3.user.delete -name \(user)")
        }
    }

    private func shell(_ command: String) async throws {
        try await ComposeStack().exec("seaweedfs", ["sh", "-c", "echo '\(command)' | weed shell"])
    }

    /// The first request finds out, and the others are signed right.
    @Test(arguments: [-20, 20]) func aClockThatIsWrongIsCorrectedOnce(minutes: Int) async throws {
        let signed = Recorder<Date>()
        let files = S3FileSystem(
            id: .local,
            client: client(
                try localConfiguration(.s3Main), secret: try #require(TestEndpoints.s3SecretKey)
            ) {
                let time = Date(timeIntervalSinceNow: Double(minutes * 60))
                signed.append(time)
                return time
            })
        defer { files.disconnect() }
        try await files.check()
        let first = signed.values.count
        try await files.check()
        // The clock is asked once more for a request that is refused.
        #expect(first > signed.values.count - first)
    }
}

/// F17: the store asks for fewer requests. The transcript server plays it, so nothing else has to run.
@Suite(.tags(.fault), .serialized, .timeLimit(.minutes(1)), .faultTier)
struct Fault_S3_RateLimit {
    @Test func theQueueWaitsAsLongAsTheStoreAsks() async throws {
        let size = "S: HTTP/1.1 200 OK\nS: Content-Length: 5\nS:\n"
        let stat = [
            Exchange("HEAD /b/f", size),
            Exchange("GET /b?encoding-type=url&list-type=2&max-keys=1&prefix=f%2F", reply(listing([]))),
        ]
        let get = "GET /b/f?response-content-encoding=identity"
        let busy = Exchange(
            get, refusal(503, "SlowDown").replacing("S: Content-Type", with: "S: Retry-After: 2\nS: Content-Type"))
        let content = Exchange(get, size + "S: {bytes 5}\n")
        // Listed, looked at before the copy, and again before the second try.
        let script = stat + stat + [busy] + stat + [content]
        let server = try HTTPTranscriptServer(name: "slowdown", text: script.map(\.text).joined(separator: "\n"))
        let memory = InMemoryFileSystem()
        let copy = FaultedCopy(
            memory: memory, s3: .connection(UUID()), folder: path("b"),
            connect: { S3FileSystem(id: $0, client: client(configuration(port: server.port))) }, afterFailure: {})
        let result = try await copy.run(fromMemory: false, size: 5)
        try await server.finish()
        #expect(result.state == .completed)
        #expect(result.errors == [.serverBusy(retryAfter: 2)])
        #expect(result.starts.count == 2)
        let wait = try #require(result.starts.last) - #require(result.ends.first)
        #expect(wait >= .seconds(2) && wait < .seconds(4))
        #expect(try await memory.readAll(path("f")).count == 5)
    }
}
