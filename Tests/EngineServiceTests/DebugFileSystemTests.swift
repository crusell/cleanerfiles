// Only debug builds have DebugConnection, and the Perf tier builds all tests in release (testing.md section 18).
#if DEBUG
    import EngineProtocol
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import EngineService

    @Suite(.tags(.unit), .timeLimit(.minutes(1)))
    struct Unit_Engine_DebugFileSystem {
        @Test func theTreeHasEveryKindOfNode() async throws {
            let fileSystem = try await connect(
                DebugConnection.Setup(
                    fileCount: 2,
                    tree: [
                        .directory(
                            Self.name("folder"),
                            [
                                .file(Self.name("five bytes"), size: 5),
                                .symlink(Self.name("link"), target: "five bytes"),
                                .directory(Self.name("empty"), []),
                            ]),
                        .deniedDirectory(Self.name("secret")),
                    ]))

            let root = try await fileSystem.entries(.root)
            #expect(
                root.map(\.name.display).sorted() == [
                    DebugConnection.fileName(0), DebugConnection.fileName(1), "folder", "secret",
                ])
            #expect(root.filter { $0.kind == .directory }.map(\.name.display).sorted() == ["folder", "secret"])

            let folder = try VFSPath.root.appending("folder")
            #expect(
                try await fileSystem.entries(folder).map(\.name.display).sorted() == ["empty", "five bytes", "link"])
            let file = try await fileSystem.stat(folder.appending("five bytes"), followSymlinks: false)
            #expect(file.kind == .file)
            #expect(file.size == 5)
            let link = try folder.appending("link")
            #expect(try await fileSystem.stat(link, followSymlinks: false).symlinkTarget == "five bytes")
            #expect(try await fileSystem.stat(link, followSymlinks: true).size == 5)
            let source = try await fileSystem.openRead(link, offset: 0)
            #expect(try await source.read(upTo: 100) == Data(count: 5))
        }

        @Test func aReadOnlyConnectionIsFilledAndRefusesChanges() async throws {
            let fileSystem = try await connect(DebugConnection.Setup(fileCount: 1, isReadOnly: true))

            #expect(try await fileSystem.capabilities(at: .root).readOnly)
            #expect(try await fileSystem.entries(.root).count == 1)
            await #expect(throws: VFSError.readOnly) {
                try await fileSystem.createDirectory(VFSPath.root.appending("new"))
            }
        }

        @Test func aDeniedDirectoryCannotBeListed() async throws {
            let fileSystem = try await connect(DebugConnection.Setup(tree: [.deniedDirectory(Self.name("secret"))]))
            let secret = try VFSPath.root.appending("secret")

            #expect(try await fileSystem.stat(secret, followSymlinks: false).kind == .directory)
            await #expect(throws: VFSError.permissionDenied(secret)) {
                try await fileSystem.entries(secret)
            }
        }

        /// A call that the wrapper does not forward would fall back to "unsupported".
        @Test func theOptionalOperationsReachTheTree() async throws {
            let fileSystem = try await connect(DebugConnection.Setup(fileCount: 1))
            let file = try VFSPath.root.appending(DebugConnection.fileName(0))
            let copy = try VFSPath.root.appending("copy")

            try await fileSystem.copyWithinFileSystem(file, to: copy, progress: nil)
            _ = try await fileSystem.checksum(copy, algorithm: .sha256)
            _ = try await fileSystem.freeSpace(at: .root)
            _ = try await fileSystem.resumableWriteOffset(copy, uploadID: "id")
            // The strict tree in memory refuses the wrong kind; the default would remove the file.
            await #expect(throws: VFSError.notADirectory(copy)) {
                try await fileSystem.remove(copy, isDirectory: true)
            }
            _ = try await fileSystem.trash(copy)
            try await fileSystem.createSymlink(at: copy, target: "nowhere")
            #expect(try await fileSystem.removeMany([copy]) == [:])
        }

        @Test func theTreeOutlivesAReconnection() async throws {
            let spec = DebugConnection.spec(DebugConnection.Setup(fileCount: 1))
            let link = try BackendRegistry().makeLink(for: spec, BackendContext())
            await #expect(throws: VFSError.connectionLost) { try await link.openSession() }
            try await link.connect(prompts: Self.prompts(spec.id))
            let new = try VFSPath.root.appending("new")
            try await link.openSession().fileSystem.createDirectory(new)

            try await link.connect(prompts: Self.prompts(spec.id))

            #expect(try await link.openSession().fileSystem.stat(new, followSymlinks: false).kind == .directory)
        }

        // MARK: the batch counter

        @Test func theCounterHasTheNumberOfBatchesOfAllListings() async throws {
            let fileSystem = try await connect(DebugConnection.Setup(fileCount: 2_500))
            #expect(try await batchCount(of: fileSystem) == 0)

            var batches: [Int] = []
            for try await batch in fileSystem.list(.root) {
                batches.append(batch.count)
                #expect(!batch.contains { $0.name.display == DebugConnection.batchCounterName })
            }

            #expect(batches == [1_000, 1_000, 500])
            #expect(try await batchCount(of: fileSystem) == 3)
            _ = try await fileSystem.entries(.root)
            #expect(try await batchCount(of: fileSystem) == 6)
        }

        @Test func theCounterStopsWhenADelayedListingIsCancelled() async throws {
            let fileSystem = try await connect(
                DebugConnection.Setup(fileCount: 20_000, batchDelayMilliseconds: 50))
            let (arrived, sink) = AsyncStream.makeStream(of: Void.self)
            let listing = Task {
                for try await _ in fileSystem.list(.root) { sink.yield() }
            }
            _ = await arrived.first { true }

            listing.cancel()
            let first = try await batchCount(of: fileSystem)
            try await Task.sleep(for: .milliseconds(300))  // a listing that went on would add about 6
            let second = try await batchCount(of: fileSystem)

            _ = await listing.result
            #expect(second - first <= 1)
            #expect(second < 20)
        }

        // MARK: helpers

        private static func name(_ text: String) -> FileName {
            FileName(raw: Data(text.utf8))
        }

        private func connect(_ setup: DebugConnection.Setup) async throws -> any FileSystem {
            let spec = DebugConnection.spec(setup)
            let link = try BackendRegistry().makeLink(for: spec, BackendContext())
            try await link.connect(prompts: Self.prompts(spec.id))
            return try await link.openSession().fileSystem
        }

        private static func prompts(_ id: ConnectionID) -> ConnectionPrompts {
            ConnectionPrompts(
                connection: id, broker: PromptBroker(transport: AppDouble()), isReconnection: false,
                sendNotice: { _ in })
        }

        private func batchCount(of fileSystem: any FileSystem) async throws -> UInt64 {
            let counter = try VFSPath.root.appending(DebugConnection.batchCounterName)
            return try #require(try await fileSystem.stat(counter, followSymlinks: false).size)
        }
    }
#endif
