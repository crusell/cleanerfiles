import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window over /left and /right with a staging folder on disk, whose engine waits for the answers of the test.
@MainActor
private final class PromisedDrop {
    let root = FileManager.default.temporaryDirectory.appending(path: "promised-\(UUID().uuidString)")
    let double = JobEngineDouble()
    let staging: DropStaging
    let folder: DropStaging.Folder
    let transfers: TransferQueueModel
    let target: Location
    /// nil once it has been closed.
    var window: WindowModel?
    /// Whether the mark was there, for every submit, at the moment when it was sent.
    let marks = Recorder<Bool>()

    init(readOnly: Bool = false, target: Location? = nil) async throws {
        let drops = root.appending(path: "Drops")
        staging = DropStaging(directory: drops)
        folder = try await staging.makeFolder()
        self.target = try target ?? location("right")
        let (engine, marks, mark) = (double.engine, marks, folder.url.appendingPathExtension("job"))
        transfers = TransferQueueModel(
            engine: JobEngine(
                send: {
                    if case .submit = $0 { marks.append(isItem(mark)) }
                    return try await engine.send($0)
                }, status: engine.status, renewSession: engine.renewSession, allowRelaunch: engine.allowRelaunch))
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("left"))),
            second: PaneModel(tab: TabModel(location: try location("right"))), transfers: transfers, staging: staging)
        window.fileCommands.fileSystem = {
            var capabilities = Capabilities.inMemoryDefault
            capabilities.readOnly = readOnly
            return InMemoryFileSystem(id: $0) { [capabilities] _ in capabilities }
        }
        self.window = window
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var isStaged: Bool { isItem(folder.url) }
    var isMarked: Bool { isItem(folder.url.appendingPathExtension("job")) }
    var prompt: FileCommandPrompt.Kind? { window?.fileCommands.prompt?.kind }
    var specs: [JobSpec] { double.requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }

    /// As another app writes them.
    func write(_ names: String...) throws -> [URL] {
        try names.map {
            let url = folder.url.appending(path: $0)
            try Data("x".utf8).write(to: url)
            return url
        }
    }

    func moveOfStaged(_ names: String...) throws -> JobSpec {
        let folder = try VFSPath(components: folder.url.path.split(separator: "/").map { name(String($0)) })
        let sources = try names.map {
            SourceRef(location: Location(fileSystem: .local, path: try folder.appending(name($0))))
        }
        return JobSpec(
            operation: .move(sources: sources, destinationDirectory: target), conflictPolicy: .ask, origin: .dragAndDrop
        )
    }

    func drop(_ received: [URL], failed: Int = 0) throws -> Task<Void, Never> {
        try #require(window).fileCommands.dropPromised(received, failed: failed, in: folder, to: target)
    }

    /// Drops what the engine takes as a running job.
    func dropTaken(_ received: [URL], failed: Int = 0) async throws -> JobID {
        let (id, dropped) = (UUID(), try drop(received, failed: failed))
        try await double.nextSubmit().reply(.jobID(id))
        try await double.next(.listJobs).reply(.jobs([transferJob(id, .running)]))
        await dropped.value
        try await until { self.transfers.job(id) != nil }
        return id
    }

    func end(_ id: JobID, _ state: JobState) async throws {
        try await transfers.load([transferJob(id, state, revision: 1)], from: double)
    }
}

/// Whether there is an item, also a link that leads nowhere.
private func isItem(_ url: URL) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
}

@MainActor
extension Unit_App_PromiseStaging {
    // MARK: - From the folder to one job

    @Test("A file that exists is asked about whatever the setting says, because a skipped one would stay in the cache")
    func alwaysAsks() async throws {
        let fixture = try await PromisedDrop()
        fixture.window?.settings.whenFileExists = .skip
        _ = try await fixture.dropTaken(try fixture.write("a"))
        #expect(fixture.specs.map(\.conflictPolicy) == [.ask])
    }

    @Test("What was received is one move, and the folder has its mark before the engine hears of it")
    func oneMove() async throws {
        let fixture = try await PromisedDrop()
        _ = try await fixture.dropTaken(try fixture.write("a", "b c"))
        #expect(try fixture.specs == [fixture.moveOfStaged("a", "b c")])
        #expect(fixture.marks.values == [true])
        #expect(fixture.isStaged && fixture.isMarked)
        #expect(fixture.prompt == nil)
    }

