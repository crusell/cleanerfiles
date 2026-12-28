// Only debug builds have DebugConnection, and the Perf tier builds all tests in release (testing.md section 18).
#if DEBUG
    import EngineProtocol
    import Foundation
    import Testing
    import VFS

    struct Unit_Engine_DebugConnection {
        @Test(arguments: [0, 1, 2_500, 1_000_000])
        func specCarriesTheFileCount(fileCount: Int) {
            let id = ConnectionID()
            let spec = DebugConnection.spec(id: id, fileCount: fileCount)
            #expect(spec.id == id)
            #expect(DebugConnection.setup(of: spec) == DebugConnection.Setup(fileCount: fileCount))
        }

        @Test func specCarriesTheWholeSetup() {
            let setup = DebugConnection.Setup(
                fileCount: 3,
                tree: [
                    .file(Self.name("a file"), size: 5),
                    .directory(Self.name("folder"), [.symlink(Self.name("link"), target: "../a file")]),
                    .deniedDirectory(FileName(raw: Data([0x66, 0xFF]))),
                ],
                batchDelayMilliseconds: 50, isReadOnly: true, prompts: [.credential, .hostKey, .certificate],
                promptTimeoutMilliseconds: 300)
            let id = ConnectionID()
            let spec = DebugConnection.spec(id: id, setup)
            #expect(spec.id == id)
            #expect(DebugConnection.setup(of: spec) == setup)
        }

        @Test func anOrdinarySpecIsNoDebugConnection() {
            var spec = ConnectionSpec(protocol: .sftp, host: "example.com")
            spec.user = DebugConnection.spec(fileCount: 3).user
            #expect(DebugConnection.setup(of: spec) == nil)
        }

        @Test(arguments: ["3", "many", "{}", "", nil])
        func unreadableTextIsRefused(user: String?) {
            var spec = DebugConnection.spec(fileCount: 1)
            spec.user = user
            #expect(DebugConnection.setup(of: spec) == nil)
        }

        @Test(arguments: [
            DebugConnection.Setup(fileCount: -1), DebugConnection.Setup(fileCount: 1_000_001),
            DebugConnection.Setup(batchDelayMilliseconds: -1),
            DebugConnection.Setup(tree: [.file(name("a"), size: -1)]),
            DebugConnection.Setup(tree: [.directory(name("a"), [.file(name("b"), size: 16 * 1024 * 1024 + 1)])]),
        ])
        func valuesOutOfRangeAreRefused(setup: DebugConnection.Setup) {
            #expect(DebugConnection.setup(of: DebugConnection.spec(setup)) == nil)
        }

        @Test func fileNamesSortByIndex() {
            #expect(DebugConnection.fileName(0) == "file-000000")
            #expect(DebugConnection.fileName(999_999) == "file-999999")
        }

        // MARK: the probe bridge

        @Test func commandsSurviveOneLineOfJSON() throws {
            let location = Location(fileSystem: .connection(ConnectionID()), path: try VFSPath.root.appending("a\nb"))
            let calls: [ProbeCommand.Call] = [
                .connect(DebugConnection.spec(fileCount: 1)),
                .list(location),
                .stat(location, followSymlinks: true),
                .capabilities(location),
                .makeName(.local, "line\nbreak"),
                .openRead(location),
                .openWrite(location),
                .cancel(RequestID()),
            ]
            for call in calls {
                let command = ProbeCommand(id: RequestID(), call: call)
                #expect(try Self.throughOneLine(command) == command)
            }
        }

        @Test func answersSurviveOneLineOfJSON() throws {
            let entry = Entry(name: Self.name("a\nb"), kind: .file, size: 1, isHidden: false, backendSpecific: [:])
            let contents: [ProbeAnswer.Content] = [
                .batch([entry]), .reply(.done), .reply(.failure(.connectionLost)), .reply(.entry(entry)),
            ]
            for content in contents {
                let answer = ProbeAnswer(id: RequestID(), content: content)
                #expect(try Self.throughOneLine(answer) == answer)
            }
        }

        private static func name(_ text: String) -> FileName {
            FileName(raw: Data(text.utf8))
        }

        private static func throughOneLine<Value: Codable>(_ value: Value) throws -> Value {
            let data = try JSONEncoder().encode(value)
            #expect(!data.contains(UInt8(ascii: "\n")))
            return try JSONDecoder().decode(Value.self, from: data)
        }
    }
#endif
