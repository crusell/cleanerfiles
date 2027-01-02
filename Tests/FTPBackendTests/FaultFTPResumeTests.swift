import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let mebibyte = 1 << 20

/// F03 of `testing.md` section 8.2: each byte of the control connection comes alone.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_Fragments {
    @Test(arguments: [FaultedServer.main, .mainTLS]) func noReplyIsLostOrMerged(server: FaultedServer) async throws {
        try await withFaultFolder(on: server) { _, folder in
            for direction in [Toxic.Direction.upstream, .downstream] {
                try await server.addToControl(.slicer(averageSize: 1, direction))
            }
            // The limits of the app, because each byte is a packet of its own. The login is part of the test.
            let files = try await server.connect(limits: FTPTimeLimits())
            #expect(files.session.features.supports("SIZE") && files.session.features.supports("UTF8"))
            let content = SeededContent(seed: 31).bytes(at: 0, count: 100_000)
            let file = try folder.appending("a")
            let moved = try folder.appending("b")
            try await files.writeFile(file, content)
            #expect(try await files.entries(folder).map(\.name.display) == ["a"])
            #expect(try await files.stat(file, followSymlinks: true).size == UInt64(content.count))
            #expect(try await files.readAll(file) == content)
            try await files.rename(file, to: moved, overwrite: false)
            #expect(try await files.entries(folder).map(\.name.display) == ["b"])
            await expect(.notFound(file)) { _ = try await files.openRead(file, offset: 0) }
            try await files.remove(moved)
            #expect(try await files.entries(folder).isEmpty)
            try await expectInStep(files.session)
            await files.disconnect()
        }
    }
}

