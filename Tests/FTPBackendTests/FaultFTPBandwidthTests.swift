import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import FTPBackend

private let mebibyte = 1 << 20
/// What toxiproxy calls 512 KB/s, in bytes per second.
private let rate = 512

/// F02 of `testing.md` section 8.2, and what `M5-T06` has left open about a slow link.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .faultReset,
    .serverEvidence("vsftpd-tls12"))
struct Fault_FTP_Bandwidth {
    private static let content = SeededContent(seed: 45).bytes(at: 0, count: 24 * mebibyte)

    /// The reported speed is that of the bytes that the system has taken. The buffers on the way take up to about
    /// 10 MiB of an upload at once and then 1 to 2 MiB every few seconds, so one value of the mean of 5 s can be far
    /// from the cap (seen: 262,144 to 891,289 B/s). The bytes over time from one step to a later one keep to it.
    @Test(arguments: [false, true]) func aCappedTransferKeepsToTheCap(isUpload: Bool) async throws {
        let content = Self.content.prefix((isUpload ? 24 : 12) * mebibyte)
        var limits = faultLimits
        // The final reply comes when the buffers on the way have drained, which takes their size divided by the rate: a
        // few seconds here, and more on a loaded Mac. The 2 s of the other suites would meet the limit of a reply
        // instead, which `aSlowLinkCanOutlastTheReply` is about. An upload also waits that long between two portions
        // that the system takes, so the 2 s of the data stall would end it.
        limits.reply = .seconds(60)
        limits.dataStall = .seconds(60)
        let injected = limits
        try await withFaultFolder(on: .main) { files, folder in
            let memory = InMemoryFileSystem()
            if isUpload {
                try await memory.writeFile(path("f"), Data(content))
            } else {
                try await FaultedServer.main.outside {
                    try await $0.writeFile(folder.appending("f"), Data(content))
                }
            }
            try await FaultedServer.main.addToData(
                .bandwidth(kilobytesPerSecond: rate, isUpload ? .upstream : .downstream))
            let events = Recorder<(at: ContinuousClock.Instant, progress: JobProgress)>()
            let (source, target) =
                isUpload
                ? (Location(fileSystem: memory.id, path: .root), Location(fileSystem: files.id, path: folder))
                : (Location(fileSystem: files.id, path: folder), Location(fileSystem: memory.id, path: .root))
            let performer = DataPathPerformer()
            let (job, _) = try await copyByTheQueue(
                "f", from: source, to: target,
                sessions: FTPQueueSessions(
                    memory: memory, ftp: files.id,
                    connect: { try await FaultedServer.main.connect(limits: injected, id: $0) }),
                performer: performer
            ) {
                if case .jobProgress(let progress) = $0 { events.append((.now, progress)) }
            }
            #expect(job.state == .completed)
            #expect(performer.errors.values.isEmpty, "\(performer.errors.values)")
            if isUpload {
                try await FaultedServer.main.outside {
                    let stored = try await $0.readAll(folder.appending("f"))
                    #expect(stored == content)
                }
            } else {
                #expect(try await memory.readAll(path("f")) == content)
            }

            let all = events.values
            let started = try #require(all.first { $0.progress.bytesDone > 0 }).at
            let running = all.filter { $0.progress.bytesDone < $0.progress.bytesTotal }
            // After 5 s, and 2 s more for the first buffers, which are full at once.
            let steady = running.filter { $0.at - started >= .seconds(7) }
            let speeds = steady.compactMap(\.progress.bytesPerSecond)
            // The events at which bytes were added: between two of them no part of a step is counted.
            let steps = zip(steady, steady.dropFirst()).filter { $0.progress.bytesDone < $1.progress.bytesDone }
                .map(\.1)
            let first = try #require(steps.first)
            let last = try #require(steps.last)
            #expect(last.at - first.at >= .seconds(5))
            let mean = Double(last.progress.bytesDone - first.progress.bytesDone) / ((last.at - first.at) / .seconds(1))
            let cap = Double(rate * 1_000)
            let lowest = try #require(speeds.min())
            let highest = try #require(speeds.max())
            print(
                "F02 \(isUpload ? "upload" : "download"): reported \(Int(lowest)) to \(Int(highest)) B/s, "
                    + "\(Int(mean)) B/s over \(last.at - first.at), \(all.count) events in \(all.last!.at - all[0].at)")
            #expect(speeds.count == steady.count)
            if !isUpload { #expect(lowest >= 0.8 * cap && highest <= 1.2 * cap) }
            #expect(mean >= 0.8 * cap && mean <= 1.2 * cap, "\(mean)")
            // At most 10 per second: eleven of them never come within 0.9 s, which allows for the delivery to jitter.
            for (early, late) in zip(all, all.dropFirst(10)) {
                #expect(late.at - early.at >= .milliseconds(900))
            }
        }
    }

    /// The note of `M5-T06`: the wait for the final reply begins when the kernel has taken the last write. On a slow
    /// link much of the file is then still on its way, so a good upload can end with `timedOut`. The queue goes on
    /// where the server is. The link gets fast again here. While it stays slow, each run that gives up leaves a session
    /// of vsftpd that still receives, and with four passive ports the fourth run gets `500 OOPS` twice.
    @Test func aSlowLinkCanOutlastTheReply() async throws {
        let content = Data(Self.content.prefix(4 * mebibyte))
        try await withFaultFolder(on: .main) { files, folder in
            let memory = InMemoryFileSystem()
            try await memory.writeFile(path("f"), content)
            let stored = Recorder<UInt64>()
            let copy = FaultedCopy(
                memory: memory, ftp: files.id, server: .main, folder: folder,
                onOpen: { try await FaultedServer.main.addToData(.bandwidth(kilobytesPerSecond: rate, .upstream)) },
                // The link gets fast again, and the server gets what was on its way.
                afterFailure: {
                    try await Toxiproxy.current?.reset()
                    try await FaultedServer.main.outside {
                        stored.append(try await $0.entries(folder).first?.size ?? 0)
                    }
                })
            let began = ContinuousClock.now
            let result = try await copy.run(fromMemory: true, size: UInt64(content.count))
            let sizes = stored.values
            print(
                "M5-T06 slow upstream: state \(result.state), errors \(result.errors), "
                    + "failed after \(result.failures.map { $0 - began }), stored \(sizes) of \(content.count), "
                    + "blocks \(result.blocks)")
            #expect(result.state == .completed)
            #expect(result.errors == [.timedOut])
            // From the start again it would be twice as many.
            #expect(result.blocks <= content.count / Int(FaultedCopy.block) + 4)
            try await FaultedServer.main.outside { outside async throws in
                let there = try await outside.readAll(folder.appending("f"))
                #expect(there == content)
                let names = try await outside.entries(folder).map(\.name.display)
                #expect(names == ["f"])
            }
        }
    }

    /// The other note of `M5-T06`: a server that sends two final replies after a transfer that was given up would put
    /// the session out of step. vsftpd sends one.
    @Test(arguments: [FaultedServer.main, .mainTLS])
    func anAbortedUploadLeavesTheSessionInStep(server: FaultedServer) async throws {
        try await withFaultFolder(on: server) { files, folder in
            let session = files.session
            try await server.addToData(.bandwidth(kilobytesPerSecond: rate, .upstream))
            let name = try folder.appending("aborted")
            let sink = try await session.upload("STOR", name.components.flatMap { [0x2F] + $0.raw })
            try await sink.write(Self.content.prefix(mebibyte))
            // Or the data on its way would take longer than the limit for the reply to a transfer that was given up.
            try await Toxiproxy.current?.reset()
            await sink.abort()
            // A second final reply would be taken for the reply to one of these.
            for _ in 1...5 {
                try await expectInStep(session)
                #expect(try await session.command(CommandLine("NOOP")).code == 200)
            }
            let replies = try await replies(toAbort: name, on: server)
            print("M5-T06 abort over \(server.secure.rawValue): \(replies)")
            #expect(replies.count == 1, "\(replies)")
        }
    }

    /// The final replies of vsftpd from the `STOR` of `file` to the first `PWD` after it, by its log.
    private func replies(toAbort file: VFSPath, on server: FaultedServer) async throws -> [String] {
        let marker = try #require(file.parent?.components.last).display
        let found = Recorder<[String]>()
        try await waitUntil {
            var session: Substring?
            var replies: [String] = []
            let log = try await ComposeStack().logs(server.service, lines: 2_000)
            for line in log.split(whereSeparator: \.isNewline) {
                guard let pid = line.firstMatch(of: /\[pid (\d+)\]/)?.output.1 else { continue }
                if session == nil, line.contains("FTP command:"), line.contains("\"STOR "), line.contains(marker) {
                    session = pid
                } else if pid == session {
                    if line.contains("\"PWD\"") {
                        found.append(replies)
                        return true
                    }
                    if line.contains("FTP response:"), let text = line.firstMatch(of: /", "([2-5]\d\d.*)"$/)?.output.1 {
                        replies.append(String(text))
                    }
                }
            }
            return false
        }
        return try #require(found.values.first)
    }
}
