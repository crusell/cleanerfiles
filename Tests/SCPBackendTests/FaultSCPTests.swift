import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SCPBackend

/// F05 of `testing.md` section 8.2: the connection breaks in a transfer, and nothing of it can be continued.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.sshNoSFTP), .faultReset,
    .serverEvidence("sshd-nosftp"))
struct Fault_SCP_Reset {
    @Test(arguments: [true, false]) func theTransferStartsAnew(upload: Bool) async throws {
        try await withFaultFolder { folder in
            let content = SeededContent(seed: 61).bytes(at: 0, count: 32 * mebibyte)
            let copy = FaultedCopy(folder: folder, bytes: UInt64(12 * mebibyte)) {
                try await addToxic(.resetPeer(upload ? .upstream : .downstream))
            }
            let remote = try folder.appending("f")
            if upload {
                try await copy.memory.writeFile(try inMemory("f"), content)
            } else {
                try await withSCPFileSystem(on: .sshNoSFTP) {
                    try await $0.writeFile(
                        remote, content, options: WriteOptions(mode: .create, expectedSize: UInt64(content.count)))
                }
            }
            #expect(try await copy.run(upload: upload) == .completed)

            // One failure, after which nothing had the final name.
            #expect(copy.names.values.count == 2)
            #expect(copy.names.values.allSatisfy { Set($0).isSubset(of: [".f.cfmpart"]) }, "\(copy.names.values)")
            // Both times from the first byte.
            let calls = copy.calls.values
            #expect(calls.count == 2)
            #expect(calls.allSatisfy { upload ? $0.mode == .create : $0.offset == 0 }, "\(calls)")
            // Apart, because a failed expectation would print the content.
            try await withSCPFileSystem(on: .sshNoSFTP) { files in
                let there: any FileSystem = upload ? files : copy.memory
                let place = upload ? folder : VFSPath.root
                let isSame = try await there.readAll(try place.appending("f")) == content
                #expect(isSame)
                #expect(try await there.entries(place).map(\.name.display) == ["f"])
            }
        }
    }
}

/// F06 of `testing.md` section 8.2: the connection is open and nothing comes.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.sshNoSFTP), .faultReset,
    .serverEvidence("sshd-nosftp"))
struct Fault_SCP_Blackhole {
    /// More than the buffers on the way hold.
    private static let content = SeededContent(seed: 62).bytes(at: 0, count: 32 * mebibyte)
    private static let options = WriteOptions(mode: .create, expectedSize: UInt64(content.count))

    private func silence() async throws { try await addToxic(.timeout(.zero, .downstream)) }

    private func expectTimeOut(_ limit: Duration, _ body: () async throws -> Void) async {
        let time = await ContinuousClock().measure { await #expect(throws: VFSError.timedOut) { try await body() } }
        #expect(time >= limit - .milliseconds(100) && time <= limit + .seconds(1))
    }

    private func expectEndsWithinASecond(_ task: Task<Void, any Error>) async {
        let time = await ContinuousClock().measure {
            task.cancel()
            await #expect(throws: VFSError.cancelled) { try await task.value }
        }
        print("Fault_SCP_Blackhole: cancelled after \(time)")
        #expect(time < .seconds(1))
    }

    @Test func aSilentCommand() async throws {
        try await withSCPFileSystem(on: .sshNoSFTP, limits: faultLimits) { files in
            try await silence()
            await expectTimeOut(FaultTimeouts.reply) { _ = try await files.stat(files.home, followSymlinks: false) }
        }
    }

    @Test func aCancelEndsTheWaitForACommand() async throws {
        try await withSCPFileSystem(on: .sshNoSFTP) { files in
            try await silence()
            let request = Task { _ = try await files.stat(files.home, followSymlinks: false) }
            try await Task.sleep(for: .milliseconds(500))
            await expectEndsWithinASecond(request)
        }
    }

    @Test func theMiddleOfADownload() async throws {
        try await withFaultFolder { folder in
            try await withSCPFileSystem(on: .sshNoSFTP, limits: faultLimits) { files in
                let file = try folder.appending("f")
                try await files.writeFile(file, Self.content, options: Self.options)
                let source = try await files.openRead(file, offset: 0)
                _ = try await source.read(upTo: 1)
                try await silence()
                await expectTimeOut(FaultTimeouts.dataStall) { while try await source.read(upTo: mebibyte) != nil {} }
                await source.close()
            }
        }
    }

    @Test func theMiddleOfAnUpload() async throws {
        try await withFaultFolder { folder in
            try await withSCPFileSystem(on: .sshNoSFTP, limits: faultLimits) { files in
                let sink = try await files.openWrite(try folder.appending("f"), options: Self.options)
                try await sink.write(Self.content.prefix(mebibyte))
                try await silence()
                // `ssh` still takes some of it, and each piece that it takes starts the limit anew.
                await #expect(throws: VFSError.timedOut) { try await sink.write(Self.content.dropFirst(mebibyte)) }
                await sink.abort()
            }
        }
    }

    /// What the engine does with a cancelled transfer: it aborts in the task that it has cancelled.
    @Test func aCancelEndsAnUploadAndItsCleanUp() async throws {
        try await withFaultFolder { folder in
            try await withSCPFileSystem(on: .sshNoSFTP) { files in
                let sink = try await files.openWrite(try folder.appending("f"), options: Self.options)
                try await sink.write(Self.content.prefix(mebibyte))
                try await silence()
                let upload = Task {
                    do {
                        try await sink.write(Self.content.dropFirst(mebibyte))
                    } catch {
                        await sink.abort()
                        throw error
                    }
                }
                // Until the buffers are full.
                try await Task.sleep(for: .seconds(1))
                await expectEndsWithinASecond(upload)
            }
        }
    }
}
