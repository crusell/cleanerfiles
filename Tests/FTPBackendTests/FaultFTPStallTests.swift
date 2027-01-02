import Diagnostics
import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import FTPBackend

private let mebibyte = 1 << 20
/// A limit fires at its value plus at most this (F06 of `testing.md` section 8.2).
private let slack = Duration.seconds(1)
/// The timer and the measurement do not start at the same instant.
private let early = Duration.milliseconds(100)

/// The limits that must be told apart: only `dataStall` can end a wait after 2 s.
private let apart = FTPTimeLimits(
    connect: FaultTimeouts.connect, login: FaultTimeouts.connect, reply: .seconds(20),
    keepAlive: FaultTimeouts.keepAliveInterval, dataStall: FaultTimeouts.dataStall, abort: .seconds(20))

private func silenceControl() async throws {
    try await FaultedServer.main.addToControl(.timeout(.zero, .downstream))
}

/// Waits for the error that a stalled call ends with.
private func expectTimeOut(after limit: Duration, _ body: () async throws -> Void) async {
    let time = await ContinuousClock().measure { await expect(.timedOut) { try await body() } }
    #expect(time >= limit - early && time <= limit + slack, "\(time)")
}

/// A user cancel takes effect within 1 s.
private func expectCancel<T: Sendable>(_ task: Task<T, any Error>) async {
    let time = await ContinuousClock().measure {
        task.cancel()
        await expect(.cancelled) { _ = try await task.value }
    }
    #expect(time < .seconds(1), "\(time)")
}

/// The moment of the last thing that happened, from any thread.
private final class Moment: Sendable {
    private let last = Mutex(ContinuousClock.now)

    func set() { last.withLock { $0 = .now } }
    var age: Duration { last.withLock { ContinuousClock.now - $0 } }
}

private func logIn(
    limits: FTPTimeLimits, needCredential: @escaping FTPSession.NeedCredential
) async throws -> FTPSession {
    let endpoint = try #require(TestEndpoints.current.value(for: TestServer.ftpMain.key)).split(separator: ":")
    var spec = ConnectionSpec(protocol: .ftp, host: String(endpoint[0]))
    spec.port = UInt16(endpoint[1])
    spec.user = TestEndpoints.user
    return try await FTPSession.connect(to: spec, needCredential: needCredential, limits: limits)
}