/// F04: the data connection breaks in a transfer, and the queue goes on with `REST`.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_Resume {
    private static let size = 4 * mebibyte
    private static let content = SeededContent(seed: 32).bytes(at: 0, count: size)
    /// More than the buffers on the way hold.
    private static let long = SeededContent(seed: 33).bytes(at: 0, count: 64 * mebibyte)
    private static let middle = 24 * mebibyte
    /// For a download that is slowed to `rate`, in kilobytes per second: what comes after the middle takes over 6 s, and a
    /// request to toxiproxy fails after 5 s. So the reset is there before the end, also on a loaded Mac.
    private static let slow = long.prefix(32 * mebibyte)
    private static let slowMiddle = 8 * mebibyte
    private static let rate = 4_000
    /// Bytes on one data connection.
    private static let limits = [0, 1, 262_144, size - 1]

    @Test(arguments: limits) func aDownloadGoesOnWhereItBroke(after bytes: Int) async throws {
        try await download(
            Self.content, received: 0...bytes,
            onOpen: { try await FaultedServer.main.addToData(.limitData(bytes: bytes, .downstream)) })
    }

    /// vsftpd says `426` while much of what came through the proxy is still in the buffers of the client, and none of that
    /// is fetched again.
    @Test func aDownloadKeepsWhatHadArrived() async throws {
        let bytes = 8 * mebibyte
        try await download(
            Data(Self.slow), received: 0...bytes,
            onOpen: { try await FaultedServer.main.addToData(.limitData(bytes: bytes, .downstream)) })
    }

    @Test(arguments: [FaultedServer.main, .mainTLS])
    func aDownloadGoesOnAfterAReset(server: FaultedServer) async throws {
        // Beside the transfer: toxiproxy takes a toxic only when the data of the connection moves on, and the transfer waits
        // for the hook.
        let reset = Recorder<Task<Void, any Error>>()
        try await download(
            Data(Self.slow), on: server, received: 0...Self.slow.count - 1,
            atBytes: (
                UInt64(Self.slowMiddle),
                { reset.append(Task { try await server.addToData(.resetPeer(.downstream)) }) }
            ),
            onOpen: { try await server.addToData(.bandwidth(kilobytesPerSecond: Self.rate, .downstream)) },
            // Or it could still come after the reset of toxiproxy.
            onFailure: { for task in reset.values { try await task.value } })
    }

    @Test(arguments: limits) func anUploadGoesOnWhereItBroke(after bytes: Int) async throws {
        try await upload(
            Self.content, stored: 0...bytes,
            onOpen: { try await FaultedServer.main.addToData(.limitData(bytes: bytes, .upstream)) })
    }

    @Test(arguments: [FaultedServer.main, .mainTLS])
    func anUploadGoesOnAfterAReset(server: FaultedServer) async throws {
        try await upload(
            Self.long, on: server, stored: 1...Self.long.count - 1,
            atBytes: (UInt64(Self.middle), { try await server.addToData(.resetPeer(.upstream)) }))
    }

    /// `received` is how much the client can have got before the fault.
    private func download(
        _ content: Data, on server: FaultedServer = .main, received: ClosedRange<Int>,
        atBytes: (UInt64, @Sendable () async throws -> Void)? = nil,
        onOpen: @escaping @Sendable () async throws -> Void = {},
        onFailure: @escaping @Sendable () async throws -> Void = {}
    ) async throws {
        try await withFaultFolder(on: server) { files, folder in
            try await server.outside { try await $0.writeFile(folder.appending("f"), content) }
            let memory = InMemoryFileSystem()
            let partial = Recorder<UInt64>()
            let copy = FaultedCopy(
                memory: memory, ftp: files.id, server: server, folder: folder, onOpen: onOpen, atBytes: atBytes,
                afterFailure: {
                    try await onFailure()
                    try await Toxiproxy.current?.reset()
                    let entries = try await memory.entries(.root)
                    #expect(!entries.contains { $0.name.display == "f" })
                    partial.append(entries.first?.size ?? 0)
                })
            let result = try await copy.run(fromMemory: false, size: UInt64(content.count))
            #expect(result.state == .completed)
            #expect(result.errors == [.connectionLost])
            // From the start again it would be more.
            #expect(result.blocks <= content.count / Int(FaultedCopy.block))
            #expect(try await memory.readAll(path("f")) == content)
            #expect(try await memory.entries(.root).map(\.name.display) == ["f"])

            let kept = try #require(partial.values.first)
            #expect(received.contains(Int(kept)))
            // At most a chunk is fetched again. With `limit_data` the proxy has passed on exactly `received.upperBound`
            // bytes. A reset throws away what the proxy still holds, so there it is what the queue had read for certain.
            #expect(Int(kept) + Int(FaultedCopy.block) >= atBytes.map { Int($0.0) } ?? received.upperBound)
            #expect(try await offsets(of: "RETR", in: folder, on: server) == [0, kept])
        }
    }

    /// `stored` is how much the server can have after the fault. The source is read again from there, so the runs
    /// together read more than the file: what was in the buffers of the proxy and of the kernels when the connection
    /// broke never reached the server. That is not sent twice in the sense of F04.
    private func upload(
        _ content: Data, on server: FaultedServer = .main, stored: ClosedRange<Int>,
        atBytes: (UInt64, @Sendable () async throws -> Void)? = nil,
        onOpen: @escaping @Sendable () async throws -> Void = {}
    ) async throws {
        try await withFaultFolder(on: server) { files, folder in
            let memory = InMemoryFileSystem()
            try await memory.writeFile(path("f"), content)
            let partial = Recorder<UInt64>()
            let copy = FaultedCopy(
                memory: memory, ftp: files.id, server: server, folder: folder, onOpen: onOpen, atBytes: atBytes,
                afterFailure: {
                    try await Toxiproxy.current?.reset()
                    try await server.outside {
                        let entries = try await $0.entries(folder)
                        #expect(!entries.contains { $0.name.display == "f" })
                        partial.append(entries.first?.size ?? 0)
                    }
                })
            let result = try await copy.run(fromMemory: true, size: UInt64(content.count))
            #expect(result.state == .completed)
            #expect(result.errors == [.connectionLost])
            try await server.outside { outside async throws in
                #expect(try await outside.readAll(folder.appending("f")) == content)
                #expect(try await outside.entries(folder).map(\.name.display) == ["f"])
            }

            let kept = try #require(partial.values.first)
            #expect(stored.contains(Int(kept)))
            let offsets = try await offsets(of: "STOR", in: folder, on: server)
            #expect(offsets.count == 2 && offsets.first == 0)
            let second = try #require(offsets.last)
            #expect(second <= kept && kept - second <= FaultedCopy.block)
        }
    }

    /// Where each transfer of a file in `folder` began, by the log of vsftpd: the `REST` right before the command in the
    /// same session, or 0. The name of the folder is in no other test.
    private func offsets(of command: String, in folder: VFSPath, on server: FaultedServer) async throws -> [UInt64] {
        let marker = try #require(folder.components.last).display
        let found = Recorder<[UInt64]>()
        // The log can come a little later than the reply.
        try await waitUntil {
            var rest: [Substring: UInt64] = [:]
            var offsets: [UInt64] = []
            let log = try await ComposeStack().logs(server.service, lines: 2_000)
            // `… [pid 24] [demo] FTP command: Client "127.0.0.1", "REST 262144"`
            for line in log.split(whereSeparator: \.isNewline) where line.contains("FTP command:") {
                guard let session = line.firstMatch(of: /\[pid (\d+)\]/)?.output.1,
                    let text = line.firstMatch(of: /", "(.*)"$/)?.output.1
                else { continue }
                if text.hasPrefix("\(command) "), text.contains(marker) { offsets.append(rest[session] ?? 0) }
                rest[session] = text.hasPrefix("REST ") ? UInt64(text.dropFirst(5)) : nil
            }
            guard offsets.count >= 2 else { return false }
            found.append(offsets)
            return true
        }
        return try #require(found.values.first)
    }
}

