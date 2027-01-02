import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

/// Holds the thread that calls `hold`, until it is opened.
private final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let held = Atomic(0)

    /// How often `hold` was called.
    var count: Int { held.load(ordering: .relaxed) }

    @Sendable func hold() {
        held.add(1, ordering: .relaxed)
        semaphore.wait()
    }

    func open() { for _ in 0..<1000 { semaphore.signal() } }
}

/// The answers of somebody who thinks about each question until it is answered.
private final class Questions: Sendable {
    private let asked = Atomic(0)
    private let (thinking, continuation) = AsyncStream<Void>.makeStream()

    var count: Int { asked.load(ordering: .relaxed) }

    /// Answers this question and every later one.
    func answer() { continuation.finish() }

    @Sendable func ask(_ request: CredentialRequest) async throws -> Secret {
        asked.add(1, ordering: .relaxed)
        for await _ in thinking {}
        if Task.isCancelled { throw VFSError.cancelled }
        return Secret(bytes: "password".utf8)
    }
}

/// An archive in which the name `name` comes first, and again behind more entries than a batch has.
struct RepeatedName: Sendable, CustomTestStringConvertible {
    enum Change: CaseIterable { case fileToFile, fileToFolder, linkToFolder }

    let change: Change
    /// "" is the root.
    let folder: String

    static let all = Change.allCases.flatMap { change in
        ["", "sub/"].map { RepeatedName(change: change, folder: $0) }
    }

    var testDescription: String { "\(change) in /\(folder)" }
    var name: String { folder + "name" }
    var earlierKind: Entry.Kind { change == .linkToFolder ? .symlink : .file }
    var laterKind: Entry.Kind { change == .fileToFile ? .file : .directory }

    var archive: [UInt8] {
        let earlier = change == .linkToFolder ? ustar(name, type: "2", link: "f0") : ustar(name, content: [1])
        let later =
            change == .fileToFile
            ? ustar(name, content: [2, 2]) : ustar(name + "/", type: "5") + ustar(name + "/inner", content: [3])
        return tar(earlier + (0..<1500).flatMap { ustar(folder + "f\($0)") } + later)
    }
}