/// F06 of `testing.md` section 8.2: the connection is open and nothing comes.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_Blackhole {
    private static let content = SeededContent(seed: 41).bytes(at: 0, count: 32 * mebibyte)

    // MARK: - Connecting and logging in

    @Test func connecting() async throws {
        try await silenceControl()
        await expectTimeOut(after: FaultTimeouts.connect) { _ = try await FaultedServer.main.connect() }
        let connecting = Task { try await FaultedServer.main.connect(limits: FTPTimeLimits()) }
        // Any moment of the stall will do; the limit of the app is far away.
        try await Task.sleep(for: .milliseconds(300))
        await expectCancel(connecting)
    }

    /// The silence begins after the greeting and `USER`, in the callback that asks for the password.
    @Test func authentication() async throws {
        let answered = Moment()
        let password = try #require(TestEndpoints.password)
        await expect(.timedOut) {
            _ = try await logIn(limits: faultLimits) { _ in
                try await silenceControl()
                answered.set()
                return Secret(bytes: password.utf8)
            }
        }
        // The time of the callback does not count, and nothing of the limit was used before it.
        #expect(answered.age >= FaultTimeouts.connect - early - .milliseconds(200), "\(answered.age)")
        #expect(answered.age <= FaultTimeouts.connect + slack, "\(answered.age)")

        try await Toxiproxy.current?.reset()
        let asked = Recorder<Void>()
        let login = Task {
            try await logIn(limits: FTPTimeLimits()) { _ in
                try await silenceControl()
                asked.append(())
                return Secret(bytes: password.utf8)
            }
        }
        try await waitUntil { !asked.values.isEmpty }
        await expectCancel(login)
    }

    // MARK: - An idle browse session

    @Test func aCommandOfAnIdleSession() async throws {
        var limits = faultLimits
        // Or the `NOOP` could be the command that runs out of time.
        limits.keepAlive = .seconds(60)
        try await withFaultFolder(on: .main) { _, folder in
            let files = try await FaultedServer.main.connect(limits: limits)
            try await silenceControl()
            await expectTimeOut(after: FaultTimeouts.reply) { _ = try await files.entries(folder) }
            await files.disconnect()

            try await Toxiproxy.current?.reset()
            let other = try await FaultedServer.main.connect(limits: FTPTimeLimits())
            try await silenceControl()
            // `stat`, because the stream of a listing ends without an error for a consumer that is cancelled.
            let request = Task { try await other.stat(folder, followSymlinks: true) }
            try await waitUntil { await other.session.isWaitingForReply }
            await expectCancel(request)
            await other.disconnect()
        }
    }

    @Test func theKeepAliveNoticesAnIdleSession() async throws {
        let files = try await FaultedServer.main.connect()
        let session = files.session
        try await silenceControl()
        let silent = Moment()
        let error = Recorder<VFSError>()
        try await waitUntil {
            do {
                _ = try await session.connection.addresses()
                return false
            } catch let ended as VFSError {
                error.append(ended)
                return true
            }
        }
        #expect(error.values == [.timedOut])
        // The `NOOP` comes at most one interval after the silence, and has the limit of a reply.
        #expect(silent.age <= FaultTimeouts.keepAliveInterval + FaultTimeouts.reply + slack, "\(silent.age)")
        await files.disconnect()
    }

    // MARK: - The middle of a transfer

    /// Only the data connections are silent. The limit of 2 s can only be the data stall: the others are 3 s and 20 s.
    @Test func theDataOfADownloadStalls() async throws {
        try await withFaultFolder(on: .main) { _, folder in
            try await FaultedServer.main.outside { try await $0.writeFile(folder.appending("f"), Self.content) }
            let files = try await FaultedServer.main.connect(limits: apart)

            let last = Moment()
            let (source, silence) = try await stalledDownload(files, folder.appending("f"), last)
            await expect(.timedOut) { while try await source.read(upTo: 256 << 10) != nil { last.set() } }
            try await silence.value
            #expect(
                last.age >= FaultTimeouts.dataStall - early && last.age <= FaultTimeouts.dataStall + slack,
                "\(last.age)")
            // Control was healthy all along, and the session goes on.
            try await expectInStep(files.session)

            try await Toxiproxy.current?.reset()
            let (next, again) = try await stalledDownload(files, folder.appending("f"), last)
            let reading = Task { while try await next.read(upTo: 256 << 10) != nil { last.set() } }
            try await waitUntil { last.age > .milliseconds(500) }
            await expectCancel(reading)
            try await again.value
            await files.disconnect()
        }
    }

    /// A download at 4,000 KB/s whose data falls silent after the first bytes, and the task that silences it. Without
    /// waiting for that, it could still do so after the next reset.
    private func stalledDownload(
        _ files: FTPFileSystem, _ file: VFSPath, _ last: Moment
    ) async throws -> (any ByteSource, silence: Task<Void, any Error>) {
        try await FaultedServer.main.addToData(.bandwidth(kilobytesPerSecond: 4_000, .downstream))
        let source = try await files.openRead(file, offset: 0)
        _ = try await source.read(upTo: 1)
        last.set()
        // Beside the reading: toxiproxy takes a toxic only while the data of the connection moves.
        return (source, Task { try await FaultedServer.main.addToData(.timeout(.zero, .downstream)) })
    }

    /// `timeout` upstream would take the bytes and drop them, so the client would never stop. A trickle of 1 KB/s stops
    /// it: the proxy takes a piece and reads nothing for many seconds. The limit fires after one to two times its value
    /// since the system last took a byte (`protocols.md` section 2.4).
    @Test func theDataOfAnUploadStalls() async throws {
        try await withFaultFolder(on: .main) { _, folder in
            let files = try await FaultedServer.main.connect(limits: apart)
            try await FaultedServer.main.addToData(.bandwidth(kilobytesPerSecond: 1, .upstream))

            let last = Moment()
            let pieces = Recorder<Void>()
            let sink = try await files.openWrite(folder.appending("f"), options: WriteOptions(mode: .create))
            let piece = Data(count: 64 << 10)
            await expect(.timedOut) {
                while true {
                    try await sink.write(piece)
                    pieces.append(())
                    last.set()
                }
            }
            let stalled = last.age
            print("F06 upload: timed out \(stalled) after the last whole piece, \(pieces.values.count) pieces taken")
            #expect(
                stalled >= FaultTimeouts.dataStall - early && stalled <= FaultTimeouts.dataStall * 2 + slack,
                "\(stalled)")
            // Control was healthy all along: once the server gets the end of the data, its reply comes on it.
            try await Toxiproxy.current?.reset()
            try await expectInStep(files.session)
            await sink.abort()

            try await FaultedServer.main.addToData(.bandwidth(kilobytesPerSecond: 1, .upstream))
            let next = try await files.openWrite(folder.appending("g"), options: WriteOptions(mode: .create))
            let writing = Task {
                while true {
                    try await next.write(piece)
                    last.set()
                }
            }
            last.set()
            try await waitUntil { last.age > .milliseconds(500) }
            await expectCancel(writing)
            await next.abort()
            await files.disconnect()
        }
    }
}

