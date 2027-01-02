import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

private func cachedFile(_ reply: Reply?) throws -> CachedFile {
    guard case .cachedFile(let file) = reply else { throw Client.Unexpected(reply: reply) }
    return file
}

/// `fetchToCache` and `removeFromCache` with the queue and a server in memory.
@Suite(.tags(.unit), .engineFixture, .timeLimit(.minutes(2)))
struct Unit_Engine_CacheRequests {
    private static let content = Data(repeating: 7, count: 300_000)

    private let fixture = EngineFixture.current!
    private let spec: ConnectionSpec
    private let server: InMemoryFileSystem
    /// What the reads of the server wait at.
    private let reads = Gate.opened

    init() {
        spec = ConnectionSpec(protocol: .sftp, host: "example.org")
        server = InMemoryFileSystem(id: .connection(spec.id))
    }

    private func location(_ name: String) -> Location {
        Location(fileSystem: .connection(spec.id), path: .named(name))
    }

    private func connect() async throws -> Client {
        let engine = fixture.makeEngine()
        engine.backends.register(.sftp) { [server, reads] _, _ in
            MemoryLink(
                files: FaultyFileSystem(server, faults: [.delay(.read, by: .zero)]) { _ in try await reads.wait() })
        }
        let client = Client(engine)
        client.post(.hello(fixture.hello()))
        try #require(await client.ask(.connect(spec, certificatePin: nil)) == .done)
        return client
    }

