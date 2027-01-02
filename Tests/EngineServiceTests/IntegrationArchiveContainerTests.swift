import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import EngineService

/// In this target for the reason given at `Integration_Transfer_LocalToSFTP`. `Unit_Engine_Archives` runs the same walk
/// with a server in memory.
@Suite(.tags(.ssh), .engineFixture, .requires(.sshMain), .timeLimit(.minutes(5)))
struct Integration_Archive_RemoteContainer: JobFixtures {
    let fixture = EngineFixture.current!

    @Test func anArchiveOnTheServerIsFetchedOnceAndListed() async throws {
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
                let path = try test.remoteFolder().appending("seed.7z")
                let container = Location(fileSystem: .connection(spec.id), path: path)
                try await expectArchiveOnServer(at: container, through: client) { content in
                    try await test.remote().writeFile(path, content, options: WriteOptions(mode: .truncate))
                }
            } cleanup: {
                _ = await client.ask(.disconnect(id))
            }
        }
    }
}

extension JobFixtures {
    /// What a client sees of an archive on a server. Nothing is at `container` yet, whose name is `seed.7z`, and
    /// `upload` writes its content. The client has had no job.
    func expectArchiveOnServer(
        at container: Location, through client: Client, upload: @Sendable (Data) async throws -> Void
    ) async throws {
        let archive = FileSystemID.archive(container: container)
        let root = Location(fileSystem: archive, path: .root)
        let folder = Location(fileSystem: archive, path: .named(SeedTree.namesDirectory))
        let nodes = SeedTree.nodes(symlinks: true)
        func names(in location: Location) async throws -> [String] {
            let request = client.post(.list(location, cursor: nil))
            let reply = await request.reply
            guard case .list = reply else { throw Client.Unexpected(reply: reply) }
            return client.events.flatMap { event -> [String] in
                guard case .listingBatch(let batch) = event, batch.requestID == request.id else { return [] }
                return batch.entries.map(\.name.display)
            }.sorted()
        }
        // Until the copy below, each job is a download.
        func jobCount() -> Int { Set(client.stateChanges.map(\.jobID)).count }

        let content = try Fixtures.data("archives/seed.7z")
        try await upload(content)
        #expect(try await names(in: root) == nodes.map(\.name.display).sorted())
        #expect(jobCount() == 1)

        let connection = try #require(container.fileSystem.connectionID)
        let cache = "\(fixture.support)/cache/Remote"
        let copies = try FileManager.default.subpathsOfDirectory(atPath: cache).filter { $0.hasSuffix("/seed.7z") }
        try #require(copies.count == 1)
        let components = copies[0].split(separator: "/").map(String.init)
        try #require(components.count == 3)
        #expect(components[0] == connection.uuidString)
        #expect(components[1].count == 32 && components[1].allSatisfy(\.isHexDigit))
        let copy = "\(cache)/\(copies[0])"
        #expect(FileManager.default.contents(atPath: copy) == content)
        let attributes = try FileManager.default.attributesOfItem(atPath: copy)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(getxattr(copy, "com.apple.quarantine", nil, 0, 0, 0) > 0)

        // It is open: a look at the server finds the same file.
        #expect(try await names(in: root) == nodes.map(\.name.display).sorted())
        #expect(try await names(in: folder) == SeedTree.specialNames.map(\.display).sorted())
        guard case .entry(let entry) = await client.ask(.stat(folder, followSymlinks: false)) else {
            Issue.record("No entry")
            return
        }
        #expect(entry.kind == .directory)
        #expect(jobCount() == 1)

        let node = try #require(nodes.first { $0.name.display == "size-262145" })
        guard case .file(let size, let seed) = node.content else {
            Issue.record("No file")
            return
        }
        let member = Location(fileSystem: archive, path: try VFSPath.root.appending(node.name))
        let reply = await client.ask(.fetchToCache(member, purpose: .preview))
        guard case .cachedFile(let file) = reply else { throw Client.Unexpected(reply: reply) }
        #expect(
            FileManager.default.contents(atPath: file.path)
                == SeededContent(seed: seed).bytes(at: 0, count: Int(size)))

        let destination = files.appending(path: "from archive")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let target = try location(destination)
        let job = try await client.submit(
            JobSpec(operation: .copy(sources: [SourceRef(location: folder)], destinationDirectory: target)))
        try await client.wait(for: job, .completed)
        let expected = InMemoryFileSystem()
        try await TreeBuilder.build(
            nodes.filter { $0.name.display == SeedTree.namesDirectory }, in: .root, on: expected)
        let local = try BackendRegistry().fileSystem(.local)
        #expect(try await local.contents(below: target.path) == expected.contents(below: .root))

        // Another archive, of another format, under the same name.
        try await upload(Fixtures.data("archives/encrypted-links.zip"))
        let before = jobCount()
        #expect(try await names(in: root) == ["file", "link"])
        #expect(jobCount() == before + 1)
        #expect(try await names(in: root) == ["file", "link"])
        #expect(jobCount() == before + 1)
    }
}
