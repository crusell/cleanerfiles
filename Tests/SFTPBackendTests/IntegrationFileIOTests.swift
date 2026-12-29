import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// Against `sshd-main`. Files go only below the login folder, in a folder of the test's own.
@Suite(.serialized, .tags(.ssh), .timeLimit(.minutes(5)))
struct Integration_SFTP_FileIO {
    private static let large: UInt64 = 64 << 20
    private static let partial: UInt64 = 20 << 20
    private static let small: UInt64 = 100_000
    /// As the engine copies.
    private static let chunk = 256 << 10
    private static let seed: UInt64 = 15
    /// The bytes of every test file, the same as SyntheticFileSystem gives for the seed.
    private static let seeded = SeededContent(seed: seed)

    @Test(.requires(.sshMain), arguments: [0, 1, large])
    func uploadAndDownloadKeepTheContent(size: UInt64) async throws {
        try await withScratchFolder { folder in
            try await withSession { session in
                let file = try folder.appending("file")
                try await upload(size, to: file, session)
                try await expectContent(file, size, session)
            }
        }
    }

    /// The first part is finished and not aborted: `write` returns before its bytes are acknowledged and `abort`
    /// withdraws what was not sent, so an abort leaves a length that depends on timing.
    @Test(.requires(.sshMain)) func anUploadIsResumedInANewSession() async throws {
        try await withScratchFolder { folder in
            let file = try folder.appending("file")
            let gaps = SFTPGapRecord()
            try await withSession { session in
                try await upload(Self.partial, to: file, session, gaps: gaps)
                #expect(try await attributes(file, session)?.size == Self.partial)
            }
            try await withSession { session in
                try await upload(
                    Self.large, to: file, session, mode: .resume(at: Self.partial), from: Self.partial, gaps: gaps)
                try await expectContent(file, Self.large, session)
            }
        }
    }

    @Test(.requires(.sshMain)) func anAbortedUploadIsResumedAtTheLengthThatItLeft() async throws {
        try await withScratchFolder { folder in
            try await withSession { session in
                let file = try folder.appending("file")
                let gaps = SFTPGapRecord()
                let sink = try await open(file, session, gaps: gaps)
                try await copy(content(Self.partial), to: sink)
                await sink.abort()
                // `abort` can return before the last reply.
                try await waitUntil { !gaps.contains(file) }

                let length = try #require(try await attributes(file, session)?.size)
                #expect(length <= Self.partial)
                print("Integration_SFTP_FileIO: abort left \(length) of \(Self.partial) bytes")
                try await upload(Self.large, to: file, session, mode: .resume(at: length), from: length, gaps: gaps)
                try await expectContent(file, Self.large, session)
            }
        }
    }