    private var cachedFiles: [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: "\(fixture.support)/cache/Remote")) ?? []
    }

    @Test func aFetchRunsAsTheJobOfItsRequestAndLeavesTheQueue() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()

        let request = client.post(.fetchToCache(location("a"), purpose: .preview))
        let file = try cachedFile(await request.reply)

        #expect(FileManager.default.contents(atPath: file.path) == Self.content)
        #expect(file.snapshot.size == UInt64(Self.content.count))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        #expect(!client.stateChanges.isEmpty)
        #expect(client.stateChanges.allSatisfy { $0.jobID == request.id && !$0.showInQueue })
        #expect(try await client.jobs().isEmpty)
    }

    @Test func aFetchForEditingIsShownInTheQueue() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()
        let request = client.post(.fetchToCache(location("a"), purpose: .edit))
        _ = try cachedFile(await request.reply)
        #expect(client.stateChanges.allSatisfy { $0.showInQueue })
        #expect(try await client.jobs().map(\.id) == [request.id])
    }

    @Test func aCancelledFetchLeavesNothing() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()
        reads.shut()
        let request = client.post(.fetchToCache(location("a"), purpose: .preview))
        try await waitUntil { reads.waiterCount > 0 }
        client.post(.cancelRequest(request.id))

        #expect(await request.reply == .failure(.cancelled))
        #expect(cachedFiles.isEmpty)
        #expect(try await client.jobs().isEmpty)
    }

    /// Edits the cached file of `name` and uploads it. Returns the job when it has ended or asks.
    private func upload(_ file: CachedFile, _ name: String, _ edited: Data, with client: Client) async throws -> Job {
        try edited.write(to: URL(filePath: file.path))
        let spec = JobSpec(
            operation: .uploadEditedFile(
                cachedFile: file.path, destination: location(name), baseline: file.snapshot, ifRemoteChanged: .ask),
            origin: .remoteEdit)
        guard case .jobID(let id) = await client.ask(.submit(spec)) else { throw VFSError.cancelled }
        try await waitUntil {
            client.stateChanges.contains {
                $0.jobID == id && ($0.state.isTerminal || $0.counters.pendingDecisions > 0)
            }
        }
        return try await client.job(id)
    }

    @Test func anUploadedEditIsNoLongerUnsent() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()
        let file = try cachedFile(await client.ask(.fetchToCache(location("a"), purpose: .edit)))
        let edited = Data("edited".utf8)
        let job = try await upload(file, "a", edited, with: client)
        #expect(job.state == .completed)
        #expect(job.counters.bytesTotal == 6)
        #expect(job.spec.conflictPolicy == .overwrite, "A changed file is the only question")
        #expect(try await server.readAll(.named("a")) == edited)
        guard case .jobItems(let page) = await client.ask(.jobItems(job.id, page: 0)) else { throw VFSError.cancelled }
        let snapshot = Snapshot(try await server.stat(.named("a"), followSymlinks: false))
        #expect(page.items.first?.resultSnapshot == snapshot)

        #expect(try cachedFile(await client.ask(.fetchToCache(location("a"), purpose: .edit))).snapshot == snapshot)
        #expect(
            await client.ask(.removeFromCache(location("a"), purpose: .edit, discardingChanges: false)) == .done)
        #expect(cachedFiles.isEmpty)
    }

    @Test func anEditThatMeetsAChangedFileStaysUnsent() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()
        let file = try cachedFile(await client.ask(.fetchToCache(location("a"), purpose: .edit)))
        try await server.writeFile(.named("a"), Data("foreign".utf8), options: WriteOptions(mode: .truncate))
        let edited = Data("edited".utf8)
        let job = try await upload(file, "a", edited, with: client)
        #expect(job.counters.pendingDecisions == 1)
        #expect(
            await client.ask(.removeFromCache(location("a"), purpose: .edit, discardingChanges: false)) == .done)
        #expect(FileManager.default.contents(atPath: file.path) == edited)
        guard case .jobItems(let asking) = await client.ask(.jobItems(job.id, page: 0)) else {
            throw VFSError.cancelled
        }
        let item = try #require(asking.items.first).id
        // By this the app knows that it was Discard Mine.
        #expect(
            await client.ask(
                .resolveConflict(ConflictResolution(jobID: job.id, itemID: item, decision: .skip, applyToAll: false)))
                == .done)
        try await waitUntil { client.stateChanges.contains { $0.jobID == job.id && $0.state.isTerminal } }
        guard case .jobItems(let page) = await client.ask(.jobItems(job.id, page: 0)) else { throw VFSError.cancelled }
        #expect(page.items.first?.state == .skipped)
        #expect(page.items.first?.conflict?.kind == .remoteChanged && page.items.first?.conflict?.decision == .skip)

        let new = try cachedFile(
            await client.ask(.fetchToCache(location("a"), purpose: .edit, discardingChanges: true)))
        #expect(new.path == file.path)
        #expect(FileManager.default.contents(atPath: file.path) == Data("foreign".utf8))
    }

    /// Try Again in the panel would write into the cache when nobody waits for the file.
    @Test func aFetchForEditingThatEndsEarlyLeavesTheQueue() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()
        reads.shut()
        let request = client.post(.fetchToCache(location("a"), purpose: .edit))
        try await waitUntil { reads.waiterCount > 0 }
        client.post(.cancelRequest(request.id))
        #expect(await request.reply == .failure(.cancelled))
        #expect(cachedFiles.isEmpty)
        #expect(try await client.jobs().isEmpty)
    }

    @Test func aFetchForEditingThatIsPausedGoesOn() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()
        reads.shut()
        let request = client.post(.fetchToCache(location("a"), purpose: .edit))
        try await waitUntil { reads.waiterCount > 0 }
        #expect(await client.ask(.pause(request.id)) == .done)
        try await waitUntil { client.stateChanges.last?.state == .paused }
        reads.open()
        #expect(await client.ask(.resume(request.id)) == .done)
        let file = try cachedFile(await request.reply)
        #expect(FileManager.default.contents(atPath: file.path) == Self.content)
    }

    @Test func aLinkGivesTheFileThatItPointsTo() async throws {
        try await server.writeFile(.named("a"), Self.content)
        try await server.createSymlink(at: .named("link"), target: "a")
        let client = try await connect()
        let file = try cachedFile(await client.ask(.fetchToCache(location("link"), purpose: .preview)))
        #expect(file.path.hasSuffix("/link"))
        #expect(FileManager.default.contents(atPath: file.path) == Self.content)
    }

    @Test func whatIsNoFileIsRefused() async throws {
        try await server.createDirectory(.named("folder"))
        let client = try await connect()
        for (name, error) in [
            ("folder", VFSError.isADirectory(.named("folder"))), ("missing", .notFound(.named("missing"))),
        ] {
            #expect(await client.ask(.fetchToCache(location(name), purpose: .preview)) == .failure(error))
        }
        #expect(cachedFiles.isEmpty)
    }

    @Test func aRemovalRemovesTheFile() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let client = try await connect()
        let file = try cachedFile(await client.ask(.fetchToCache(location("a"), purpose: .preview)))
        #expect(await client.ask(.removeFromCache(location("a"), purpose: .preview, discardingChanges: false)) == .done)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aCacheThatCannotBeWrittenIsReported() async throws {
        try await server.writeFile(.named("a"), Self.content)
        try Data().write(to: URL(filePath: "\(fixture.support)/cache"))
        let client = try await connect()
        guard case .failure(let error) = await client.ask(.fetchToCache(location("a"), purpose: .preview)) else {
            Issue.record("The fetch succeeded.")
            return
        }
        #expect(client.problems == [.cacheUnavailable(error)])
    }

    /// Nobody waits for it in the next process.
    @Test func aFetchOfAnEarlierEngineIsNotStartedAgain() async throws {
        try await server.writeFile(.named("a"), Self.content)
        let first = try await connect()
        reads.shut()
        let request = first.post(.fetchToCache(location("a"), purpose: .preview))
        try await waitUntil { reads.waiterCount > 0 }
        #expect(await first.ask(.prepareShutdown) == .done)
        guard case .failure = await request.reply else {
            Issue.record("The fetch succeeded.")
            return
        }

        let next = try await connect()
        #expect(try await next.jobs().isEmpty)
    }
}

