import ConnectionStore
import Foundation
import TestSupport
import Testing

@Suite(.tags(.unit, .app))
struct Unit_App_ConnectionStoreFile {
    private struct Record: Codable, Equatable, Sendable {
        var name: String
        var count: Int
    }

    private struct Crash: Error {}

    /// A fresh temporary folder, removed after the body. The store folder below it does not exist yet.
    private func withStoreURL(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cfm-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("Store", isDirectory: true).appendingPathComponent("records.json"))
    }

    private func write(_ json: String, to url: URL) throws -> Data {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(json.utf8)
        try data.write(to: url)
        return data
    }

    private func mode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test func missingFileLoadsAsNilAndCreatesNothing() throws {
        try withStoreURL { url in
            let loaded = try StoreFile<Record>(url: url).load()
            #expect(loaded == nil)
            #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        }
    }

    @Test func valueRoundTripsThroughAnEnvelope() throws {
        try withStoreURL { url in
            let file = StoreFile<Record>(url: url)
            let record = Record(name: "a/b", count: 3)
            try file.save(record)

            let loaded = try file.load()
            #expect(loaded == record)
            let data = try Data(contentsOf: url)
            let version = try decodeStoreVersion(data)
            #expect(version == 1)
            let decoded = try decodeStoreData(Record.self, from: data)
            #expect(decoded == record)
            let encoded = try encodeStoreData(record)
            #expect(data == encoded)
            let text = String(decoding: data, as: UTF8.self)
            #expect(text.contains("\n"))
            #expect(text.contains("a/b"))
        }
    }

    @Test func fileAndCreatedFolderArePrivate() throws {
        try withStoreURL { url in
            try StoreFile<Record>(url: url).save(Record(name: "a", count: 1))

            let fileMode = try mode(of: url)
            #expect(fileMode == 0o600)
            let folderMode = try mode(of: url.deletingLastPathComponent())
            #expect(folderMode == 0o700)
        }
    }

    @Test func crashBetweenWriteAndRenameKeepsTheOldFile() throws {
        try withStoreURL { url in
            let old = Record(name: "old", count: 1)
            try StoreFile<Record>(url: url).save(old)
            let oldBytes = try Data(contentsOf: url)
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".records.json.tmp")

            let crashing = StoreFile<Record>(url: url, beforeRename: { throw Crash() })
            #expect(throws: Crash.self) {
                try crashing.save(Record(name: String(repeating: "long", count: 100), count: 2))
            }
            let bytes = try Data(contentsOf: url)
            #expect(bytes == oldBytes)
            let survivor = try crashing.load()
            #expect(survivor == old)
            #expect(FileManager.default.fileExists(atPath: temporary.path))

            // The longer leftover is truncated, not overwritten in place.
            let new = Record(name: "new", count: 3)
            try StoreFile<Record>(url: url).save(new)
            let reloaded = try StoreFile<Record>(url: url).load()
            #expect(reloaded == new)
            #expect(!FileManager.default.fileExists(atPath: temporary.path))
        }
    }

    @Test(arguments: [
        "",
        "{",
        "[1]",
        #"{"content":{"name":"a","count":1}}"#,
        #"{"schemaVersion":0,"content":{"name":"a","count":1}}"#,
        #"{"schemaVersion":1}"#,
        #"{"schemaVersion":1,"content":["a"]}"#,
        #"{"schemaVersion":1,"content":{"name":"a","count":"one"}}"#,
    ])
    func damagedFileThrowsAndStaysUnchanged(json: String) throws {
        try withStoreURL { url in
            let data = try write(json, to: url)

            #expect(throws: StoreFileError.damaged) { try StoreFile<Record>(url: url).load() }
            let unchanged = try Data(contentsOf: url)
            #expect(unchanged == data)
        }
    }

    @Test func newerVersionIsReportedWhateverTheContentIs() throws {
        try withStoreURL { url in
            let data = try write(#"{"schemaVersion":2,"content":[{"shape":"unknown"}]}"#, to: url)

            #expect(throws: StoreFileError.newerVersion(found: 2)) {
                try StoreFile<Record>(url: url).load()
            }
            let unchanged = try Data(contentsOf: url)
            #expect(unchanged == data)
        }
    }

    @Test func decodingFailureDoesNotQuoteTheFile() throws {
        try withStoreURL { url in
            let marker = "PLANTED-MARKER-4711"
            _ = try write(#"{"schemaVersion":1,"content":{"name":"a","count":"\#(marker)"}}"#, to: url)

            let error = #expect(throws: StoreFileError.self) { try StoreFile<Record>(url: url).load() }
            let description = "\(String(describing: error)) \(String(reflecting: error))"
            #expect(!description.contains(marker))
        }
    }
}