/// F07: the end of an upload is the `226` of the server, not the last byte that has left.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_SlowClose {
    private static let delay = Duration.seconds(3)
    private static let content = SeededContent(seed: 42).bytes(at: 0, count: 1 << 19)

    /// `slow_close` upstream holds back the end of the data on its way to the server, which says `226` only then.
    @Test(arguments: [Toxic.slowClose(delay, .upstream), .latency(delay)])
    func anUploadEndsWithTheReply(toxic: Toxic) async throws {
        var limits = faultLimits
        // `slow_close` is longer than the limit of a reply of the other suites, which must not end the wait.
        limits.reply = .seconds(10)
        try await withFaultFolder(on: .main) { _, folder in
            let files = try await FaultedServer.main.connect(limits: limits)
            let file = try folder.appending("f")
            // The sink of the session: the one of the file system asks for the size afterwards, which `latency` on the
            // control connection would delay too.
            let sink = try await files.session.upload("STOR", file.components.flatMap { [0x2F] + $0.raw })
            if toxic.type == "latency" {
                try await FaultedServer.main.addToControl(toxic)
            } else {
                try await FaultedServer.main.addToData(toxic)
            }
            try await sink.write(Self.content)
            let time = try await ContinuousClock().measure { try await sink.finish() }
            #expect(time >= Self.delay - .milliseconds(200), "\(time)")
            try await Toxiproxy.current?.reset()
            #expect(try await files.readAll(file) == Self.content)
            await files.disconnect()
        }
    }
}

/// Transfer sessions and browse sessions of the real queue, each with a control connection of its own.
struct FTPQueueSessions: SessionProvider {
    let memory: InMemoryFileSystem
    let ftp: FileSystemID
    let limits: FTPTimeLimits
    /// Of the memory in a transfer session.
    var faults: [FaultyFileSystem.Fault] = []

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        SessionStatus(
            isConnected: true, transferSlots: 1, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        fileSystem == memory.id ? memory : try await FaultedServer.main.connect(limits: limits, id: ftp)
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        if fileSystem == memory.id {
            return TransferSession(fileSystem: FaultyFileSystem(memory, faults: faults)) {}
        }
        let files = try await FaultedServer.main.connect(limits: limits, id: ftp)
        return TransferSession(fileSystem: files) { await files.disconnect() }
    }
}

/// Copies `item` from one folder to another by the real queue and returns the job in its last state.
func copyByTheQueue(
    _ item: String, from source: Location, to folder: Location, sessions: FTPQueueSessions,
    performer: any ItemPerformer, onEvent: (@Sendable (EngineEvent) -> Void)? = nil
) async throws -> Job {
    let ends = Recorder<Job>()
    let journal = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: journal) }
    let queue = try await TransferQueue.open(
        directory: journal, engineBuild: "1", systemBootedAt: .distantPast, sessions: sessions,
        settings: EngineSettings(), clock: .system, performer: performer,
        retry: RetryPolicy(jitter: { FaultTimeouts.backOffStep / .seconds(1) }),
        onJobChange: { if $0.state.isTerminal || $0.state == .paused { ends.append($0) } }, onEvent: onEvent)
    let file = Location(fileSystem: source.fileSystem, path: try source.path.appending(item))
    try await queue.submit(
        JobSpec(operation: .copy(sources: [SourceRef(location: file)], destinationDirectory: folder)))
    try await withDeadline(.seconds(90)) {
        while ends.values.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    }
    return try #require(ends.values.first)
}

