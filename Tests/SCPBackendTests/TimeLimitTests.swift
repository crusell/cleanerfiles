import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend
@testable import SSHTransport

/// The server is silent or slow (protocols.md section 2.4).
@Suite(.tags(.unit, .ssh), .timeLimit(.minutes(1)))
struct Unit_SCP_TimeLimits {
    /// Each test gives the one that it expects, the others are too long for it.
    private static func limits(_ limit: WritableKeyPath<SCPTimeLimits, Duration>) -> SCPTimeLimits {
        var limits = SCPTimeLimits()
        for other in [\SCPTimeLimits.reply, \.dataStall, \.slowReply, \.lastAnswer, \.move] {
            limits[keyPath: other] = .seconds(600)
        }
        limits[keyPath: limit] = .milliseconds(100)
        return limits
    }

    private static func path(_ name: String) throws -> VFSPath { try VFSPath.root.appending(name) }

    /// The probe is answered, the next command never ends.
    private static func silentServer(
        _ limit: WritableKeyPath<SCPTimeLimits, Duration>
    ) async throws -> SCPFileSystem {
        var silent = ScriptedProvider.Reply()
        silent.hangs = true
        return try await SCPFileSystem.open(
            id: .local, on: ScriptedProvider([probeReply(), silent]), limits: limits(limit))
    }

    // MARK: Shell commands

    @Test func aSilentCommandTimesOut() async throws {
        let files = try await Self.silentServer(\.reply)
        await #expect(throws: VFSError.timedOut) { try await files.createDirectory(try Self.path("a")) }
    }

    @Test func aSilentProbeTimesOut() async throws {
        var silent = ScriptedProvider.Reply()
        silent.hangs = true
        await #expect(throws: VFSError.timedOut) {
            _ = try await SCPFileSystem.open(
                id: .local, on: ScriptedProvider([silent]), limits: Self.limits(\.reply))
        }
    }

    /// `ls` prints nothing before it has read the whole folder.
    @Test func aListingMayTakeLonger() async throws {
        let files = try await Self.silentServer(\.slowReply)
        await #expect(throws: VFSError.timedOut) { _ = try await files.entries(.root) }
    }

    @Test func aRemovalMayTakeLonger() async throws {
        let files = try await Self.silentServer(\.slowReply)
        await #expect(throws: VFSError.timedOut) { try await files.remove(try Self.path("a")) }
    }

    /// To another volume, `mv` copies the file before it answers.
    @Test func aRenameMayTakeVeryLong() async throws {
        #expect(SCPTimeLimits().move >= .seconds(3_600))
        let files = try await Self.silentServer(\.move)
        await #expect(throws: VFSError.timedOut) {
            try await files.rename(try Self.path("a"), to: try Self.path("b"), overwrite: false)
        }
    }

    // MARK: Files

    private enum Phase: CaseIterable { case marker, record, data, status, uploadHeader, write, lastAnswer }

    @Test(arguments: Phase.allCases) private func aSilentTransferTimesOut(_ phase: Phase) async throws {
        let marker = Data("0123456789abcdef0123456789abcdef".utf8)
        let begin: [SCPChannelDouble.Step] = [.send(marker + Data("\n".utf8))]
        let download = begin + [.expect("\0"), .send("C0644 3 f\n"), .expect("\0")]
        let upload = begin + [.send("\0"), .expect("C0644 3 f\n"), .send("\0")]
        let steps =
            switch phase {
            case .marker: [SCPChannelDouble.Step.send("noise")]
            case .record: Array(download.prefix(2))
            case .data: download
            case .status: download + [.send("abc")]
            case .uploadHeader: Array(upload.prefix(3))
            case .write, .lastAnswer: upload + [.expect("abc"), .expect("\0")]
            }
        let limit: WritableKeyPath<SCPTimeLimits, Duration> =
            switch phase {
            case .marker, .record, .uploadHeader: \.reply
            case .data, .status, .write: \.dataStall
            case .lastAnswer: \.lastAnswer
            }
        let header = "C0644 3 f\n".utf8.count
        let channel = SCPChannelDouble(steps, options: .init(blocksWritesAfter: phase == .write ? header : nil))
        await #expect(throws: VFSError.timedOut) {
            if [.marker, .record, .data, .status].contains(phase) {
                let source = try await SCPDownload.start(
                    try Self.path("f"), on: channel, startMarker: marker, limits: Self.limits(limit))
                while try await source.read(upTo: 3) != nil {}
            } else {
                let sink = try await SCPUpload.start(
                    SCPUploadHeader(WriteOptions(mode: .create, expectedSize: 3)), to: try Self.path("f"),
                    on: channel, startMarker: marker, limits: Self.limits(limit))
                try await sink.write(Data("abc".utf8))
                try await sink.finish()
            }
        }
        #expect(channel.closeCount == 1)
        #expect(channel.waiting == 0)
    }

    /// Takes longer than the limit, but never that long for one piece.
    @Test func aSlowTransferGoesOn() async throws {
        var limits = Self.limits(\.dataStall)
        limits.dataStall = .milliseconds(500)
        let size = 30 * (64 << 10)
        let upload = try await SCPUpload.start(
            SCPUploadHeader(WriteOptions(mode: .create, expectedSize: UInt64(size))), to: try Self.path("f"),
            on: SlowChannel(), startMarker: SlowChannel.marker, limits: limits)
        let time = try await ContinuousClock().measure { try await upload.write(Data(count: size)) }
        #expect(time > limits.dataStall)
    }

    // MARK: Abort

    /// The engine cancels the task of a transfer and then calls `abort()` in it.
    @Test func afterACancelTheRemovalHasLittleTime() async throws {
        var limits = Self.limits(\.abort)
        limits.slowReply = .seconds(5)
        var silent = ScriptedProvider.Reply()
        silent.hangs = true
        for isCancelledFirst in [true, false] {
            let provider = ScriptedProvider([probeReply(), silent])
            let files = try await SCPFileSystem.open(id: .local, on: provider, limits: limits)
            let time = await ContinuousClock().measure {
                let abort = Task {
                    if isCancelledFirst { withUnsafeCurrentTask { $0?.cancel() } }
                    await files.removeLeftover(.root)
                }
                try? await waitUntil { provider.isDone }
                abort.cancel()
                await abort.value
            }
            #expect(time < .seconds(2))
        }
    }

    /// For longer than after a cancel, but it holds up the next attempt.
    @Test func afterAFailureTheRemovalHasMoreTime() async throws {
        var limits = Self.limits(\.abort)
        limits.cleanUp = .milliseconds(1_200)
        var silent = ScriptedProvider.Reply()
        silent.hangs = true
        let files = try await SCPFileSystem.open(
            id: .local, on: ScriptedProvider([probeReply(), silent]), limits: limits)
        let time = await ContinuousClock().measure { await files.removeLeftover(.root) }
        #expect(time >= .seconds(1) && time < .seconds(5))
    }
}

/// Takes 30 ms for each write.
private struct SlowChannel: SSHChannel {
    static let marker = Data("0123456789abcdef0123456789abcdef".utf8)
    private let output = Recorder<Void>()

    func write(_ data: Data) async throws { try await Task.sleep(for: .milliseconds(30)) }
    func read(upTo count: Int) async throws -> Data? {
        defer { output.append(()) }
        return output.values.isEmpty ? Self.marker + Data("\n\0".utf8) : Data([0])
    }
    func readError() async -> Data { Data() }
    func close() async -> Int32 { 0 }
}
