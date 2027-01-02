import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private func time(_ seconds: Int64, _ precision: Timestamp.Precision = .second) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: precision, zoneKnown: true)
}

/// A file of the server that was edited in the cache (transfers.md section 19).
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Transfer_UploadEditedFile {
    /// Of one size, so that only the date or the content tells them apart.
    private static let old = bytes(1000, seed: 1)
    private static let edited = bytes(1000, seed: 2)
    private static let foreign = bytes(1000, seed: 3)

    private let cache = InMemoryFileSystem(id: .local)
    private let server = InMemoryFileSystem(id: far)
    private let file: VFSPath
    private let baseline: Snapshot

    init() async throws {
        file = try path("file")
        try await cache.put(Self.edited, at: "copy")
        try await server.put(Self.old, at: "file")
        try await server.setAttributes(file, AttributeChanges(modified: time(1000)))
        baseline = Snapshot(try await server.stat(file, followSymlinks: false))
    }

    private func upload(
        _ policy: RemoteChangePolicy = .ask, baseline: Snapshot? = nil, to destination: (any FileSystem)? = nil,
        decision: ConflictDecision? = nil
    ) throws -> ItemCopySetup {
        var setup = ItemCopySetup(
            source: cache, try path("copy"), destination: destination ?? server, file)
        let operation = JobSpec.Operation.uploadEditedFile(
            cachedFile: "/copy", destination: Location(fileSystem: far, path: file),
            baseline: baseline ?? self.baseline, ifRemoteChanged: policy)
        setup.asks = { $0.operation = operation }
        if let decision { setup.details.conflict = .init(kind: .remoteChanged, decision: decision) }
        return setup
    }

    private func content() async throws -> Data? { try await server.content("file") }

    private func changeOnServer() async throws {
        try await server.put(Self.foreign, at: "file")
        try await server.setAttributes(file, AttributeChanges(modified: time(2000)))
    }

    private func expectQuestion(_ setup: ItemCopySetup, existing: Bool = true) async throws {
        let outcome = await #expect(throws: ConflictOutcome.self) { try await setup.run() }
        guard case .ask(.remoteChanged, let source?, let destination, _, _) = outcome else {
            Issue.record("\(String(describing: outcome))")
            return
        }
        #expect(source.size == 1000)
        #expect((destination != nil) == existing)
    }

    @Test(arguments: [RemoteChangePolicy.ask, .overwrite])
    func anUnchangedFileIsReplaced(policy: RemoteChangePolicy) async throws {
        let details = try await upload(policy).run()
        #expect(try await content() == Self.edited)
        let now = Snapshot(try await server.stat(file, followSymlinks: false))
        #expect(details.resultSnapshot == now, "The next baseline")
        #expect(now != baseline)
        #expect(try await server.tree().count == 1, "No temporary file is left")
    }

    @Test func aChangedFileIsAskedAbout() async throws {
        try await changeOnServer()
        try await expectQuestion(upload())
        #expect(try await content() == Self.foreign)
        #expect(try await server.tree().count == 1)
    }

    @Test func aFileThatIsGoneIsAskedAbout() async throws {
        try await server.remove(file)
        try await expectQuestion(upload(), existing: false)
        #expect(try await server.tree().isEmpty)
    }

    @Test(arguments: [false, true])
    func overwriteUploadsOverAChangedFile(isDecision: Bool) async throws {
        try await changeOnServer()
        _ = try await isDecision ? upload(decision: .replace).run() : upload(.overwrite).run()
        #expect(try await content() == Self.edited)
    }

    @Test(arguments: [false, true])
    func overwriteBringsBackAFileThatIsGone(isDecision: Bool) async throws {
        try await server.remove(file)
        _ = try await isDecision ? upload(decision: .replace).run() : upload(.overwrite).run()
        #expect(try await content() == Self.edited)
    }

    @Test func discardMineLeavesTheServerAlone() async throws {
        try await changeOnServer()
        await #expect(throws: ConflictOutcome.skip(warning: nil)) { try await upload(decision: .skip).run() }
        #expect(try await content() == Self.foreign)
    }

    /// The engine ended after the upload and before it had noted that.
    @Test func whatIsThereAlreadyIsNoConflict() async throws {
        try await server.put(Self.edited, at: "file")
        try await server.setAttributes(file, AttributeChanges(modified: time(2000)))
        let recording = RecordingFileSystem(server)
        let details = try await upload(to: recording).run()
        #expect(details.resultSnapshot == Snapshot(try await server.stat(file, followSymlinks: false)))
        #expect(details.sourceSnapshot?.size == 1000)
        #expect(recording.calls(.openWrite).isEmpty)
    }

    @Test(arguments: [0o600, 0o640, 0o755, 0o444] as [UInt16])
    func theFileKeepsItsPermissions(mode: UInt16) async throws {
        try await server.setAttributes(file, AttributeChanges(permissions: mode))
        _ = try await upload().run()
        #expect(try await server.stat(file, followSymlinks: false).permissions?.mode == mode)
        #expect(try await content() == Self.edited)
    }

    @Test func aFolderInItsPlaceIsNeverRemoved() async throws {
        try await server.remove(file)
        try await server.createDirectory(file)
        try await server.put(Self.foreign, at: "file/inside")
        for policy in [RemoteChangePolicy.ask, .overwrite] {
            await #expect(throws: VFSError.isADirectory(file)) { try await upload(policy).run() }
        }
        #expect(try await server.content("file/inside") == Self.foreign)
    }

    /// What one server says about a file at two times.
    @Test func theBaselineIsComparedAsExactlyAsTheServerTells() {
        func snapshot(_ size: UInt64?, _ modified: Timestamp?, _ etag: String? = nil) -> Snapshot {
            Snapshot(size: size, modified: modified, etag: etag)
        }
        let table: [(Snapshot, Snapshot, Bool)] = [
            (snapshot(1, time(60)), snapshot(1, time(60)), true),
            (snapshot(1, time(60)), snapshot(2, time(60)), false),
            (snapshot(1, time(60)), snapshot(1, time(61)), false),
            (snapshot(1, time(60)), snapshot(1, time(60), "a"), true),
            (snapshot(1, time(60), "a"), snapshot(1, time(60), "b"), false),
            (snapshot(1, nil, "a"), snapshot(1, nil, "a"), true),
            // Nothing proves it.
            (snapshot(1, nil), snapshot(1, nil), false),
            // A listing of `ls` tells the minute of a young file, and only the day of an old one.
            (snapshot(1, time(86_460, .minute)), snapshot(1, time(86_400, .day)), true),
            (snapshot(1, time(86_460, .minute)), snapshot(1, time(259_200, .day)), false),
        ]
        for (baseline, now, isSame) in table {
            #expect(baseline.isStill(now) == isSame, "\(baseline) \(now)")
        }
    }
}
