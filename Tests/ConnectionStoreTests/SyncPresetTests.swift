import ConnectionStore
import Foundation
import TestSupport
import Testing
import VFS

private let presetsFile = "sync-presets.json"

private func location(_ names: [Data], in fileSystem: FileSystemID = .local) throws -> Location {
    Location(fileSystem: fileSystem, path: try VFSPath(components: names.map { FileName(raw: $0) }))
}

private func preset(
    _ name: String, on server: ConnectionID = ConnectionID(), at sortIndex: Int = 0
) throws -> SyncPreset {
    SyncPreset(
        name: name,
        spec: SyncPreset.Spec(
            left: try location([Data("a".utf8)]),
            right: try location([Data("w".utf8)], in: .connection(server)),
            mode: .mirror, direction: .rightToLeft, compareBy: .checksum, exclude: ["*.tmp"], includeHidden: false,
            trashLocalDeletions: false, preserveModified: false),
        sortIndex: sortIndex)
}

private func names(_ contents: LibraryContents) -> [String] {
    contents.sortedSyncPresets.map(\.name)
}

@Suite(.tags(.unit, .app))
struct Unit_App_SyncPresets {
    private func withFolder(_ body: (Folder) async throws -> Void) async throws {
        let folder = Folder()
        defer { folder.remove() }
        try await body(folder)
    }

    @Test func presetsRoundTrip() async throws {
        try await withFolder { folder in
            let server = connection("s")
            let library = try folder.open()
            try await library.save(server)
            var onServer = try preset("Site", on: server.id)
            var local = try preset("Disk")
            // A name that is not UTF-8 has to come back byte for byte.
            local.spec.left = try location([Data([0x66, 0xFF])])
            local.spec.right = try location([Data("b".utf8)])
            local.spec.mode = .twoWay
            local.spec.direction = .leftToRight
            local.spec.compareBy = .sizeOnly
            local.spec.exclude = []
            local.spec.includeHidden = true
            try await library.save(onServer)
            try await library.save(local)
            onServer.sortIndex = 0
            local.sortIndex = 1

            let stored = try folder.open()
            #expect(await stored.contents.sortedSyncPresets == [onServer, local])
            #expect(await stored.syncPresetsProblem == nil)
            let path = await stored.contents.sortedSyncPresets.last?.spec.left.path
            #expect(path?.components.map(\.raw) == [Data([0x66, 0xFF])])
        }
    }

    @Test func editDeleteAndOrder() async throws {
        try await withFolder { folder in
            let library = try folder.open()
            var changes = await library.changes().makeAsyncIterator()
            _ = await changes.next()
            var a = try preset("a", at: 40)
            try await library.save(a)
            #expect(await changes.next().map(names) == ["a"])
            let b = try preset("b")
            try await library.save(b)
            try await library.save(try preset("c"))

            a.name = "a2"
            a.sortIndex = 99
            try await library.save(a)
            #expect(await library.contents.sortedSyncPresets.map(\.sortIndex) == [0, 1, 2])
            #expect(names(try await folder.open().contents) == ["a2", "b", "c"])

            try await library.deleteSyncPreset(b.id)
            let stored = try await folder.open().contents
            #expect(names(stored) == ["a2", "c"])
            #expect(stored.sortedSyncPresets.map(\.sortIndex) == [0, 1])
            #expect(await changes.next().map(names) == ["a2", "c"])
        }
    }

    @Test func aPresetWithoutANameIsRefused() async throws {
        try await withFolder { folder in
            let library = try folder.open()
            await #expect(throws: VFSError.self) { try await library.save(try preset("  ")) }
            #expect(!FileManager.default.fileExists(atPath: folder.url.path))
        }
    }

    @Test func eachChangeWritesOnlyItsOwnFile() async throws {
        try await withFolder { folder in
            let library = try folder.open()
            try await library.save(try preset("a"))
            #expect(try folder.files().keys.sorted() == [presetsFile])

            let server = connection("s")
            try await library.save(server)
            try await library.save(FavouriteFolder(name: "f", location: try location([])))
            let marker = Data("untouched".utf8)
            try folder.write("connections.json", marker)
            try folder.write("favourites.json", marker)
            try await library.save(try preset("b"))
            #expect(folder.data("connections.json") == marker)
            #expect(folder.data("favourites.json") == marker)

            try folder.write(presetsFile, marker)
            try await library.save(FavouriteFolder(name: "g", location: try location([])))
            #expect(folder.data("connections.json") == marker)
            try await library.save(connection("t"))
            #expect(folder.data(presetsFile) == marker)
        }
    }

