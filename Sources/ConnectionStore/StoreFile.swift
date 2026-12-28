import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// Carries no file content: a DecodingError could quote a value, so it is never passed on.
public enum StoreFileError: Error, Equatable, Sendable {
    case damaged
    case newerVersion(found: Int)  // written by a newer version of the app; the file is left untouched
}

private let storeSchemaVersion = 1

private struct Envelope<Content> {
    var schemaVersion: Int
    var content: Content
}

extension Envelope: Encodable where Content: Encodable {}
extension Envelope: Decodable where Content: Decodable {}

private struct VersionOnly: Decodable {
    var schemaVersion: Int
}

/// {"schemaVersion": 1, "content": value}; sorted keys, pretty printed, slashes not escaped.
package func encodeStoreData<Value: Encodable>(_ value: Value) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    return try encoder.encode(Envelope(schemaVersion: storeSchemaVersion, content: value))
}

/// The schemaVersion alone. StoreFileError.damaged when there is no envelope or the version is below 1.
package func decodeStoreVersion(_ data: Data) throws -> Int {
    guard let envelope = try? JSONDecoder().decode(VersionOnly.self, from: data), envelope.schemaVersion >= 1
    else { throw StoreFileError.damaged }
    return envelope.schemaVersion
}

/// Checks the version first (newerVersion above 1), then decodes content; any decoding failure becomes .damaged.
package func decodeStoreData<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
    let version = try decodeStoreVersion(data)
    guard version <= storeSchemaVersion else { throw StoreFileError.newerVersion(found: version) }
    do {
        return try JSONDecoder().decode(Envelope<Value>.self, from: data).content
    } catch {
        throw StoreFileError.damaged
    }
}

/// One JSON file of the Store folder, replaced as a whole.
/// The temporary name is fixed, so the caller must not run two saves of one file at once.
package struct StoreFile<Value: Codable & Sendable>: Sendable {
    private let url: URL
    private let beforeRename: @Sendable () throws -> Void

    package init(url: URL, beforeRename: @escaping @Sendable () throws -> Void = {}) {
        self.url = url
        self.beforeRename = beforeRename
    }

    /// nil when the file does not exist.
    package func load() throws -> Value? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try decodeStoreData(Value.self, from: data)
    }

    package func save(_ value: Value) throws {
        let data = try encodeStoreData(value)
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).tmp")
        try writeSynced(data, to: temporary)
        try beforeRename()
        guard rename(temporary.path, url.path) == 0 else { throw lastPOSIXError() }
    }

    /// Creates or truncates the file with mode 0600, writes all of data and fsyncs it.
    private func writeSynced(_ data: Data, to file: URL) throws {
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw lastPOSIXError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // A leftover keeps its old mode through open.
        guard fchmod(descriptor, 0o600) == 0 else { throw lastPOSIXError() }
        try handle.write(contentsOf: data)
        guard fsync(descriptor) == 0 else { throw lastPOSIXError() }
        try handle.close()
    }

    private func lastPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
