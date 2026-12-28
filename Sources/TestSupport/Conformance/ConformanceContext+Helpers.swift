import Foundation
import VFS

/// Content for a check: other seeds give other bytes.
func bytes(_ seed: UInt64, _ count: Int) -> Data {
    SeededContent(seed: seed).bytes(at: 0, count: count)
}

/// Reading and comparing, shared by the checks.
extension ConformanceContext {
    /// The listing without what the volume itself adds.
    func entries(_ directory: VFSPath) async throws -> [Entry] {
        try await fileSystem.entries(directory).filter { !subject.isCompanion($0) }
    }

    func withSource(
        _ path: VFSPath, offset: UInt64 = 0, _ body: (any ByteSource) async throws -> Void
    ) async throws {
        let source = try await fileSystem.openRead(path, offset: offset)
        do {
            try await body(source)
        } catch {
            await source.close()
            throw error
        }
        await source.close()
    }

    /// The bytes from the offset to the end. Unlike `readAll`, it also ends when the source never does.
    func read(_ path: VFSPath, offset: UInt64 = 0, limit: UInt64) async throws -> Data {
        var result = Data()
        try await withSource(path, offset: offset) { source in
            while let data = try await source.read(upTo: 1 << 20) {
                try require(!data.isEmpty, "read returned empty Data after \(result.count) bytes")
                result.append(data)
                try require(result.count <= limit, "read returned more than \(limit) bytes")
            }
        }
        return result
    }

    /// `openRead` returns exactly this content.
    func requireContent(_ path: VFSPath, _ content: Data) async throws {
        let data = try await read(path, limit: UInt64(content.count))
        try require(
            data == content,
            "\(path.components.last?.display ?? "/") has \(data.count) bytes that are not what was written")
    }

    /// The time is the expected one, as far as its precision goes.
    func requireModified(_ modified: Timestamp?, _ expected: Timestamp) throws {
        try require(
            modified.map { abs($0.seconds - expected.seconds) < $0.precision.seconds } == true,
            "modified is \(String(describing: modified)), not \(expected.seconds)")
    }

    func requireMode(_ mode: UInt16?, _ expected: UInt16) throws {
        try require(
            mode.map { $0 & 0o7777 } == expected,
            "the mode is \(mode.map { String($0, radix: 8) } ?? "missing"), not \(String(expected, radix: 8))")
    }
}