/// The data path of the app, which notes the error of each run that failed and may do something before the queue hears of
/// it.
struct DataPathPerformer: ItemPerformer {
    var afterFailure: @Sendable () async throws -> Void = {}
    let errors = Recorder<VFSError>()
    private let path = DataPath()

    func perform(_ work: ItemWork) async throws -> ItemDetails {
        do {
            return try await path.perform(work)
        } catch {
            if let error = error as? VFSError { errors.append(error) }
            try await afterFailure()
            throw error
        }
    }

    func removeMany(
        _ items: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> [JobItemID: VFSError] { try await path.removeMany(items, on: fileSystem) }

    func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        try await path.discard(item, on: destination)
    }

    func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack { try await path.takeBack(item, cycle, on: fileSystem) }
}

/// F09: the server is frozen in the middle of a transfer and goes on 5 s later.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_Stall {
    private static let size = 64 * mebibyte
    private static let content = SeededContent(seed: 43).bytes(at: 0, count: size)

    /// For a download the stall is noticed within 3 s. For an upload the buffers on the way fill first, and the limit
    /// fires after one to two times its value (`protocols.md` section 2.4). So an upload has shorter limits here,
    /// also for the reply that the client waits for when it gives up, which is in the time as well.
    @Test(arguments: [false, true]) func aTransferResumesAfterAPause(isUpload: Bool) async throws {
        let stack = try ComposeStack()
        let server = FaultedServer.main
        var limits = faultLimits
        if isUpload {
            limits.dataStall = .milliseconds(500)
            limits.abort = .milliseconds(500)
        }
        let injected = limits
        try await withFaultFolder(on: server) { files, folder in
            let memory = InMemoryFileSystem()
            if isUpload {
                try await memory.writeFile(path("f"), Self.content)
            } else {
                try await server.outside { try await $0.writeFile(folder.appending("f"), Self.content) }
            }
            let paused = Recorder<ContinuousClock.Instant>()
            let resumed = Recorder<Task<Void, any Error>>()
            let copy = FaultedCopy(
                memory: memory, ftp: files.id, server: server, folder: folder,
                connect: { try await server.connect(limits: injected, id: $0) },
                atBytes: (
                    UInt64(8 * mebibyte),
                    {
                        try await stack.pause(server.service)
                        paused.append(.now)
                        // The schedule of the fault.
                        resumed.append(
                            Task {
                                try await Task.sleep(for: .seconds(5))
                                try await stack.unpause(server.service)
                            })
                    }
                ),
                // The next run starts when the server is there again.
                afterFailure: { for task in resumed.values { try await task.value } })
            try await withCleanup {
                let result = try await copy.run(fromMemory: isUpload, size: UInt64(Self.size))
                #expect(result.state == .completed)
                #expect(result.errors == [.timedOut])
                // From the start again it would be more.
                #expect(result.blocks <= Self.size / Int(FaultedCopy.block) + 32)
                let noticed = try #require(result.failures.first) - (try #require(paused.values.first))
                print("F09 \(isUpload ? "upload" : "download"): noticed \(noticed) after the pause")
                #expect(noticed <= .seconds(3), "\(noticed)")
                if isUpload {
                    try await server.outside { outside async throws in
                        #expect(try await outside.readAll(folder.appending("f")) == Self.content)
                        #expect(try await outside.entries(folder).map(\.name.display) == ["f"])
                    }
                } else {
                    #expect(try await memory.readAll(path("f")) == Self.content)
                    #expect(try await memory.entries(.root).map(\.name.display) == ["f"])
                }
            } cleanup: {
                for task in resumed.values { _ = await task.result }
                // It is an error to unpause a service that runs.
                try? await stack.unpause(server.service)
            }
        }
    }
}

