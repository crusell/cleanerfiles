import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

/// Answers the questions for a password, and counts them.
private final class Passwords: Sendable {
    let requests = Mutex<[CredentialRequest]>([])
    private let answers: [String]

    /// The last answer is given again and again.
    init(_ answers: String...) { self.answers = answers }

    var count: Int { requests.withLock { $0.count } }

    @Sendable func answer(_ request: CredentialRequest) throws -> Secret {
        let number = requests.withLock { requests in
            requests.append(request)
            return requests.count - 1
        }
        guard let answer = answers.isEmpty ? nil : answers[min(number, answers.count - 1)] else {
            throw VFSError.cancelled
        }
        return Secret(bytes: answer.utf8)
    }
}

/// Holds the thread that makes an index after each batch, until it is opened.
private final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    let batches = AsyncStream<Void>.makeStream()

    @Sendable func hold() {
        batches.continuation.yield()
        semaphore.wait()
    }

    func open() { for _ in 0..<1000 { semaphore.signal() } }

    func waitForBatch() async { for await _ in batches.stream { return } }
}

/// Two entries, `first` and `second`, encrypted with AES-256 and the password `password`. Made by `bsdtar`.
private let aes = [UInt8](
    Data(
        base64Encoded: """
            UEsDBBQACQBjAICenF0AAAAAAAAAAAAAAAAFACsAZmlyc3R1eAsAAQT2AQAABAAAAAABmQcAAQBBRQMAAFVUDQAH0K8ya9CvMmvQrzJr
            GWZXbzJhrEbiA5aRfnqJ9tTZIyAZBsNMOZXuN+MWB+EAUMh3gHEowQry3ILG/+3cDkcYi6HWUBZQSwcI7/nIjTgAAAAcAAAAUEsDBBQA
            CQBjAICenF0AAAAAAAAAAAAAAAAGACsAc2Vjb25kdXgLAAEE9gEAAAQAAAAAAZkHAAIAQUUDAABVVA0AB9CvMmvQrzJr0K8ya5s91khh
            tAKVH+y0HFH4E5NxQ4ecfq2QdSLqiy6NIIi8E0TJJow22oJQSwcIAAAAACgAAAAMAAAAUEsBAhQDFAAJAGMAgJ6cXe/5yI04AAAAHAAA
            AAUAIwAAAAAAAAAAAKSBAAAAAGZpcnN0dXgLAAEE9gEAAAQAAAAAAZkHAAEAQUUDAABVVAUAAdCvMmtQSwECFAMUAAkAYwCAnpxdAAAA
            ACgAAAAMAAAABgAjAAAAAAAAAAAApIGWAAAAc2Vjb25kdXgLAAEE9gEAAAQAAAAAAZkHAAIAQUUDAABVVAUAAdCvMmtQSwUGAAAAAAIA
            AgCtAAAAHQEAAAAA
            """, options: .ignoreUnknownCharacters)!)
private let firstText = "The first entry, encrypted.\n"
private let secondText = "The second.\n"

/// A wrong password that the check byte of the first entry in a zip lets through, as one of 256 is.
private func plausiblePassword(for archive: [UInt8], nameLength: Int, crc: UInt32) -> String {
    let header = archive[(30 + nameLength)...].prefix(12)
    return (0...).lazy.map { "wrong\($0)" }.first { password in
        var cipher = ZipCrypto(password)
        return header.map { cipher.decrypt($0) }.last == UInt8(crc >> 24)
    }!
}

private func gzip(_ bytes: [UInt8]) -> [UInt8] {
    [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3] + deflated(bytes) + little(Int(crc32(bytes)), 4) + little(bytes.count, 4)
}

/// A tar.gz with the file `zeros`, which one part of 1 MiB fills again and again, and the file `after`.
private func zeros(megabytes: Int) -> [UInt8] {
    let part = gzip([UInt8](repeating: 0, count: 1 << 20))
    return gzip(ustar("zeros", size: megabytes << 20)) + Array(repeating: part, count: megabytes).joined()
        + gzip(tar(ustar("after", content: [1])))
}

private func text(_ string: String) -> Data { Data(string.utf8) }

