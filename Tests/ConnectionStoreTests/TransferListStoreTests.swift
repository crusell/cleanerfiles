import Foundation
import TestSupport
import Testing
import VFS

@testable import ConnectionStore

private func location(_ names: String..., in fileSystem: FileSystemID = .local) throws -> Location {
    Location(
        fileSystem: fileSystem, path: try VFSPath(components: names.map { FileName(raw: Data($0.utf8)) }))
}

@Suite(.tags(.unit, .app))
struct Unit_App_TransferListStore {
    private static let file = "transfer-lists.json"

    private func lists() throws -> TransferListContent {
        let server = FileSystemID.connection(UUID())
        // A name that is not UTF-8 has to come back byte for byte.
        let odd = try VFSPath(components: [FileName(raw: Data([0x66, 0xFF]))])
        return TransferListContent(
            prepared: PreparedTransfers(
                entries: [
                    PreparedTransfer(
                        operation: .copy, source: try location("a", "x"), destination: try location("w", in: server)),
                    PreparedTransfer(
                        operation: .move, source: Location(fileSystem: .local, path: odd),
                        destination: try location("b")),
                ], policy: .overwriteIfNewer),
            lists: [
                SavedTransferList(
                    name: "Site",
                    transfers: PreparedTransfers(
                        entries: [
                            PreparedTransfer(
                                operation: .copy, source: try location("a", "x"), destination: try location("b"))
                        ], policy: .overwrite))
            ])
    }

    private func withFolder(_ body: (Folder) async throws -> Void) async throws {
        let folder = Folder()
        defer { folder.remove() }
        try await body(folder)
    }

    /// Written before there were lists.
    @Test func aFileWithoutListsIsNotDamaged() async throws {
        try await withFolder { folder in
            let text = #"{"schemaVersion":1,"content":{"prepared":{"entries":[],"policy":"skip"}}}"#
            try folder.write(Self.file, Data(text.utf8))
            let loaded = try await TransferListStore(directory: folder.url).load()
            #expect(loaded.damagedFile == nil && loaded.lists.prepared.policy == .skip && loaded.lists.lists.isEmpty)
        }
    }

    @Test func whatWasPreparedIsThereAfterARestart() async throws {
        try await withFolder { folder in
            let store = TransferListStore(directory: folder.url)
            #expect(try await store.load() == TransferListStore.Loaded(lists: TransferListContent()))
            // Reading creates nothing.
            #expect(!FileManager.default.fileExists(atPath: folder.url.path))
            let lists = try lists()
            try await store.save(lists)
            #expect(try await TransferListStore(directory: folder.url).load().lists == lists)
            #expect(try decodeStoreVersion(#require(folder.data(Self.file))) == 1)
        }
    }

    @Test(arguments: [
        "{", "", #"{"schemaVersion":1,"content":{"prepared":{"entries":[{}]}}}"#, #"{"schemaVersion":0}"#,
    ])
    func aDamagedFileIsSetAside(text: String) async throws {
        try await withFolder { folder in
            let lists = try lists()
            // The second time the name is taken.
            for name in ["transfer-lists damaged.json", "transfer-lists damaged 2.json"] {
                let damaged = Data((text + String(repeating: " ", count: name.count)).utf8)
                try folder.write(Self.file, damaged)
                let store = TransferListStore(directory: folder.url)
                let loaded = try await store.load()
                #expect(loaded.lists == TransferListContent() && loaded.damagedFile == name)
                try await store.save(lists)
                #expect(folder.data(name) == damaged)
                #expect(try await TransferListStore(directory: folder.url).load().lists == lists)
            }
            #expect(try folder.files().count == 3)
        }
    }

    @Test func aFileOfANewerVersionIsLeftAlone() async throws {
        try await withFolder { folder in
            let newer = Data(#"{"schemaVersion":2,"content":{}}"#.utf8)
            try folder.write(Self.file, newer)
            let store = TransferListStore(directory: folder.url)
            await #expect(throws: StoreFileError.newerVersion(found: 2)) { try await store.load() }
            await #expect(throws: (any Error).self) { try await store.save(TransferListContent()) }
            #expect(try folder.files() == [Self.file: newer])
        }
    }

    /// Otherwise it could replace what it has not seen.
    @Test func nothingIsSavedBeforeTheFileWasRead() async throws {
        try await withFolder { folder in
            await #expect(throws: (any Error).self) {
                try await TransferListStore(directory: folder.url).save(TransferListContent())
            }
            #expect(!FileManager.default.fileExists(atPath: folder.url.path))
        }
    }

    @Test func aSaveThatFailsKeepsTheOldFile() async throws {
        try await withFolder { folder in
            let store = TransferListStore(directory: folder.url, beforeRename: { try folder.hook.run() })
            _ = try await store.load()
            let lists = try lists()
            try await store.save(lists)
            folder.hook.arm { _ in true }
            await #expect(throws: (any Error).self) { try await store.save(TransferListContent()) }
            #expect(try await TransferListStore(directory: folder.url).load().lists == lists)
        }
    }

    /// Saved lists come beside what is prepared (M2-T26).
    @Test func otherContentBesideThePreparedEntriesDoesNotDisturb() async throws {
        try await withFolder { folder in
            try folder.write(
                Self.file,
                Data(#"{"schemaVersion":1,"content":{"lists":[],"prepared":{"entries":[],"policy":"skip"}}}"#.utf8))
            #expect(try await TransferListStore(directory: folder.url).load().lists.prepared.policy == .skip)
        }
    }
}