/// F11: the server is restarted in the middle of a transfer.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_ServerRestart {
    private static let size = 48 * mebibyte
    private static let content = SeededContent(seed: 44).bytes(at: 0, count: size)

    /// At 4,000 KB/s the second half takes over 6 s, and vsftpd ends what it is doing before it stops.
    @Test(arguments: [false, true]) func aTransferResumesAfterARestart(isUpload: Bool) async throws {
        let stack = try ComposeStack()
        let server = FaultedServer.main
        try await withFaultFolder(on: server) { files, folder in
            let memory = InMemoryFileSystem()
            if isUpload {
                try await memory.writeFile(path("f"), Self.content)
            } else {
                try await server.outside { try await $0.writeFile(folder.appending("f"), Self.content) }
            }
            let copy = FaultedCopy(
                memory: memory, ftp: files.id, server: server, folder: folder,
                onOpen: {
                    try await server.addToData(
                        .bandwidth(kilobytesPerSecond: 4_000, isUpload ? .upstream : .downstream))
                },
                atBytes: (UInt64(Self.size / 2), { try await stack.restart(server.service) }),
                afterFailure: {
                    try await Toxiproxy.current?.reset()
                    try await waitForServer(server)
                })
            let result = try await copy.run(fromMemory: isUpload, size: UInt64(Self.size))
            #expect(result.state == .completed)
            #expect(result.errors == [.connectionLost])
            // From the start again it would be more.
            #expect(result.blocks <= Self.size / Int(FaultedCopy.block) + 32)
            try await waitForServer(server)
            if isUpload {
                try await server.outside { outside async throws in
                    #expect(try await outside.readAll(folder.appending("f")) == Self.content)
                    #expect(try await outside.entries(folder).map(\.name.display) == ["f"])
                }
            } else {
                #expect(try await memory.readAll(path("f")) == Self.content)
                #expect(try await memory.entries(.root).map(\.name.display) == ["f"])
            }
        }
    }

    /// The restart comes in the middle of the second file. The folders made and the name given before it are no errors
    /// after it: the only failed run is that of the file.
    @Test func aTreeGoesOnAfterARestart() async throws {
        let server = FaultedServer.main
        let stack = try ComposeStack()
        try await withFaultFolder(on: server) { files, folder in
            let memory = InMemoryFileSystem()
            let large = Self.content.prefix(24 * mebibyte)
            let contents = [
                "tree/a": Data("a".utf8), "tree/inner/b": Data(large), "tree/inner/c": Data("c".utf8),
            ]
            try await memory.createDirectory(path("tree"))
            try await memory.createDirectory(path("tree/inner"))
            for (name, content) in contents { try await memory.writeFile(path(name), content) }
            let before = Recorder<[String]>()
            let performer = DataPathPerformer {
                try await Toxiproxy.current?.reset()
                try await waitForServer(server)
            }
            // Only `b` is that long, and at 4,000 KB/s its second half takes 3 s.
            let restart = FaultyFileSystem.Fault.hook(.read, atBytes: UInt64(large.count / 2)) {
                guard before.values.isEmpty else { return }
                do {
                    try await server.outside {
                        let tree = try folder.appending("tree")
                        before.append(try await $0.entries(tree).map(\.name.display).sorted())
                    }
                    try await stack.restart(server.service)
                } catch { Issue.record(error) }
            }
            try await server.addToData(.bandwidth(kilobytesPerSecond: 4_000, .upstream))
            let job = try await copyByTheQueue(
                "tree", from: Location(fileSystem: memory.id, path: .root),
                to: Location(fileSystem: files.id, path: folder),
                sessions: FTPQueueSessions(memory: memory, ftp: files.id, limits: faultLimits, faults: [restart]),
                performer: performer)
            #expect(job.state == .completed)
            #expect(before.values == [["a", "inner"]])
            #expect(performer.errors.values == [.connectionLost])
            try await server.outside { outside async throws in
                for (name, content) in contents {
                    let file = try VFSPath(components: folder.components + path(name).components)
                    #expect(try await outside.readAll(file) == content, "\(name)")
                }
                let tree = try folder.appending("tree")
                let top = try await outside.entries(tree).map(\.name.display).sorted()
                let inner = try await outside.entries(tree.appending("inner")).map(\.name.display).sorted()
                #expect(top == ["a", "inner"] && inner == ["b", "c"])
            }
        }
    }
}
