import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import SFTPBackend

/// The cancellation latency of `testing.md` section 9. The pool of the engine keeps the session of a healthy transfer for
/// the next one; here it is closed when the job gives it back, so its process shows when that was. It is in this
/// target for the reason given at `Integration_Transfer_SFTPToS3`.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_Transfer_Cancellation {
    /// More than the buffers on the way hold.
    private static let content = SeededContent(seed: 51).bytes(at: 0, count: 64 * mebibyte)

    enum Condition: CaseIterable {
        case healthy, capped, blackholed, paused

        func begin(upload: Bool) async throws {
            switch self {
            case .healthy: break
            case .capped:
                try await addToxic(.bandwidth(kilobytesPerSecond: 512, upload ? .upstream : .downstream))
            case .blackholed: try await addToxic(.timeout(.zero, .downstream))
            case .paused: try await ComposeStack().pause(proxy)
            }
        }

        var isSilent: Bool { self == .blackholed || self == .paused }
    }

    @Test(arguments: Condition.allCases, [true, false])
    func aCancelEndsTheJobAndItsProcess(_ condition: Condition, upload: Bool) async throws {
        let (memory, sent, clients, begun) = (
            InMemoryFileSystem(), SentBytes(), Recorder<pid_t>(), Recorder<Void>()
        )
        try await withFaultFolder { folder in
            let remote = try folder.appending("f")
            if upload {
                try await memory.writeFile(try inMemory("f"), Self.content)
            } else {
                try await onTheServer { try await $0.writeFile(remote, Self.content) }
            }
            let sftp = try await SFTPSide.open()
            let journal = FileManager.default.temporaryDirectory.appendingPathComponent("fault-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: journal) }
            try await withCleanup {
                let hook = FaultyFileSystem.Fault.hook(.read, atBytes: UInt64(16 * mebibyte)) {
                    do { try await condition.begin(upload: upload) } catch { Issue.record(error) }
                    begun.append(())
                }
                let far = sftp.side(countingInto: sent, clients: clients)
                let near = TransferSide(
                    files: memory,
                    status: SessionStatus(
                        isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true,
                        canRemoveMany: false)
                ) { TransferSession(fileSystem: FaultyFileSystem(memory, faults: [hook])) {} }
                let hooked = TransferSide(files: far.files, status: far.status) {
                    let session = try await far.open()
                    return TransferSession(
                        fileSystem: FaultyFileSystem(session.fileSystem, faults: [hook]), close: session.close)
                }
                let transfers = try await Transfers.open(journal: journal, sides: [near, hooked])
                try await withCleanup {
                    let (here, there) = (
                        Location(fileSystem: memory.id, path: .root), Location(fileSystem: sftp.files.id, path: folder)
                    )
                    let source = upload ? here : there
                    let id = JobID()
                    try await transfers.submit(
                        JobSpec(
                            operation: .copy(
                                sources: [
                                    SourceRef(
                                        location: Location(
                                            fileSystem: source.fileSystem, path: try source.path.appending("f")))
                                ], destinationDirectory: upload ? there : here)), id: id)
                    try await waitUntil { !begun.values.isEmpty }
                    if condition.isSilent { try await waitForSilence(of: sent) }

                    let client = try #require(clients.values.first)
                    #expect(clients.values.count == 1)
                    #expect(kill(client, 0) == 0)
                    let start = ContinuousClock.now
                    try await transfers.cancel(id)
                    #expect(try await transfers.end(of: id, within: .seconds(20)) == .cancelled)
                    while kill(client, 0) == 0, ContinuousClock.now - start < .seconds(5) {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let time = ContinuousClock.now - start
                    print("Fault_Transfer_Cancellation: \(condition), upload \(upload): \(time)")
                    #expect(time < .seconds(1))
                } cleanup: {
                    // First, because the clean-up of the job needs the server.
                    try await removeFaults()
                    _ = await transfers.end()
                }
            } cleanup: {
                try await sftp.close()
            }
            if upload {
                try await onTheServer { files in
                    let names = try await files.entries(folder).map(\.name.display)
                    #expect(!names.contains("f"))
                }
            } else {
                #expect(try await !memory.entries(.root).contains { $0.name.display == "f" })
            }
        }
    }

    /// Nothing more goes out: the transfer waits for the server and not for the test.
    private func waitForSilence(of sent: SentBytes) async throws {
        try await withDeadline(.seconds(20)) {
            var last: UInt64
            repeat {
                last = sent.count
                try await Task.sleep(for: .milliseconds(500))
            } while sent.count != last
        }
    }
}