    @Test(.requires(.sshMain)) func resumeAtAnotherOffsetLeavesTheFile() async throws {
        try await withScratchFolder { folder in
            try await withSession { session in
                let file = try folder.appending("file")
                try await upload(Self.small, to: file, session)
                for offset in [0, Self.small - 1, Self.small + 1] {
                    await #expect(throws: VFSError.unsupported(operation: "resume")) {
                        _ = try await open(file, session, mode: .resume(at: offset))
                    }
                }
                try await expectContent(file, Self.small, session)
            }
        }
    }

    @Test(.requires(.sshMain)) func cancellationReturnsWithin1sAndTheSessionStaysUsable() async throws {
        try await withScratchFolder { folder in
            try await withSession { session in
                let file = try folder.appending("file")
                let interrupted = try folder.appending("interrupted")
                let other = try folder.appending("small")
                try await upload(Self.large, to: file, session)

                let source = try await session.openRead(file, offset: 0)
                try await expectCancellationWithin1s("read") { underWay in
                    do {
                        var count = 0
                        while let data = try await source.read(upTo: Self.chunk) {
                            count += data.count
                            if count >= 8 << 20 { underWay() }
                        }
                    } catch {
                        await source.close()
                        throw error
                    }
                }
                #expect(try await attributes(file, session)?.size == Self.large)
                try await upload(Self.small, to: other, session)
                try await expectContent(other, Self.small, session)

                let gaps = SFTPGapRecord()
                let sink = try await open(interrupted, session, gaps: gaps)
                // Not from a ByteSource, so that `cancelled` can only come from the sink.
                try await expectCancellationWithin1s("write") { underWay in
                    do {
                        for offset in stride(from: 0, to: Self.large, by: Self.chunk) {
                            try await sink.write(Self.seeded.bytes(at: offset, count: Self.chunk))
                            if offset >= 8 << 20 { underWay() }
                        }
                        try await sink.finish()
                    } catch {
                        await sink.abort()
                        throw error
                    }
                }
                #expect(try await attributes(file, session)?.size == Self.large)
                try await upload(Self.small, to: other, session, mode: .truncate)
                try await expectContent(other, Self.small, session)

                try await waitUntil { !gaps.contains(interrupted) }
                let length = try #require(try await attributes(interrupted, session)?.size)
                #expect(length < Self.large)
                try await expectContent(interrupted, length, session)
            }
        }
    }

    @Test(.requires(.sshMain)) func finishSetsModifiedAndPermissionsAfterFsync() async throws {
        try await withScratchFolder { folder in
            try await withSession { session in
                let file = try folder.appending("file")
                #expect(session.extensions.supported.contains(.fsync))
                let options = WriteOptions(
                    mode: .create,
                    modified: Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .second, zoneKnown: true),
                    permissions: 0o640)
                let sink = try await session.openWrite(
                    file, options: options, syncsOnFinish: true, gaps: SFTPGapRecord())
                try await copy(content(1 << 20), to: sink)
                try await sink.finish()

                let found = try #require(try await attributes(file, session))
                #expect(found.times?.modified == 1_000_000_000)
                #expect(found.permissions.map { $0 & 0o7777 } == 0o640)
                #expect(found.size == 1 << 20)
            }
        }
    }

    /// `full` is a file system of 16 MB, which only the container has.
    @Test(
        .requires(.sshMain),
        .enabled(if: TestEndpoints.current.value(for: "CFM_TEST_RUNTIME") == "compose", "needs the compose servers"))
    func aFullFileSystemLeavesAPrefixOrNothing() async throws {
        try await withSession { session in
            let file = try loginFolder(session).appending("full").appending("fileio-\(UUID().uuidString.prefix(8))")
            let gaps = SFTPGapRecord()
            do {
                await #expect(throws: VFSError.insufficientSpace) {
                    let sink = try await open(file, session, gaps: gaps)
                    do {
                        try await copy(content(32 << 20), to: sink)
                        try await sink.finish()
                    } catch {
                        await sink.abort()
                        throw error
                    }
                }
                #expect(!gaps.contains(file))
                if let length = try await attributes(file, session)?.size {
                    #expect(length <= 16 << 20)
                    try await expectContent(file, length, session)
                    print("Integration_SFTP_FileIO: the full file system kept \(length) bytes")
                } else {
                    print("Integration_SFTP_FileIO: the full file system kept no file")
                }
            } catch {
                try? await remove(file, session)
                throw error
            }
            try await remove(file, session)
        }
    }

    // MARK: - Sessions and files

    private func withSession(_ body: (SFTPSession) async throws -> Void) async throws {
        try await withSFTPChannel(to: .sshMain) { channel in
            let session = try await SFTPSession.open(on: channel)
            do {
                try await body(session)
            } catch {
                await session.pipeline.close()
                throw error
            }
            await session.pipeline.close()
        }
    }

    private func loginFolder(_ session: SFTPSession) throws -> VFSPath {
        try VFSPath(components: session.home.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) })
    }

    /// Makes a folder below `scratch` and removes it with the files of the tests, also when `body` throws. Over a
    /// connection of its own, which a session that a test has broken does not take with it.
    private func withScratchFolder(_ body: (VFSPath) async throws -> Void) async throws {
        try await withSession { session in
            let folder = try loginFolder(session).appending("scratch")
                .appending("fileio-\(UUID().uuidString.prefix(8))")
            let bytes = folder.sftpBytes
            let made = try await session.pipeline.request {
                .mkdir(id: $0, path: bytes, attributes: SFTPAttributes())
            }
            try await session.pipeline.checkStatus(made, path: folder, operation: "MKDIR")
            func removeAll() async throws {
                for name in ["file", "interrupted", "small"] { try await remove(folder.appending(name), session) }
                let removed = try await session.pipeline.request { .rmdir(id: $0, path: bytes) }
                try await session.pipeline.checkStatus(removed, path: folder, operation: "RMDIR")
            }
            do {
                try await body(folder)
            } catch {
                try? await removeAll()
                throw error
            }
            try await removeAll()
        }
    }

    /// A file that is not there is no error.
    private func remove(_ path: VFSPath, _ session: SFTPSession) async throws {
        let bytes = path.sftpBytes
        let reply = try await session.pipeline.request { .remove(id: $0, path: bytes) }
        if case .status(_, .noSuchFile, _) = reply { return }
        try await session.pipeline.checkStatus(reply, path: path, operation: "REMOVE")
    }

    /// LSTAT; nil if there is no file.
    private func attributes(_ path: VFSPath, _ session: SFTPSession) async throws -> SFTPAttributes? {
        let bytes = path.sftpBytes
        switch try await session.pipeline.request({ .lstat(id: $0, path: bytes) }) {
        case .attributes(_, let attributes): return attributes
        case .status(_, .noSuchFile, _): return nil
        default:
            Issue.record("LSTAT gave neither attributes nor no such file")
            return nil
        }
    }

    // MARK: - Content

    /// The first `size` bytes of the seeded content, from `offset` on.
    private func content(_ size: UInt64, from offset: UInt64 = 0) async throws -> any ByteSource {
        let name = FileName(raw: Data("content".utf8))
        return try await SyntheticFileSystem(files: [name: size], seed: Self.seed)
            .openRead(VFSPath(components: [name]), offset: offset)
    }

    /// Copies until the source ends, and closes it. The sink is left open.
    private func copy(_ source: any ByteSource, to sink: any ByteSink) async throws {
        while let data = try await source.read(upTo: Self.chunk) { try await sink.write(data) }
        await source.close()
    }

    /// The number of bytes that the source gives and their SHA-256, without holding them.
    private func hashed(_ source: any ByteSource) async throws -> SyntheticFileSystem.Written {
        let files = SyntheticFileSystem(files: [:], seed: 0)
        let path = try VFSPath.root.appending("hashed")
        let sink = try await files.openWrite(path, options: WriteOptions(mode: .create))
        try await copy(source, to: sink)
        try await sink.finish()
        return try #require(await files.written(path))
    }

    private func open(
        _ path: VFSPath, _ session: SFTPSession, mode: WriteOptions.Mode = .create,
        gaps: SFTPGapRecord = SFTPGapRecord()
    ) async throws -> SFTPFileSink {
        try await session.openWrite(path, options: WriteOptions(mode: mode), syncsOnFinish: true, gaps: gaps)
    }

    /// Writes the content up to `size`, from `offset` on, and finishes.
    private func upload(
        _ size: UInt64, to path: VFSPath, _ session: SFTPSession, mode: WriteOptions.Mode = .create,
        from offset: UInt64 = 0, gaps: SFTPGapRecord = SFTPGapRecord()
    ) async throws {
        let sink = try await open(path, session, mode: mode, gaps: gaps)
        try await copy(content(size, from: offset), to: sink)
        try await sink.finish()
    }

    /// Downloads the file and compares it with the first `size` bytes of the content.
    private func expectContent(
        _ path: VFSPath, _ size: UInt64, _ session: SFTPSession, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let downloaded = try await hashed(session.openRead(path, offset: 0))
        let expected = try await hashed(content(size))
        #expect(downloaded.byteCount == size, sourceLocation: sourceLocation)
        #expect(downloaded.sha256 == expected.sha256, sourceLocation: sourceLocation)
    }

    /// Cancels the task of `body` once it has called `underWay`, and expects `cancelled` from it within 1 s.
    private func expectCancellationWithin1s(
        _ operation: String, _ body: @escaping @Sendable (_ underWay: @Sendable () -> Void) async throws -> Void
    ) async throws {
        let (isUnderWay, underWay) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            defer { underWay.finish() }
            try await body { underWay.yield() }
        }
        defer { task.cancel() }
        try await withDeadline(.seconds(60)) {
            for await _ in isUnderWay { break }
        }
        let start = ContinuousClock.now
        task.cancel()
        await #expect(throws: VFSError.cancelled) {
            try await withDeadline(.seconds(30)) { try await task.value }
        }
        let duration = ContinuousClock.now - start
        #expect(duration < .seconds(1))
        print("Integration_SFTP_FileIO: the cancelled \(operation) returned after \(duration)")
    }
}
