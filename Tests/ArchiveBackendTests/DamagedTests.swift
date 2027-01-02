import EngineProtocol
import Foundation
import LocalFS
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import ArchiveBackend

/// Small archives of a few entries, of which a test can read everything.
private let small: [(name: String, bytes: [UInt8])] = {
    let text = Array("The content of a file, the content of a file.".utf8)
    let entries: [HostileEntry] = [
        .folder("d"), .file("d/a", text), .file("empty"), .link("l", to: "d/a"), .file("z", [1, 2, 3]),
    ]
    let tar = hostileArchive(entries, as: .tar)
    let packed = [
        ZipEntry("a", content: text, isDeflated: true), ZipEntry("b", content: text),
        ZipEntry("s", content: text, password: "p"),
    ]
    return HostileFormat.allCases.map { ("small \($0)", hostileArchive(entries, as: $0)) }
        + [("small tar.gz", gzip(tar, isDeflated: true)), ("small zip, deflated and encrypted", zip(packed))]
}()

/// Archives that end too early or have a wrong bit (security.md section 4.2). None may crash the engine, which the run
/// with `--sanitize=address` of testing.md section 7 proves better than a plain one.
@Suite(.tags(.security), .timeLimit(.minutes(5))) final class Unit_Archive_Damaged: Sendable {
    private let work: URL

    init() throws {
        work = FileManager.default.temporaryDirectory.appending(path: "damaged-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: work) }

    private func open(_ container: URL) throws -> ArchiveFS {
        let file = try DiskFileSystem.path(container.path)
        return try ArchiveFS(
            container: Location(fileSystem: .local, path: file), file: file,
            cache: container.appendingPathExtension("cache"), needCredential: { _ in throw VFSError.cancelled })
    }

    /// The names that a listing of the root gives, and the error that it ends with.
    private func listing(_ archive: ArchiveFS) async -> (entries: [Entry], error: (any Error)?) {
        var entries: [Entry] = []
        do {
            for try await batch in archive.list(.root) { entries += batch }
            return (entries, nil)
        } catch { return (entries, error) }
    }

    private func isViolation(_ error: (any Error)?) -> Bool {
        if case .protocolViolation? = error as? VFSError { true } else { false }
    }

    // MARK: - Truncated

    /// The names at the root that can be read are shown, and then the error. What is read after that fails too.
    @Test(arguments: formats, [25, 50, 75])
    func aTruncatedArchiveGivesItsPrefixAndThenFails(format: String, percent: Int) async throws {
        let whole = try fixture(format)
        let container = work.appending(path: "a")
        try Data(whole).write(to: container)
        let known = try await open(container).entries(.root)
        try Data(whole.prefix(whole.count * percent / 100)).write(to: container)

        let archive = try open(container)
        let (entries, error) = await listing(archive)
        #expect(isViolation(error), "\(error as Any)")
        #expect(entries.allSatisfy { entry in known.contains { $0.name == entry.name && $0.kind == entry.kind } })
        for entry in known {
            await #expect {
                _ = try await archive.readAll(try VFSPath.root.appending(entry.name))
            } throws: { isViolation($0) }
        }
        // The list of contents of a 7z is at its end.
        #expect(entries.isEmpty == (format == "7z"))
    }

    /// Also when there are too few entries for a batch.
    @Test func whatASmallArchiveHasBeforeTheDamageIsShown() async throws {
        let tar = hostileArchive([.file("a", [1]), .file("b", [2]), .file("c", [3])], as: .tar)
        let container = work.appending(path: "a")
        // Each has a header and its content, in blocks of 512 bytes.
        try Data(tar.prefix(5 * 512)).write(to: container)
        for _ in 0..<20 {
            let (entries, error) = await listing(try open(container))
            #expect(entries.map(\.name.display) == ["a", "b", "c"])
            #expect(isViolation(error), "\(error as Any)")
        }
    }

    // MARK: - Copy jobs

    /// Copies these entries of the root to a new folder, and returns the end of the job and what the folder then has.
    private func copy(_ names: [FileName], of archive: ArchiveFS) async throws -> (
        job: Job, items: [JobItem], names: [String]
    ) {
        let destination = work.appending(path: "destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let session = archive.transferSession()
        let (changes, conflicts) = (Recorder<Job>(), Recorder<Conflict>())
        let queue = try await TransferQueue.open(
            directory: work.appending(path: "journal"), engineBuild: "1", systemBootedAt: .distantPast,
            sessions: ArchiveSessions(archive: session), settings: EngineSettings(), clock: .system,
            performer: DataPath(), onJobChange: changes.append, onConflict: conflicts.append)
        let id = try await queue.submit(
            JobSpec(
                operation: .copy(
                    sources: try names.map {
                        SourceRef(location: Location(fileSystem: session.id, path: try VFSPath.root.appending($0)))
                    },
                    destinationDirectory: Location(
                        fileSystem: .local, path: try DiskFileSystem.path(destination.path)))))
        let copy = CopyJob(queue: queue, id: id, changes: changes, conflicts: conflicts)
        let job = try await copy.end()
        return (job, try await copy.items(), try FileManager.default.subpathsOfDirectory(atPath: destination.path))
    }

    /// Of what the pane shows, because the index is needed whole for a copy.
    @Test(arguments: formats) func aCopyOutOfATruncatedArchiveFails(format: String) async throws {
        let whole = try fixture(format)
        let container = work.appending(path: "a")
        try Data(whole.prefix(whole.count * 3 / 4)).write(to: container)
        let archive = try open(container)
        let shown = await listing(archive).entries.map(\.name)
        let (job, items, names) = try await copy(shown.isEmpty ? [FileName(raw: Data("a".utf8))] : shown, of: archive)
        #expect(job.state == .failed)
        #expect(!items.isEmpty && items.allSatisfy { $0.state == .failed && isViolation($0.lastError) })
        #expect(names == [])
    }

    /// The directory of the zip is whole, and the content of one entry is not.
    @Test func aCopyReportsTheEntryThatIsDamaged() async throws {
        let content = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) }
        var bytes = zip([
            ZipEntry("a", content: content), ZipEntry("b", content: content), ZipEntry("c", content: content),
        ])
        bytes[bytes.count / 2] ^= 1
        let container = work.appending(path: "a")
        try Data(bytes).write(to: container)
        let names = ["a", "b", "c"].map { FileName(raw: Data($0.utf8)) }
        let result = try await copy(names, of: open(container))
        #expect(result.job.state == .completedWithErrors)
        #expect(result.items.map(\.state) == [.done, .failed, .done])
        #expect(isViolation(result.items[1].lastError))
        // The partial file is left, but not under the final name.
        #expect(Set(result.names) == [".b.cfmpart", "a", "c"])
    }

    // MARK: - Bit flips

    /// What a wrong bit may lead to. It can also go unnoticed, as in the content of a tar.
    private func outcome(_ error: (any Error)?) -> String {
        switch error as? VFSError {
        case nil where error == nil: "fine"
        case .protocolViolation: "violation"
        // Another method, a name that is now another one, and a flag that says that an entry is encrypted.
        case .unsupported: "unsupported"
        case .notFound, .isADirectory: "other name"
        case .cancelled: "password"
        default: "unexpected \(error as Any)"
        }
    }

    /// One archive after the other, because each takes every core.
    @Test(.serialized, arguments: formats + small.map(\.name)) func aWrongBitIsNoCrash(name: String) async throws {
        let fixture = try small.first { $0.name == name }?.bytes ?? fixture(name)
        let original = work.appending(path: "original")
        try Data(fixture).write(to: original)
        let isSmall = small.contains { $0.name == name }
        let paths = try isSmall ? [] : files(in: fixture)
        var random = SeededGenerator(seed: 71)
        // A large one takes 0.1 s of a core and more.
        let count = isSmall || ProcessInfo.processInfo.environment["CFM_TEST_FAULT"] == "1" ? 1_000 : 100
        let flips = (0..<count).map { _ in
            (
                bit: Int.random(in: 0..<fixture.count * 8, using: &random),
                file: Int.random(in: 0..<1 << 20, using: &random)
            )
        }
        let tally = Mutex<[String: Int]>([:])
        let next = Mutex(0)
        let time = try await ContinuousClock().measure {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for worker in 0..<ProcessInfo.processInfo.activeProcessorCount {
                    group.addTask { [self] in
                        while true {
                            let flip = next.withLock { next in
                                defer { next += 1 }
                                return next
                            }
                            guard flip < flips.count else { return }
                            let container = work.appending(path: "\(worker)-\(flip)")
                            // A clone, so that only the wrong byte is written.
                            try FileManager.default.copyItem(at: original, to: container)
                            let file = try FileHandle(forUpdating: container)
                            let (bit, place) = flips[flip]
                            try file.seek(toOffset: UInt64(bit / 8))
                            try file.write(contentsOf: [fixture[bit / 8] ^ 1 << (bit % 8)])
                            try file.close()

                            let archive = try open(container)
                            let (entries, error) = await listing(archive)
                            var results = ["list " + outcome(error)]
                            let read =
                                isSmall
                                ? try entries.filter { $0.kind != .directory }.map {
                                    try VFSPath.root.appending($0.name)
                                }
                                : [paths[place % paths.count]]
                            for path in read {
                                do {
                                    _ = try await archive.readAll(path)
                                    results.append("read fine")
                                } catch { results.append("read " + outcome(error)) }
                            }
                            tally.withLock { for result in Set(results) { $0[result, default: 0] += 1 } }
                            try? FileManager.default.removeItem(at: container)
                            try? FileManager.default.removeItem(at: container.appendingPathExtension("cache"))
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
        let results = tally.withLock { $0 }
        print("Unit_Archive_Damaged: \(name), \(time): \(results.sorted { $0.key < $1.key })")
        #expect(!results.keys.contains { $0.contains("unexpected") })
    }

    /// The path of each file.
    private func files(in archive: [UInt8]) throws -> [VFSPath] {
        try index(archive).tree().filter { $0.entry.kind == .file }.map {
            try $0.path.split(separator: "/").reduce(.root) { try $0.appending(String($1)) }
        }
    }
}