private struct MemoryLink: BackendLink {
    let files: any FileSystem

    func connect(prompts: ConnectionPrompts) async throws {}
    func openSession() async throws -> BackendSession { BackendSession(fileSystem: files, close: {}) }
    func close() async {}
}

/// In this target for the reason given at `Integration_Transfer_LocalToSFTP`.
@Suite(.tags(.ssh), .engineFixture, .requires(.sshMain), .timeLimit(.minutes(2)))
struct Integration_Transfer_FetchToCache {
    private let fixture = EngineFixture.current!

    @Test func aFileIsFetchedOnceUntilItChanges() async throws {
        try await withSFTPPool { test in
            // A connection of its own beside the one of the harness.
            var spec = ConnectionSpec(protocol: .sftp, host: test.spec.host)
            (spec.port, spec.user, spec.options) = (test.spec.port, test.spec.user, test.spec.options)
            let id = spec.id
            let engine = fixture.makeEngine()
            engine.backends.register(.sftp) { [context = test.context] spec, _ in
                try BackendRegistry().makeLink(for: spec, context)
            }
            let client = Client(engine)
            client.post(.hello(fixture.hello()))
            try #require(await client.ask(.connect(spec, certificatePin: nil)) == .done)

            try await withCleanup {
                let path = try test.remoteFolder().appending("photo.jpg")
                let location = Location(fileSystem: .connection(spec.id), path: path)
                let content = Data(repeating: 1, count: 3 << 20)
                try await test.remote().writeFile(path, content)
                func fetch() async throws -> (file: CachedFile, isDownloaded: Bool) {
                    let request = client.post(.fetchToCache(location, purpose: .preview))
                    let file = try cachedFile(await request.reply)
                    return (file, client.stateChanges.contains { $0.jobID == request.id })
                }

                let (file, isDownloaded) = try await fetch()
                #expect(isDownloaded)
                let names = file.path.split(separator: "/").suffix(4)
                #expect(names.first == "Remote" && names.last == "photo.jpg")
                #expect(names.dropFirst().first.map(String.init) == spec.id.uuidString)
                #expect(names.dropLast().last?.count == 32)
                #expect(file.path.hasPrefix("\(fixture.support)/cache/Remote/"))
                #expect(FileManager.default.contents(atPath: file.path) == content)
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
                #expect(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)

                let second = try await fetch()
                #expect(!second.isDownloaded && second.file == file)

                let other = Data(repeating: 2, count: 1 << 20)
                try await test.remote().writeFile(path, other, options: WriteOptions(mode: .truncate))
                let third = try await fetch()
                #expect(third.isDownloaded && third.file.path == file.path && third.file != file)
                #expect(FileManager.default.contents(atPath: file.path) == other)
            } cleanup: {
                _ = await client.ask(.disconnect(id))
            }
        }
    }
}