    @Test("A job that the engine refuses leaves neither folder nor mark")
    func refusedSubmit() async throws {
        let fixture = try await PromisedDrop()
        let dropped = try fixture.drop(try fixture.write("a"), failed: 1)
        try await fixture.double.nextSubmit().fail(.insufficientSpace)
        await dropped.value
        #expect(!fixture.isStaged && !fixture.isMarked)
        #expect(fixture.prompt == .failed(.move, .insufficientSpace))
        let commands = try #require(fixture.window).fileCommands
        commands.dismiss(try #require(commands.prompt).id)
        #expect(fixture.prompt == nil, "Nothing else is said")
    }

    @Test(
        "When the job has moved everything, the folder goes, also when the window has gone", arguments: [true, false])
    func completed(isOpen: Bool) async throws {
        let fixture = try await PromisedDrop()
        let files = try fixture.write("a")
        let id = try await fixture.dropTaken(files)
        if !isOpen { fixture.window = nil }
        try FileManager.default.removeItem(at: files[0])
        #expect(fixture.isStaged)
        try await fixture.end(id, .completed)
        try await until { !fixture.isStaged && !fixture.isMarked }
    }

    @Test("What the job has not moved stays, with the mark", arguments: [JobState.failed, .cancelled, .completed])
    func keepsTheRest(state: JobState) async throws {
        let fixture = try await PromisedDrop()
        let files = try fixture.write("a", "b")
        let id = try await fixture.dropTaken(files)
        try FileManager.default.removeItem(at: files[0])
        try await fixture.end(id, state)
        try await until { fixture.window?.fileCommands.followed.isEmpty == true }
        try await fixture.double.settle()
        // Behind whatever the end of the job has asked for.
        _ = await fixture.staging.received(files, in: fixture.folder)
        #expect(isItem(files[1]) && fixture.isMarked)
    }

    @Test("Without a file there is no job, and the user is told", arguments: [0, 2])
    func nothingReceived(failed: Int) async throws {
        let fixture = try await PromisedDrop()
        let missing = fixture.folder.url.appending(path: "missing")
        await (try fixture.drop(failed == 0 ? [missing] : [], failed: failed)).value
        try await fixture.double.settle()
        #expect(fixture.specs.isEmpty)
        #expect(fixture.prompt == .promisedFilesMissing(all: true))
        #expect(!fixture.isStaged && !fixture.isMarked)
    }

    @Test("When some files fail, the others are moved and one alert says so")
    func someFailed() async throws {
        let fixture = try await PromisedDrop()
        _ = try await fixture.dropTaken(try fixture.write("a"), failed: 3)
        #expect(try fixture.specs == [fixture.moveOfStaged("a")])
        #expect(fixture.prompt == .promisedFilesMissing(all: false))
        let commands = try #require(fixture.window).fileCommands
        commands.dismiss(try #require(commands.prompt).id)
        #expect(fixture.prompt == nil)
    }

    @Test("A file outside the folder is not in the job, and counts as one that did not arrive")
    func escaping() async throws {
        let fixture = try await PromisedDrop()
        let outside = fixture.root.appending(path: "outside")
        try Data("x".utf8).write(to: outside)
        let escape = try #require(URL(string: fixture.folder.url.absoluteString + "../../outside"))
        _ = try await fixture.dropTaken([escape, outside] + (try fixture.write("a")))
        #expect(try fixture.specs == [fixture.moveOfStaged("a")])
        #expect(fixture.prompt == .promisedFilesMissing(all: false))
        #expect(isItem(outside))
    }

    @Test("A folder that can no longer be written to or reached gets no job", arguments: [true, false])
    func refusedTarget(readOnly: Bool) async throws {
        let fixture = try await PromisedDrop(
            readOnly: readOnly, target: readOnly ? nil : location("right", in: .connection(UUID())))
        await (try fixture.drop(try fixture.write("a"))).value
        try await fixture.double.settle()
        #expect(fixture.specs.isEmpty)
        #expect(fixture.prompt == .failed(.move, readOnly ? .readOnly : .connectionLost))
        #expect(!fixture.isStaged && !fixture.isMarked)
    }

    @Test("Without the mark there is no job")
    func noMark() async throws {
        let fixture = try await PromisedDrop()
        let files = try fixture.write("a")
        let drops = fixture.root.appending(path: "Drops")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: drops.path)
        await (try fixture.drop(files)).value
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: drops.path)
        try await fixture.double.settle()
        #expect(fixture.specs.isEmpty)
        guard case .failed(.move, _) = fixture.prompt else {
            Issue.record("No failure is shown")
            return
        }
    }
}