@Suite(.timeLimit(.minutes(5))) final class Unit_Archive_Sessions {
    private let folder: URL
    private let container: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "archive-\(UUID().uuidString)")
        container = folder.appending(path: "a.zip")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// The browse session.
    private func open(
        _ archive: [UInt8], questions: Questions = Questions(), onBatch: @escaping @Sendable () -> Void = {},
        onRead: @escaping @Sendable (OpenArchive.Role) -> Void = { _ in }
    ) throws -> ArchiveFS {
        try Data(archive).write(to: container)
        let file = try DiskFileSystem.path(container.path)
        return try ArchiveFS(
            container: Location(fileSystem: .local, path: file), file: file, cache: folder.appending(path: "cache"),
            needCredential: questions.ask, onBatch: onBatch, onRead: onRead)
    }

    @Test func aTransferSessionIsTheSameFileSystem() async throws {
        let browse = try open(tar(ustar("a")))
        let transfer = browse.transferSession()
        #expect(transfer.id == browse.id)
        for session in [browse, transfer, transfer.transferSession()] {
            #expect(try await session.capabilities(at: .root) == ArchiveFS.capabilities)
        }
    }

    // MARK: - Names that come twice

    @Test(arguments: RepeatedName.all)
    func aTransferSessionGivesTheLaterEntryOnce(_ repeated: RepeatedName) async throws {
        let gate = Gate()
        defer { gate.open() }
        let browse = try open(repeated.archive, onBatch: gate.hold)
        let transfer = browse.transferSession()
        let (folder, name) = (try path(repeated.folder), try path(repeated.name))
        let listing = Task { try await transfer.entries(folder) }
        let asking = Task { try await transfer.stat(name, followSymlinks: false) }
        try await waitUntil { gate.count == 1 && browse.waitingForIndex == 2 }
        // The entry is there for who takes the first one, and nevertheless both go on waiting.
        #expect(try await browse.stat(name, followSymlinks: false).kind == repeated.earlierKind)
        #expect(browse.waitingForIndex == 2)
        gate.open()

        let listed = try await listing.value
        #expect(Set(listed.map(\.name)).count == listed.count && listed.count == 1501)
        let entry = try await asking.value
        #expect(listed.first { $0.name.display == "name" } == entry)
        #expect(entry.kind == repeated.laterKind)
        switch repeated.change {
        case .fileToFile:
            #expect(entry.size == 2)
            #expect(try await transfer.readAll(name) == Data([2, 2]))
        case .fileToFolder, .linkToFolder:
            await #expect(throws: VFSError.isADirectory(name)) { try await transfer.readAll(name) }
            #expect(try await transfer.entries(name).map(\.name.display) == ["inner"])
            #expect(try await transfer.readAll(name.appending("inner")) == Data([3]))
        }
    }

    /// What the transfer session must not do: a pane shows the entries as they are found.
    @Test(arguments: RepeatedName.all)
    func aBrowseSessionGivesTheEarlierEntryToo(_ repeated: RepeatedName) async throws {
        let gate = Gate()
        defer { gate.open() }
        let browse = try open(repeated.archive, onBatch: gate.hold)
        let name = try path(repeated.name)
        var batches = browse.list(try path(repeated.folder)).makeAsyncIterator()
        var listed = try await batches.next() ?? []
        #expect(try await browse.stat(name, followSymlinks: false).kind == repeated.earlierKind)
        // Who waits hears of a batch before the gate does.
        try await waitUntil { gate.count == 1 }
        gate.open()
        while let batch = try await batches.next() { listed += batch }
        #expect(
            listed.filter { $0.name.display == "name" }.map(\.kind) == [repeated.earlierKind, repeated.laterKind])
    }

    // MARK: - What the sessions share

    @Test func aTransferDoesNotHoldUpBrowsing() async throws {
        let gate = Gate()
        defer { gate.open() }
        let browse = try open(tar(ustar("large", content: [1, 2, 3]), ustar("small", content: [4]))) {
        } onRead: {
            if $0 == .transfer { gate.hold() }
        }
        let transfer = browse.transferSession()
        let (large, small) = (try path("large"), try path("small"))
        let copying = Task { try await transfer.readAll(large) }
        try await waitUntil { gate.count == 1 }
        #expect(try await withDeadline(.seconds(60)) { try await browse.readAll(small) } == Data([4]))
        #expect(gate.count == 1)
        gate.open()
        #expect(try await copying.value == Data([1, 2, 3]))
    }

    @Test func theIndexIsBuiltOnce() async throws {
        let gate = Gate()
        defer { gate.open() }
        let browse = try open(tar((0..<2500).flatMap { ustar("f\($0)") }), onBatch: gate.hold)
        let transfer = browse.transferSession()
        let tasks = [browse, transfer, browse.transferSession()].map { session in
            Task { try await session.entries(.root).count }
        }
        try await waitUntil { gate.count == 1 && browse.waitingForIndex == 3 }
        gate.open()
        for task in tasks { #expect(try await task.value == 2500) }
        // Another index would announce its entries too, also one from the cache.
        let batches = gate.count
        #expect(try await transfer.entries(.root).count == 2500)
        #expect(try await browse.entries(.root).count == 2500)
        #expect(gate.count == batches)
    }

    // MARK: - Passwords

    private let encrypted = zip([
        ZipEntry("a", content: [1], password: "password"), ZipEntry("b", content: [2], password: "password"),
    ])

    @Test(arguments: [false, true])
    func aPasswordIsKnownToBothSessions(transferIsFirst: Bool) async throws {
        let questions = Questions()
        questions.answer()
        let browse = try open(encrypted, questions: questions)
        let sessions = [browse, browse.transferSession()]
        #expect(try await sessions[transferIsFirst ? 1 : 0].readAll(path("a")) == Data([1]))
        #expect(questions.count == 1)
        #expect(try await sessions[transferIsFirst ? 0 : 1].readAll(path("b")) == Data([2]))
        #expect(questions.count == 1)
    }

    /// Both need the password before it is known.
    @Test func thereIsOneQuestionForBothSessions() async throws {
        let questions = Questions()
        defer { questions.answer() }
        let reads = Mutex<[OpenArchive.Role]>([])
        let browse = try open(encrypted, questions: questions) {
        } onRead: { role in
            reads.withLock { $0.append(role) }
        }
        let transfer = browse.transferSession()
        let (a, b) = (try path("a"), try path("b"))
        let first = Task { try await browse.readAll(a) }
        let second = Task { try await transfer.readAll(b) }
        try await waitUntil { questions.count > 0 && reads.withLock { $0.count } == 2 }
        questions.answer()
        #expect(try await first.value == Data([1]))
        #expect(try await second.value == Data([2]))
        #expect(questions.count == 1)
    }

    /// The one who waited for the answer to the question of another then asks.
    @Test func aCancelledQuestionIsAskedForTheOther() async throws {
        let questions = Questions()
        defer { questions.answer() }
        let reads = Mutex<[OpenArchive.Role]>([])
        let browse = try open(encrypted, questions: questions) {
        } onRead: { role in
            reads.withLock { $0.append(role) }
        }
        let transfer = browse.transferSession()
        let (a, b) = (try path("a"), try path("b"))
        let first = Task { try await browse.readAll(a) }
        try await waitUntil { questions.count == 1 }
        let second = Task { try await transfer.readAll(b) }
        try await waitUntil { reads.withLock { $0.contains(.transfer) } }
        first.cancel()
        await #expect(throws: VFSError.cancelled) { try await first.value }
        try await waitUntil { questions.count == 2 }
        questions.answer()
        #expect(try await second.value == Data([2]))
        #expect(questions.count == 2)
    }

    // MARK: - Cancelling

    @Test(arguments: [false, true])
    func aCancelledListEndsAtOnce(isTransfer: Bool) async throws {
        let gate = Gate()
        defer { gate.open() }
        let browse = try open(tar((0..<2500).flatMap { ustar("f\($0)") }), onBatch: gate.hold)
        let session = isTransfer ? browse.transferSession() : browse
        let listing = Task { try await session.entries(.root) }
        try await waitUntil { gate.count == 1 && browse.waitingForIndex == 1 }
        listing.cancel()
        // The thread that makes the index is still held. A stream ends for a cancelled reader without an error.
        #expect(try await listing.value.count < 2500)
        try await waitUntil { browse.waitingForIndex == 0 }
        gate.open()
        #expect(try await session.entries(.root).count == 2500)
    }

    @Test(arguments: [false, true])
    func aCancelledStatEndsAtOnce(isTransfer: Bool) async throws {
        let gate = Gate()
        defer { gate.open() }
        let browse = try open(tar((0..<2500).flatMap { ustar("f\($0)") }), onBatch: gate.hold)
        let session = isTransfer ? browse.transferSession() : browse
        let last = try path("f2499")
        let asking = Task { try await session.stat(last, followSymlinks: false) }
        try await waitUntil { gate.count == 1 && browse.waitingForIndex == 1 }
        asking.cancel()
        await #expect(throws: VFSError.cancelled) { try await asking.value }
        #expect(browse.waitingForIndex == 0)
        gate.open()
        #expect(try await session.stat(last, followSymlinks: false).name.display == "f2499")
    }
}