    @Test func aWriteThatFailsChangesNothing() async throws {
        try await withFolder { folder in
            let library = try folder.open()
            try await library.save(try preset("a"))
            let before = await library.contents
            let files = try folder.files()[presetsFile]
            folder.hook.arm { _ in true }
            await #expect(throws: (any Error).self) { try await library.save(try preset("b")) }
            #expect(await library.contents == before)
            #expect(folder.data(presetsFile) == files)
        }
    }

    @Test func aMissingFileMeansNoPresets() async throws {
        try await withFolder { folder in
            let library = try folder.open()
            #expect(await library.contents.syncPresets.isEmpty)
            #expect(await library.syncPresetsProblem == nil)
            try await library.deleteSyncPreset(UUID())
            #expect(!FileManager.default.fileExists(atPath: folder.url.path))
        }
    }

    @Test(arguments: [
        ("{", StoreFileError.damaged),
        (#"{"schemaVersion":1,"content":[{}]}"#, .damaged),
        (#"{"schemaVersion":2,"content":{}}"#, .newerVersion(found: 2)),
    ])
    func aFileThatCannotBeUsedIsLeftAlone(text: String, problem: StoreFileError) async throws {
        try await withFolder { folder in
            let server = connection("s")
            let favourite = FavouriteFolder(name: "f", location: try location([]))
            let first = try folder.open()
            try await first.save(server)
            try await first.save(favourite)
            try folder.write(presetsFile, Data(text.utf8))

            let library = try folder.open()
            #expect(await library.syncPresetsProblem == problem)
            #expect(await library.contents.connections.map(\.name) == ["s"])
            #expect(await library.contents.favourites.map(\.name) == ["f"])
            #expect(await library.contents.syncPresets.isEmpty)
            await #expect(throws: problem) { try await library.save(try preset("a")) }
            await #expect(throws: problem) { try await library.deleteSyncPreset(UUID()) }
            // The rest can still be changed.
            try await library.save(connection("t"))
            try await library.deleteFavourite(favourite.id)
            #expect(folder.data(presetsFile) == Data(text.utf8))
        }
    }

    @Test func aPresetStaysWhenItsConnectionIsDeleted() async throws {
        try await withFolder { folder in
            let server = connection("s")
            let library = try folder.open()
            try await library.save(server)
            try await library.save(try preset("Site", on: server.id))
            try await library.deleteConnection(server.id)
            #expect(names(await library.contents) == ["Site"])
            #expect(names(try await folder.open().contents) == ["Site"])
        }
    }

    @Test func theFileHoldsNoSecretAndNothingOfTheConnection() async throws {
        try await withFolder { folder in
            var server = ConnectionSpec(name: "s", protocol: .sftp, host: "host.example.invalid")
            server.user = "someuser"
            var options = SFTPOptions()
            options.ssh.privateKeyPath = "~/keys/some_key"
            server.options = .sftp(options)
            let library = try folder.open()
            try await library.save(server)
            try await library.save(try preset("Site", on: server.id))

            let data = try #require(folder.data(presetsFile))
            let text = String(decoding: data, as: UTF8.self)
            for value in [server.host, "someuser", "some_key"] {
                #expect(!text.contains(value))
            }
            var keys: Set<String> = []
            func collect(_ value: Any) {
                if let object = value as? [String: Any] {
                    keys.formUnion(object.keys)
                    object.values.forEach(collect)
                } else if let array = value as? [Any] {
                    array.forEach(collect)
                }
            }
            collect(try JSONSerialization.jsonObject(with: data))
            #expect(
                keys == [
                    "schemaVersion", "content", "id", "name", "sortIndex", "spec", "left", "right", "mode",
                    "direction", "compareBy", "exclude", "includeHidden", "trashLocalDeletions", "preserveModified",
                    "fileSystem", "path", "components", "raw", "display", "local", "connection", "_0",
                ])
        }
    }
}
