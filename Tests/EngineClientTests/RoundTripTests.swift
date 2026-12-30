#if DEBUG
    import EngineProtocol
    import Foundation
    import TestSupport
    import Testing
    import VFS

    /// `EngineClient` and `RemoteFileSystem` in the probe against the real engine and its debug connection
    /// (docs/testing.md section 12).
    @Suite(.needsDebugBundle, .timeLimit(.minutes(10)))
    struct XPC_Engine_RoundTrip {
        @Test func aHundredThousandEntriesArriveInOrder() async throws {
            let run = try await ProbeRun.run(["list", "--files", "100000"], in: #require(DebugBundle.url))
            #expect(run.status == 0)
            #expect(run.lines.first == .init(kind: "stat", name: "file-000000"))
            #expect(
                run.lines("batch")
                    == (0..<100).map {
                        .init(kind: "batch", entries: 1_000, first: DebugConnection.fileName($0 * 1_000))
                    })
            #expect(run.lines.last == .init(kind: "list", batchCount: 100))
            #expect(run.lines.count == 102)
        }

        /// The listing has 100 batches, one every 50 ms, and the probe cancels it after two.
        @Test func aCancelledListingStopsInTheEngine() async throws {
            let run = try await ProbeRun.run(["cancel-list"], in: #require(DebugBundle.url))
            #expect(run.status == 0, "\(run.lines)")
            let line = try #require(run.lines.first)
            #expect(line.kind == "cancelled")
            // The stream ends without the engine. That the engine stops too is shown by the counter only.
            #expect(try #require(line.milliseconds) < 1_000)
            #expect(try #require(line.batchCount) >= 2)
            // The second reading is 1 s after the first: a listing that went on would add about 20. One batch can be
            // under way when the engine takes the first reading.
            let counter = try #require(line.counter)
            let later = try #require(line.counterLater)
            #expect(counter >= 2)
            #expect(later - counter <= 1)
            #expect(later < 100)
        }

        /// The profile of docs/testing.md section 4.2. Not in the list:
        /// - C10 to C22 are replaced by `openReadAndOpenWriteAreUnsupported`.
        /// - C32 needs `openRead` for the contents and is replaced by `namesKeepTheirBytes`.
        /// - C40 only builds paths and C46 only connects, so neither reaches the proxy.
        /// - C34 expects `readOnly` from each change, but the proxy refuses changes itself, with `unsupported`.
        /// - C41 creates files; `namesKeepTheirBytes` has the part about `makeName`.
        /// - The rest, C36 included, need `openRead`, `openWrite` or a change, which the app makes as jobs.
        @Test func theProxyPassesItsConformanceProfile() async throws {
            let ids = (1...9).map { "C0\($0)" } + ["C31", "C35", "C38", "C39"]
            try await withProxy { proxy in
                let subject = ConformanceSubject(
                    name: "RemoteFileSystem", id: proxy.id, scratch: try VFSPath.root.appending("scratch"),
                    seed: try Self.seed, deniedDirectory: try VFSPath.root.appending("denied"),
                    connect: { proxy })
                for id in ids {
                    let check = try #require(Conformance.checks.first { $0.id == id })
                    let outcome = await check.verify(subject)
                    #expect(outcome == .passed, "\(id)")
                }
            }
        }

        @Test func openReadAndOpenWriteAreUnsupported() async throws {
            try await withProxy { proxy in
                let file = try Self.seed.appending("size-1")
                #expect(try await proxy.stat(file, followSymlinks: false).kind == .file)
                await #expect(throws: VFSError.unsupported(operation: "openRead")) {
                    _ = try await proxy.openRead(file, offset: 0)
                }
                await #expect(throws: VFSError.unsupported(operation: "openWrite")) {
                    _ = try await proxy.openWrite(file, options: WriteOptions(mode: .truncate))
                }
            }
        }

        @Test func namesKeepTheirBytes() async throws {
            let names = SeedTree.specialNames
            try await withProxy { proxy in
                let directory = try Self.seed.appending(SeedTree.namesDirectory)
                let listed = try await proxy.entries(directory).map(\.name.raw)
                #expect(listed.count == names.count)
                #expect(Set(listed) == Set(names.map(\.raw)))

                for name in names {
                    let entry = try await proxy.stat(directory.appending(name), followSymlinks: false)
                    #expect(entry.name.raw == name.raw, "stat of \(name.display)")
                    #expect(try await proxy.makeName(name.display).raw == name.raw, "makeName of \(name.display)")
                }
                for text in ["", ".", "..", "a/b", "a\0b"] {
                    // The case only, because VFSError makes control characters visible when it is encoded.
                    await #expect {
                        try await proxy.makeName(text)
                    } throws: { error in
                        if case VFSError.nameInvalid = error { true } else { false }
                    }
                }
            }
        }

        @Test func aSubmittedCopyIsIdentical() async throws {
            try await TransferTrees.withFolder { folder in
                let source = folder.appending(path: "source")
                let destination = folder.appending(path: "destination")
                try await onDedicatedThread {
                    let names = source.path + "/nested/deeper/names"
                    for path in [
                        source.path, source.path + "/empty folder", source.path + "/nested",
                        source.path + "/nested/deeper", names, destination.path,
                    ] { try TransferTrees.makeFolder(path) }
                    let content = SeededContent(seed: 4)
                    try TransferTrees.write(Data(), to: source.path + "/empty")
                    try TransferTrees.write(content.bytes(at: 0, count: 5 << 20 | 1), to: source.path + "/nested/large")
                    for (index, name) in SeedTree.specialNames.enumerated() {
                        try TransferTrees.write(
                            content.bytes(at: UInt64(index) * 100, count: 100), to: "\(names)/\(name.display)")
                    }
                }
                let run = try await TransferGate.shared.run(
                    ["submit", "--source", source.path, "--destination", destination.path],
                    in: #require(DebugBundle.url))
                #expect(run.status == 0, "\(run.lines)")
                #expect(run.lines("finished").map(\.state) == ["completed"], "\(run.lines)")
                #expect(run.lines("jobStateChanged").last?.state == "completed", "\(run.lines)")
                let copy = destination.appending(path: "source")
                #expect(try await onDedicatedThread { try TransferTrees.differences(source, copy) } == [])
            }
        }

        // MARK: Helpers

        private static var seed: VFSPath { get throws { try VFSPath.root.appending("seed") } }

        /// Gives the proxy of a new read-only debug connection that holds the seed tree.
        private func withProxy(_ body: (ProbeFileSystem) async throws -> Void) async throws {
            let spec = DebugConnection.spec(
                .init(
                    tree: [
                        .directory(Self.name("seed"), SeedTree.nodes(symlinks: true).map(Self.debugNode)),
                        .directory(Self.name("scratch"), []),
                        .deniedDirectory(Self.name("denied")),
                    ],
                    isReadOnly: true))
            try await ProbeSession.run(in: #require(DebugBundle.url)) { session in
                #expect(try await session.send(.connect(spec)) == .done)
                try await body(ProbeFileSystem(id: .connection(spec.id), session: session))
            }
        }

        private static func name(_ text: String) -> FileName {
            FileName(raw: Data(text.utf8))
        }

        private static func debugNode(_ node: TreeNode) -> DebugConnection.Node {
            switch node.content {
            case .file(let size, seed: _): .file(node.name, size: Int(size))
            case .directory(let children): .directory(node.name, children.map(debugNode))
            case .symlink(let target): .symlink(node.name, target: target)
            }
        }
    }
#endif
