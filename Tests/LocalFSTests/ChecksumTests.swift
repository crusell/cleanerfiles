import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import LocalFS

#if canImport(Darwin)
    import Darwin
#endif

@Suite(.tags(.unit, .local), .scratchDirectory(in: temporaryDirectory, on: { DiskFileSystem() }))
struct Unit_Local_Checksum {
    /// What `capabilities(at:)` claims is computed, and the rest is refused.
    @Test(arguments: [ChecksumAlgorithm.crc32, .crc32c, .md5, .sha1, .sha256])
    func matchesTheCapabilities(_ algorithm: ChecksumAlgorithm) async throws {
        let content = Data("content".utf8)
        let path = try await file(content)
        let fileSystem: any FileSystem = LocalFS()
        if try await fileSystem.capabilities(at: path).checksums.contains(algorithm) {
            #expect(try await fileSystem.checksum(path, algorithm: algorithm) == Digest.of(content, algorithm))
        } else {
            await #expect(throws: VFSError.unsupported(operation: "checksum")) {
                try await fileSystem.checksum(path, algorithm: algorithm)
            }
        }
    }

    private func file(_ content: Data) async throws -> VFSPath {
        let scratch = try #require(ScratchDirectory.current)
        let path = try scratch.path.appending("file")
        try await scratch.fileSystem.writeFile(path, content)
        return path
    }

    #if canImport(Darwin)
        @Test(arguments: [
            (ChecksumAlgorithm.crc32, "", "00000000"),
            (.crc32, "abc", "352441c2"),
            (.crc32, "123456789", "cbf43926"),
            (.crc32c, "", "00000000"),
            (.crc32c, "abc", "364b3fb7"),
            (.crc32c, "123456789", "e3069283"),
            (.md5, "", "d41d8cd98f00b204e9800998ecf8427e"),
            (.md5, "abc", "900150983cd24fb0d6963f7d28e17f72"),
            (.md5, "123456789", "25f9e794323b453885f5181f1b624d0b"),
            (.sha1, "", "da39a3ee5e6b4b0d3255bfef95601890afd80709"),
            (.sha1, "abc", "a9993e364706816aba3e25717850c26c9cd0d89d"),
            (.sha1, "123456789", "f7c3bc1d808e04732adf679965ccc34ca7ae3441"),
            (.sha256, "", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            (.sha256, "abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            (.sha256, "123456789", "15e2b0d3c33891ebb0f1ef609ec419420c20e320ce94c65fbc8c3312448eb225"),
        ])
        func knownValues(_ algorithm: ChecksumAlgorithm, _ input: String, _ expected: String) async throws {
            let path = try await file(Data(input.utf8))
            let checksum = try await LocalFS().checksum(path, algorithm: algorithm)
            #expect(checksum.map { String(format: "%02x", $0) }.joined() == expected)
        }

        @Test(arguments: [ChecksumAlgorithm.crc32, .crc32c, .md5, .sha1, .sha256])
        func aFileOfMoreThanOneChunk(_ algorithm: ChecksumAlgorithm) async throws {
            let content = SeededContent(seed: 9).bytes(at: 0, count: 3 << 20 + 5)
            let path = try await file(content)
            #expect(try await LocalFS().checksum(path, algorithm: algorithm) == Digest.of(content, algorithm))
        }

        @Test(arguments: [ChecksumAlgorithm.crc32, .sha256])
        func errorsAreThoseOfOpeningTheFile(_ algorithm: ChecksumAlgorithm) async throws {
            let directory = try #require(ScratchDirectory.current).path
            let missing = try directory.appending("missing")
            let fifo = try directory.appending("fifo")
            try #require(mkfifo(DiskFileSystem.filePath(fifo), 0o600) == 0)
            await #expect(throws: VFSError.isADirectory(directory)) {
                try await LocalFS().checksum(directory, algorithm: algorithm)
            }
            await #expect(throws: VFSError.notFound(missing)) {
                try await LocalFS().checksum(missing, algorithm: algorithm)
            }
            await #expect(throws: VFSError.unsupported(operation: "openRead")) {
                try await LocalFS().checksum(fifo, algorithm: algorithm)
            }
            let closed = try await file(Data("content".utf8))
            try #require(chmod(DiskFileSystem.filePath(closed), 0) == 0)
            await #expect(throws: VFSError.permissionDenied(closed)) {
                try await LocalFS().checksum(closed, algorithm: algorithm)
            }
        }

        @Test(arguments: [ChecksumAlgorithm.crc32, .sha256])
        func aCancelledTaskStops(_ algorithm: ChecksumAlgorithm) async throws {
            let path = try await file(Data("content".utf8))
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await LocalFS().checksum(path, algorithm: algorithm)
            }
            await #expect(throws: VFSError.cancelled) { try await task.value }
        }

        /// The first read waits until the task was cancelled.
        @Test(arguments: [ChecksumAlgorithm.crc32, .sha256])
        func aTaskThatIsCancelledMeanwhileStops(_ algorithm: ChecksumAlgorithm) async throws {
            let path = try await file(Data(count: 3 << 20))
            let calls = Atomic(0)
            let (reading, started) = AsyncStream<Void>.makeStream()
            let cancelled = DispatchSemaphore(value: 0)
            let fileSystem = LocalFS(
                listing: .bulk,
                willBlock: { _ in
                    // The first call is for opening the file.
                    guard calls.add(1, ordering: .relaxed).newValue == 2 else { return }
                    started.finish()
                    cancelled.wait()
                })
            let task = Task { try await fileSystem.checksum(path, algorithm: algorithm) }
            for await _ in reading {}
            task.cancel()
            cancelled.signal()
            await #expect(throws: VFSError.cancelled) { try await task.value }
            #expect(calls.load(ordering: .relaxed) == 2)
        }
    #endif
}
