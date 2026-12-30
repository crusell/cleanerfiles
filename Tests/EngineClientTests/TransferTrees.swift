import Foundation
import TestSupport

/// Trees on the disk of this Mac for the transfer scenarios of the probe. Everything goes through `open`, because
/// FileManager may change the bytes of a name.
///
/// The functions block, so call them in `onDedicatedThread`.
enum TransferTrees {
    /// Gives `body` a new folder, and removes it afterwards with all that is in it.
    static func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "cfm-transfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// Makes `count` files of 1 to 4 KiB, 200 to a folder. Returns their bytes.
    static func makeSmallFiles(_ count: Int, seed: UInt64, in root: URL) throws -> UInt64 {
        let content = SeededContent(seed: seed)
        var bytes: UInt64 = 0
        for index in 0..<count {
            let folder = root.path + "/folder-\(index / 200)"
            if index % 200 == 0 { try makeFolder(folder) }
            let size = 1024 + index * 37 % 3073
            // The number keeps the files of one tree apart.
            var data = withUnsafeBytes(of: UInt64(index + 1).littleEndian) { Data($0) }
            data += content.bytes(at: UInt64(index) * 4096, count: size - data.count)
            try write(data, to: folder + "/file-\(index)")
            bytes += UInt64(size)
        }
        return bytes
    }

    /// Makes `count` sparse files of `size` bytes, with a few bytes written at both ends. Returns their bytes.
    static func makeSparseFiles(_ count: Int, size: Int, seed: UInt64, in folder: String) throws -> UInt64 {
        try makeFolder(folder)
        let content = SeededContent(seed: seed)
        for index in 0..<count {
            var data = withUnsafeBytes(of: UInt64(index + 1).littleEndian) { Data($0) }
            data += content.bytes(at: UInt64(index) * 64 + 8, count: 24)
            try write(data, to: folder + "/file-\(index)") { file in
                try file.truncate(atOffset: UInt64(size - data.count))
                try file.seekToEnd()
                try file.write(contentsOf: data)
            }
        }
        return UInt64(count) * UInt64(size)
    }

    static func makeFolder(_ path: String) throws {
        guard mkdir(path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func write(_ data: Data, to path: String, then: (FileHandle) throws -> Void = { _ in }) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try then(file)
        try file.close()
    }

    /// What differs between two trees, in names (byte by byte), kinds and contents. Empty for equal ones. At most ten
    /// lines, for a message.
    static func differences(_ first: URL, _ second: URL) throws -> [String] {
        let (left, right) = (try paths(in: first), try paths(in: second))
        var differences = left.subtracting(right).map { "only in the source: \($0)" }
        differences += right.subtracting(left).map { "only in the copy: \($0)" }
        for path in left.intersection(right) where differences.count < 10 {
            let isEqual = try autoreleasepool {
                try content(of: "\(first.path)/\(path)") == content(of: "\(second.path)/\(path)")
            }
            if !isEqual { differences.append("contents differ: \(path)") }
        }
        return Array(differences.sorted().prefix(10))
    }

    /// Compared by its bytes: a `String` treats the two forms of "é" as equal.
    private struct RelativePath: Hashable, CustomStringConvertible {
        let bytes: Data
        var description: String { String(decoding: bytes, as: UTF8.self) }
    }

    private static func paths(in root: URL) throws -> Set<RelativePath> {
        Set(try FileManager.default.subpathsOfDirectory(atPath: root.path).map { RelativePath(bytes: Data($0.utf8)) })
    }

    /// Nil for a folder.
    private static func content(of path: String) throws -> Data? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var information = stat()
        guard fstat(descriptor, &information) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if information.st_mode & S_IFMT == S_IFDIR { return nil }
        return try file.readToEnd() ?? Data()
    }
}

/// Lets one transfer of the probe run at a time, because Swift Testing runs the suites in parallel and each of these
/// keeps the disk busy.
actor TransferGate {
    static let shared = TransferGate()

    private var isTaken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Runs the probe, and then checks that the engines it has reported are gone.
    func run(
        _ arguments: [String], in bundle: URL, deadline: Duration = .seconds(60),
        onEngine: @escaping @Sendable (pid_t) -> Void = { _ in }
    ) async throws -> ProbeRun {
        if isTaken { await withCheckedContinuation { waiting.append($0) } }
        isTaken = true
        // The next one gets the gate while it is still taken.
        defer { if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() } }
        let run = try await ProbeRun.run(arguments, in: bundle, deadline: deadline, onEngine: onEngine)
        try await run.waitUntilEnginesAreGone()
        return run
    }
}