@Suite final class Unit_Archive_Read {
    private let folder: URL
    private let container: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "archive-\(UUID().uuidString)")
        container = folder.appending(path: "a.zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private var location: Location {
        get throws { Location(fileSystem: .local, path: try DiskFileSystem.path(container.path)) }
    }

    private func open(
        _ archive: [UInt8], _ passwords: Passwords = Passwords(), onBatch: @escaping @Sendable () -> Void = {}
    ) throws -> ArchiveFS {
        try Data(archive).write(to: container)
        return try ArchiveFS(
            container: location, file: location.path, cache: folder.appending(path: "cache"),
            needCredential: passwords.answer, onBatch: onBatch)
    }

    // MARK: - Content

    /// The files of the seed tree outside its folder with 5,000 files, in the order of the tree.
    private static func files() throws -> [(path: VFSPath, content: Data)] {
        func files(_ nodes: [TreeNode], in folder: VFSPath) throws -> [(path: VFSPath, content: Data)] {
            try nodes.filter { $0.name.display != "many" }.flatMap { node in
                let path = try folder.appending(node.name)
                switch node.content {
                case .file(let size, let seed):
                    return [(path, SeededContent(seed: seed).bytes(at: 0, count: Int(size)))]
                case .directory(let children): return try files(children, in: path)
                case .symlink: return []
                }
            }
        }
        return try files(SeedTree.nodes(symlinks: true), in: .root)
    }

    @Test(arguments: formats)
    func entriesAreExactInEveryOrder(format: String) async throws {
        let archive = try open(fixture(format))
        let files = try Self.files()
        #expect(files.count > 15)
        for (path, content) in files + files.reversed() {
            #expect(try await archive.readAll(path) == content, "\(path)")
        }
    }

    @Test(arguments: formats)
    func anOffsetGivesTheExactRest(format: String) async throws {
        let archive = try open(fixture(format))
        let (path, content) = try #require(try Self.files().first { $0.path.components.last?.display == "size-262145" })
        for offset in [1, 100_000, 262_144, 262_145, 262_146, 9_000_000] {
            let source = try await archive.openRead(path, offset: UInt64(offset))
            var rest = Data()
            while let part = try await source.read(upTo: 100_000) { rest += part }
            #expect(rest == content.dropFirst(offset), "\(offset)")
            #expect(try await source.read(upTo: 10) == nil)
        }
    }

    /// There is one reader for both.
    @Test func twoSourcesCanTakeTurns() async throws {
        let archive = try open(
            tar(ustar("a", content: Array("abcdef".utf8)), ustar("b", content: Array("123456".utf8))))
        let a = try await archive.openRead(path("a"), offset: 0)
        let b = try await archive.openRead(path("b"), offset: 1)
        var parts: [Data?] = []
        for _ in 0..<4 {
            parts.append(try await a.read(upTo: 2))
            parts.append(try await b.read(upTo: 2))
        }
        #expect(
            parts == [text("ab"), text("23"), text("cd"), text("45"), text("ef"), text("6"), nil, nil])
    }

    @Test func aHardLinkHasTheContentOfItsTarget() async throws {
        let archive = try open(tar(ustar("a", content: Array("content".utf8)), ustar("b", type: "1", link: "a")))
        #expect(try await archive.readAll(path("b")) == text("content"))
    }

    @Test func theLaterOfTwoEntriesIsRead() async throws {
        let archive = try open(tar(ustar("a", content: [1]), ustar("a", content: [2])))
        #expect(try await archive.readAll(path("a")) == Data([2]))
        #expect(try await archive.entries(.root).count == 1)
    }

    // MARK: - Declared sizes

    @Test(arguments: [1, 3, 4, 100])
    func moreThanTheDeclaredSizeFails(count: Int) async throws {
        let content = [UInt8](repeating: 7, count: 1 << 20)
        let archive = try open(zip([ZipEntry("a", content: content, declaredSize: 3, isDeflated: true)]))
        #expect(try await archive.stat(path("a"), followSymlinks: false).size == 3)
        let source = try await archive.openRead(path("a"), offset: 0)
        var delivered = 0
        await #expect {
            while let part = try await source.read(upTo: count) { delivered += part.count }
        } throws: {
            if case .protocolViolation = $0 as? VFSError { true } else { false }
        }
        #expect(delivered <= 3)
    }

    @Test func lessThanTheDeclaredSizeFails() async throws {
        let archive = try open(zip([ZipEntry("a", content: Array("content".utf8), declaredSize: 30)]))
        await #expect(throws: VFSError.self) { try await archive.readAll(path("a")) }
    }

    /// libarchive checks the size in a zip by itself. This is our own check, for every format.
    @Test func nothingIsDeliveredBeyondTheSizeInTheIndex() throws {
        try Data(tar(ustar("a", content: Array("content".utf8)))).write(to: container)
        let file = try ArchiveFile(location.path)
        var reader = EntryReader(file, try file.key())
        let place = EntryReader.Place(ordinal: 0, size: 3)
        #expect(try reader.read(place, at: 0, upTo: 3, password: nil) { false } == text("con"))
        #expect(throws: VFSError.protocolViolation(detail: "An entry is larger than its declared size")) {
            try reader.read(place, at: 3, upTo: 3, password: nil) { false }
        }
    }

    // MARK: - Passwords

    @Test func aCorrectPasswordOpensEveryEntry() async throws {
        let passwords = Passwords("password")
        let archive = try open(aes, passwords)
        #expect(try await archive.entries(.root).map(\.name.display) == ["first", "second"])
        #expect(passwords.count == 0)
        #expect(try await archive.readAll(path("second")) == text(secondText))
        #expect(try await archive.readAll(path("first")) == text(firstText))
        let request = CredentialRequest(
            kind: .archivePassword, fileSystem: .archive(container: try location), prompt: "a.zip")
        #expect(passwords.requests.withLock { $0 } == [request])
    }

    @Test func aWrongPasswordIsAskedForAgain() async throws {
        let passwords = Passwords("wrong", "", "password")
        let archive = try open(aes, passwords)
        #expect(try await archive.readAll(path("first")) == text(firstText))
        #expect(passwords.count == 3)
    }

    @Test(arguments: [aes, zip([ZipEntry("first", content: Array(firstText.utf8), password: "password")])])
    func threeWrongPasswordsFail(archive: [UInt8]) async throws {
        let passwords = Passwords("wrong", "wrong", "wrong", "password")
        let archive = try open(archive, passwords)
        await #expect(throws: VFSError.authenticationFailed(reason: "Wrong password for the archive")) {
            try await archive.readAll(path("first"))
        }
        #expect(passwords.count == 3)
        // A new attempt starts with a new question.
        #expect(try await archive.readAll(path("first")) == text(firstText))
        #expect(passwords.count == 4)
    }

    @Test func aRefusedPasswordEndsTheReading() async throws {
        let archive = try open(aes, Passwords())
        await #expect(throws: VFSError.cancelled) { try await archive.readAll(path("first")) }
    }

    @Test func aWrongPasswordFoundAtTheEndIsAskedForAgain() async throws {
        let content = Array(firstText.utf8)
        let encrypted = zip([ZipEntry("first", content: content, password: "password")])
        let wrong = plausiblePassword(for: encrypted, nameLength: 5, crc: crc32(content))
        let passwords = Passwords(wrong, "password")
        let archive = try open(encrypted, passwords)
        #expect(try await archive.readAll(path("first")) == text(firstText))
        #expect(passwords.count == 2)
    }

    /// Then a part has been delivered, so the reading cannot start again.
    @Test func aWrongPasswordFoundAfterADeliveryFails() async throws {
        let content = Array(firstText.utf8)
        let encrypted = zip([ZipEntry("first", content: content, password: "password")])
        let wrong = plausiblePassword(for: encrypted, nameLength: 5, crc: crc32(content))
        let passwords = Passwords(wrong, "password")
        let archive = try open(encrypted, passwords)
        let source = try await archive.openRead(path("first"), offset: 0)
        await #expect(throws: VFSError.authenticationFailed(reason: "Wrong password for the archive")) {
            while try await source.read(upTo: 10) != nil {}
        }
        #expect(passwords.count == 1)
        // The wrong one is forgotten.
        let next = try await archive.openRead(path("first"), offset: 0)
        #expect(try await next.read(upTo: 9) == text("The first"))
    }

    /// Another entry may have another password, or be damaged.
    @Test func aSourceKeepsThePasswordItStartedWith() async throws {
        let archive = try open(
            zip([
                ZipEntry("a", content: Array("abcdef".utf8), password: "one"),
                ZipEntry("b", content: [1], password: "two"),
            ]), Passwords("one", "two"))
        let a = try await archive.openRead(path("a"), offset: 0)
        #expect(try await a.read(upTo: 3) == text("abc"))
        #expect(try await archive.readAll(path("b")) == Data([1]))
        #expect(try await a.read(upTo: 9) == text("def"))
        #expect(try await a.read(upTo: 9) == nil)
    }

    /// The code at the end of the first entry of an AES zip, whose password passed the first check.
    @Test func aBadAuthenticationCodeIsAWrongPassword() async throws {
        var damaged = aes
        let end = try #require(Data(aes).firstRange(of: Data([0x50, 0x4B, 0x07, 0x08]))).lowerBound
        damaged[end - 1] ^= 1
        let passwords = Passwords("password")
        let archive = try open(damaged, passwords)
        await #expect(throws: VFSError.authenticationFailed(reason: "Wrong password for the archive")) {
            try await archive.readAll(path("first"))
        }
        #expect(passwords.count == 3)
    }

    @Test func anEntryThatIsNotEncryptedNeedsNoPassword() async throws {
        let passwords = Passwords("password")
        let archive = try open(
            zip([ZipEntry("a", content: [1], password: "password"), ZipEntry("b", content: [2])]), passwords)
        #expect(try await archive.readAll(path("b")) == Data([2]))
        #expect(passwords.count == 0)
    }

    @Test func aCompressedZipWithAPasswordCanBeListed() async throws {
        let archive = try open(gzip(aes), Passwords("password"))
        #expect(try await archive.entries(.root).map(\.name.display) == ["first", "second"])
        #expect(try await archive.readAll(path("second")) == text(secondText))
    }

    @Test func theTargetOfAnEncryptedLinkIsNeverUsed() async throws {
        let archive = try open(
            [UInt8](Fixtures.data("archives/encrypted-links.zip")), Passwords("password"))
        // Also when the password is known.
        _ = try await archive.readAll(path("file"))
        let link = try path("link")
        #expect(try await archive.stat(link, followSymlinks: false).kind == .symlink)
        #expect(try await archive.stat(link, followSymlinks: false).symlinkTarget == nil)
        await #expect(throws: VFSError.notFound(link)) { try await archive.stat(link, followSymlinks: true) }
        await #expect(throws: VFSError.notFound(link)) { try await archive.readAll(link) }
    }

    /// One file, `a`, of 16 bytes behind the AES coder 06 F1 07 01. Its name can be read.
    @Test func aFileInAnEncrypted7zIsUnsupported() async throws {
        let header: [UInt8] = [
            0x01, 0x04, 0x06, 0x00, 0x01, 0x09, 0x10, 0x00, 0x07, 0x0B, 0x01, 0x00, 0x01, 0x24, 0x06, 0xF1, 0x07, 0x01,
            0x02, 0x13, 0x00, 0x0C, 0x10, 0x00, 0x08, 0x00, 0x00, 0x05, 0x01, 0x11, 0x05, 0x00, 0x61, 0x00, 0x00, 0x00,
            0x00, 0x00,
        ]
        let start = little(16, 8) + little(header.count, 8) + little(Int(crc32(header)), 4)
        let bytes =
            [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4] + little(Int(crc32(start)), 4) + start
            + Array(repeating: 0xAA, count: 16) + header
        let archive = try open(bytes)
        #expect(try await archive.entries(.root).map(\.name.display) == ["a"])
        await #expect(throws: VFSError.unsupported(operation: "encrypted 7z")) {
            try await archive.readAll(path("a"))
        }
    }

    // MARK: - Damage

    @Test func aDamagedArchiveIsAProtocolViolation() async throws {
        let whole = tar(ustar("a", content: [1]), ustar("b"))
        let archive = try open(Array(whole.prefix(1200)))
        func isViolation(_ error: any Error) -> Bool {
            if case .protocolViolation = error as? VFSError { true } else { false }
        }
        await #expect { try await archive.entries(.root) } throws: { isViolation($0) }
        await #expect { try await archive.readAll(path("a")) } throws: { isViolation($0) }
    }

    @Test func damagedContentIsAProtocolViolation() async throws {
        var bytes = zip([ZipEntry("a", content: Array("content".utf8))])
        bytes[31] ^= 1
        let archive = try open(bytes)
        for _ in 0..<2 {
            await #expect {
                try await archive.readAll(path("a"))
            } throws: {
                if case .protocolViolation = $0 as? VFSError { true } else { false }
            }
        }
    }

    @Test func anUnknownCompressionIsUnsupported() async throws {
        var bytes = zip([ZipEntry("a", content: [1])])
        for method in [8, bytes.count - 22 - 47 + 10] { bytes[method] = 19 }
        let archive = try open(bytes)
        await #expect(throws: VFSError.unsupported(operation: "this compression or encryption method")) {
            try await archive.readAll(path("a"))
        }
    }

    // MARK: - Paths

    @Test func linksAreFollowedInsideTheArchive() async throws {
        let archive = try open(
            tar(
                ustar("d/file", content: [1]), ustar("d/up", type: "2", link: "../other"), ustar("other", content: [2]),
                ustar("folder", type: "2", link: "./d/"), ustar("out", type: "2", link: "../../other"),
                ustar("root", type: "2", link: "/other"), ustar("loop", type: "2", link: "loop")))
        #expect(try await archive.readAll(path("folder/file")) == Data([1]))
        #expect(try await archive.readAll(path("folder/up")) == Data([2]))
        #expect(try await archive.stat(path("folder/up"), followSymlinks: false).kind == .symlink)
        #expect(try await archive.entries(path("folder")).map(\.name.display) == ["file", "up"])
        let entry = try await archive.stat(path("folder"), followSymlinks: true)
        #expect(entry.kind == .directory && entry.name.display == "folder")
        for name in ["out", "root", "loop"] {
            let link = try path(name)
            await #expect(throws: VFSError.notFound(link)) { try await archive.readAll(link) }
        }
    }

    @Test func whatIsNotThereHasItsError() async throws {
        let archive = try open(tar(ustar("file", content: [1]), ustar("d/", type: "5"), ustar("pipe", type: "6")))
        let (missing, file, directory) = (try path("missing"), try path("file"), try path("d"))
        await #expect(throws: VFSError.notFound(missing)) { try await archive.entries(missing) }
        await #expect(throws: VFSError.notFound(missing)) { try await archive.stat(missing, followSymlinks: false) }
        await #expect(throws: VFSError.notFound(missing)) { try await archive.readAll(missing) }
        await #expect(throws: VFSError.notADirectory(file)) { try await archive.entries(file) }
        await #expect(throws: VFSError.isADirectory(directory)) { try await archive.readAll(directory) }
        await #expect(throws: VFSError.unsupported(operation: "openRead")) { try await archive.readAll(path("pipe")) }
        #expect(try await archive.stat(.root, followSymlinks: true).kind == .directory)
    }

    @Test func aMissingContainerIsNotFound() async throws {
        let archive = try open(aes)
        try FileManager.default.removeItem(at: container)
        await #expect(throws: VFSError.notFound(try location.path)) { try await archive.entries(.root) }
    }

    @Test func anArchiveInsideAnArchiveIsUnsupported() throws {
        let inner = Location(fileSystem: .archive(container: try location), path: try path("inner.zip"))
        #expect(throws: VFSError.unsupported(operation: "open an archive inside an archive")) {
            try ArchiveFS(
                container: inner, file: location.path, cache: folder, needCredential: Passwords().answer)
        }
    }

    // MARK: - The index

    @Test func aFolderComesInBatchesInTheOrderOfTheArchive() async throws {
        let names = (0..<2500).map { "f\(($0 * 7) % 2500)" }
        let archive = try open(zip(names.map { ZipEntry($0) }))
        _ = try await archive.stat(path("f1"), followSymlinks: false)
        _ = try? await archive.readAll(path("missing"))  // Waits for the whole index.
        var batches: [[Entry]] = []
        for try await batch in archive.list(.root) { batches.append(batch) }
        #expect(batches.map(\.count) == [1000, 1000, 500])
        #expect(batches.joined().map(\.name.display) == names)
    }

    /// A second lister sees what is there, and both see the end.
    @Test func severalListersShareOneIndex() async throws {
        let gate = Gate()
        let names = (0..<2500).map { "f\($0)" }
        let archive = try open(zip(names.map { ZipEntry($0) }), onBatch: gate.hold)
        var first = archive.list(.root).makeAsyncIterator()
        var second = archive.list(.root).makeAsyncIterator()
        var found = (try await first.next() ?? [], try await second.next() ?? [])
        #expect(found.0.count == 1000 && found.1.count == 1000)
        #expect(try await archive.stat(path("f999"), followSymlinks: false).name.display == "f999")
        gate.open()
        while let batch = try await first.next() { found.0 += batch }
        while let batch = try await second.next() { found.1 += batch }
        #expect(found.0.map(\.name.display) == names)
        #expect(found.1.map(\.name.display) == names)
        // One archive of 2,500 entries has three batches.
        gate.batches.continuation.finish()
        var batches = 0
        for await _ in gate.batches.stream { batches += 1 }
        #expect(batches == 3)
    }

    @Test func everyListerLearnsThatTheIndexFailed() async throws {
        let gate = Gate()
        // It ends inside a header.
        let archive = try open(Array((0..<1500).flatMap { ustar("f\($0)") }.dropLast(100)), onBatch: gate.hold)
        var first = archive.list(.root).makeAsyncIterator()
        var second = archive.list(.root).makeAsyncIterator()
        #expect(try await first.next()?.isEmpty == false)
        #expect(try await second.next()?.isEmpty == false)
        gate.open()
        await #expect(throws: VFSError.self) { while try await first.next() != nil {} }
        await #expect(throws: VFSError.self) { while try await second.next() != nil {} }
        // The next one tries again.
        #expect(try await archive.stat(path("f0"), followSymlinks: false).name.display == "f0")
    }

    @Test func theIndexIsMadeForTheOthersWhenOneListerIsCancelled() async throws {
        let gate = Gate()
        let archive = try open(tar((0..<2500).flatMap { ustar("f\($0)") }), onBatch: gate.hold)
        let cancelled = Task { try await archive.entries(.root) }
        let other = Task { try await archive.entries(.root) }
        await gate.waitForBatch()
        cancelled.cancel()
        _ = try? await cancelled.value
        gate.open()
        #expect(try await other.value.count == 2500)
    }

    @Test func anIndexThatNobodyWaitsForStops() async throws {
        let gate = Gate()
        try Data(tar((0..<2500).flatMap { ustar("f\($0)") })).write(to: container)
        let file = try ArchiveFile(location.path)
        let archive = OpenArchive(file, try file.key())
        let watch = try #require(archive.watch())
        let build = archive.build(
            with: ArchiveIndexer(cache: IndexCache(directory: folder.appending(path: "cache"))), onBatch: gate.hold)
        let waiting = Task { try await watch.first { _ -> Never? in nil } }
        await gate.waitForBatch()
        waiting.cancel()
        await #expect(throws: VFSError.cancelled) { try await waiting.value }
        // At once, although the thread is still held.
        #expect(archive.watch() == nil)
        gate.open()
        await build.value
        #expect(try #require(archive.index.children(of: .root, after: nil, limit: .max)).count < 2500)
    }

    @Test func aChangedArchiveIsIndexedAgain() async throws {
        let archive = try open(tar(ustar("old", content: [1])))
        let source = try await archive.openRead(path("old"), offset: 0)
        // In place, so that the open file changes too.
        let file = try FileHandle(forWritingTo: container)
        try file.write(contentsOf: tar(ustar("new", content: [2]), ustar("more")))
        try file.close()
        #expect(try await archive.entries(.root).map(\.name.display) == ["new", "more"])
        #expect(try await archive.readAll(path("new")) == Data([2]))
        await #expect(throws: VFSError.protocolViolation(detail: "The archive changed while it was open")) {
            try await source.read(upTo: 10)
        }
    }

    // MARK: - Cancelling

    /// Without a look at the flag every one of these calls would come to its end.
    @Test(arguments: [(0, 60_000_000), (1, 0)])
    func aLongCallAsksWhetherItWasCancelled(ordinal: UInt32, offset: UInt64) throws {
        try Data(zeros(megabytes: 64)).write(to: container)
        let file = try ArchiveFile(location.path)
        var reader = EntryReader(file, try file.key())
        let place = EntryReader.Place(ordinal: ordinal, size: nil)
        let questions = Atomic(0)
        #expect(throws: VFSError.cancelled) {
            try reader.read(place, at: offset, upTo: 1, password: nil) {
                questions.add(1, ordering: .relaxed).newValue == 20
            }
        }
        #expect(try reader.read(place, at: offset, upTo: 1, password: nil) { false }.count == 1)
    }

    /// Also when the work does not look at the flag, or waits behind other work.
    @Test func aCancelledCallerGoesOnAtOnce() async throws {
        let queue = ArchiveQueue()
        let gate = Gate()
        let sawIt = AsyncStream<Bool>.makeStream()
        let working = Task {
            try await queue.run { isCancelled in
                gate.hold()
                sawIt.continuation.yield(isCancelled())
            }
        }
        await gate.waitForBatch()
        let waiting = Task { try await queue.run { _ in _ = Issue.record("Cancelled work was started") } }
        for task in [waiting, working] {
            task.cancel()
            await #expect(throws: VFSError.cancelled) { try await task.value }
        }
        gate.open()
        for await saw in sawIt.stream {
            #expect(saw)
            break
        }
        #expect(try await queue.run { _ in 1 } == 1)
    }

    @Test func aCancelledReadEndsAndTheNextOneWorks() async throws {
        let archive = try open(zeros(megabytes: 64))
        let source = try await archive.openRead(path("zeros"), offset: 0)
        let reading = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await source.read(upTo: 1 << 20)
        }
        await #expect(throws: VFSError.cancelled) { try await reading.value }
        #expect(try await archive.readAll(path("after")) == Data([1]))
    }

    // MARK: - What an archive cannot do

    @Test func capabilitiesAreThoseOfTheTable() async throws {
        let archive = try open(aes)
        #expect(
            try await archive.capabilities(at: .root)
                == Capabilities(
                    caseSensitive: true, resumeRead: true, resumeWrite: false, atomicRename: false,
                    sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: false, checksums: [],
                    setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: true,
                    trash: false, freeSpace: false, maxConcurrentOperations: 1, readOnly: true, limited: false))
    }

    @Test func everyChangeIsRefused() async throws {
        let archive = try open(aes)
        let (file, new) = (try path("first"), try path("new"))
        let calls: [(String, () async throws -> Void)] = [
            ("makeName", { _ = try await archive.makeName("new") }),
            ("openWrite", { _ = try await archive.openWrite(new, options: WriteOptions(mode: .create)) }),
            ("createDirectory", { try await archive.createDirectory(new) }),
            ("remove", { try await archive.remove(file) }),
            ("removeMany", { _ = try await archive.removeMany([file]) }),
            ("rename", { try await archive.rename(file, to: new, overwrite: false) }),
            ("setAttributes", { try await archive.setAttributes(file, AttributeChanges(permissions: 0o600)) }),
            ("createSymlink", { try await archive.createSymlink(at: new, target: "first") }),
            ("copyWithinFileSystem", { try await archive.copyWithinFileSystem(file, to: new, progress: nil) }),
            ("trash", { _ = try await archive.trash(file) }),
        ]
        for (name, call) in calls {
            await #expect(throws: VFSError.readOnly, "\(name)") { try await call() }
        }
    }

    @Test func otherOperationsAreUnsupported() async throws {
        let archive = try open(aes)
        let file = try path("first")
        let calls: [(String, () async throws -> Void)] = [
            ("checksum", { _ = try await archive.checksum(file, algorithm: .crc32) }),
            ("freeSpace", { _ = try await archive.freeSpace(at: file) }),
            ("resumableWriteOffset", { _ = try await archive.resumableWriteOffset(file) }),
        ]
        for (name, call) in calls {
            await #expect(throws: VFSError.unsupported(operation: name)) { try await call() }
        }
    }
}