/// F08: the data ends in order before the file does, and nothing but its size tells.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_Truncation {
    private static let server = FaultedServer.main
    /// The first one fits in the buffers, so vsftpd has sent all of it and says `226`.
    private static let cases = [(1_000, 100), (64 * mebibyte, mebibyte)]

    private static func cutOff(after bytes: Int) async throws {
        try await server.addToData(.limitData(bytes: bytes, .downstream))
    }

    /// Without this the other tests would prove nothing.
    @Test func theServerReportsSuccess() async throws {
        try await withFaultFolder(on: Self.server) { files, folder in
            let file = try folder.appending("f")
            try await files.writeFile(file, SeededContent(seed: 34).bytes(at: 0, count: 1_000))
            try await Self.cutOff(after: 100)
            let source = try await files.session.download("RETR", file.components.flatMap { [0x2F] + $0.raw })
            // It throws without the `226`.
            #expect(try await readAll(source).count == 100)
        }
    }

    @Test(arguments: cases) func aShortDownloadIsALostConnection(size: Int, limit: Int) async throws {
        try await withFaultFolder(on: Self.server) { files, folder in
            let content = SeededContent(seed: 34).bytes(at: 0, count: size)
            let file = try folder.appending("f")
            try await Self.server.outside { try await $0.writeFile(file, content) }
            try await Self.cutOff(after: limit)
            let source = try await files.openRead(file, offset: 0)
            var received = Data()
            await expect(.connectionLost) {
                while let piece = try await source.read(upTo: 256 << 10) { received += piece }
            }
            #expect(!received.isEmpty && received.count <= limit)
            try await Toxiproxy.current?.reset()
            received += try await readAll(files.openRead(file, offset: UInt64(received.count)))
            #expect(received == content)
        }
    }

    @Test(arguments: cases) func aShortFileNeverGetsTheName(size: Int, limit: Int) async throws {
        try await withFaultFolder(on: Self.server) { files, folder in
            let content = SeededContent(seed: 35).bytes(at: 0, count: size)
            try await Self.server.outside { try await $0.writeFile(folder.appending("f"), content) }
            let memory = InMemoryFileSystem()
            let copy = FaultedCopy(
                memory: memory, ftp: files.id, server: Self.server, folder: folder,
                onOpen: { try await Self.cutOff(after: limit) },
                afterFailure: {
                    try await Toxiproxy.current?.reset()
                    let names = try await memory.entries(.root).map(\.name.display)
                    #expect(!names.contains("f"))
                })
            let result = try await copy.run(fromMemory: false, size: UInt64(size))
            #expect(result.state == .completed)
            #expect(result.errors == [.connectionLost])
            #expect(try await memory.entries(.root).map(\.size) == [UInt64(size)])
            #expect(try await memory.readAll(path("f")) == content)
        }
    }
}
