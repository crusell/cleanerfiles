import Credentials
import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A window over /left and /right, whose engine waits for the answers of the test. "/" and /Volumes/usb are volumes.
@MainActor
struct DropFixture {
    let double = JobEngineDouble()
    let pasteboard = FakePasteboard()
    let window: WindowModel
    var commands: FileCommandsModel { window.fileCommands }
    var left: TabModel { window.panes.first.currentTab }
    /// Every call of `isOneVolume`.
    let compared = Recorder<[VFSPath]>()
    /// Every folder whose capabilities were asked for.
    let asked = Recorder<VFSPath>()
    private let connected = Recorder<FileSystemID>()

    init(
        isOneVolume: Bool = true, readOnly: Bool = false, symlinks: Bool = true, in fileSystem: FileSystemID = .local
    ) throws {
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("left", in: fileSystem))),
            second: PaneModel(tab: TabModel(location: try location("right", in: fileSystem))),
            transfers: TransferQueueModel(engine: double.engine), pasteboard: PasteboardModel(pasteboard))
        commands.mountPoints = { [.root, try! path("Volumes", "usb")] }
        commands.isOneVolume = { [compared] items, folder in
            compared.append(items + [folder])
            return isOneVolume
        }
        commands.isConnected = { [connected] in $0 == .local || connected.values.contains($0) }
        commands.fileSystem = { [asked] id in
            InMemoryFileSystem(id: id) { path in
                asked.append(path)
                var capabilities = Capabilities.inMemoryDefault
                capabilities.readOnly = readOnly
                capabilities.symlinks = symlinks
                return capabilities
            }
        }
    }

    func connect(_ fileSystem: FileSystemID) { connected.append(fileSystem) }

    var specs: [JobSpec] { double.requests.compactMap { if case .submit(let spec) = $0 { spec } else { nil } } }

    /// Drops, and waits until all that comes of it has come.
    func drop(
        _ items: [Location], allowed: Set<FileOperation> = [.move, .copy, .link],
        _ choice: OperationChoice = .automatic, in folder: Location
    ) async throws {
        try await drop(items.map(DropSource.location), allowed: allowed, choice, in: folder)
    }

    func drop(
        _ sources: [DropSource], allowed: Set<FileOperation> = [.move, .copy, .link],
        _ choice: OperationChoice = .automatic, in folder: Location
    ) async throws {
        commands.drop(sources, allowed: allowed, choice: choice, in: folder)
        try await settled()
    }

    /// Until there is a job or a prompt, and then for a while longer.
    func settled() async throws {
        let before = specs.count
        try? await until { specs.count > before || commands.prompt != nil }
        try await double.settle()
    }

    func badge(
        _ items: [Location], allowed: Set<FileOperation> = [.move, .copy, .link],
        _ choice: OperationChoice = .automatic, in folder: Location
    ) -> Result<FileOperation, DropRefusal> {
        commands.operation(for: items.map(DropSource.location), allowed: allowed, choice: choice, in: folder)
            .map(\.operation)
    }
}

func copyOf(_ items: [Location], to folder: Location) -> JobSpec.Operation {
    .copy(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder)
}

func moveOf(_ items: [Location], to folder: Location) -> JobSpec.Operation {
    .move(sources: items.map { SourceRef(location: $0) }, destinationDirectory: folder)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_DropToJob {
    private let a: Location
    private let b: Location
    private let folder: Location

    init() throws {
        a = try location("left", "a")
        b = try location("left", "b")
        folder = try location("right")
    }

    // MARK: - Which operation

    @Test("The modifier keys")
    func keys() {
        #expect(OperationChoice(option: false, command: false, control: false) == .automatic)
        #expect(OperationChoice(option: false, command: false, control: true) == .automatic)
        #expect(OperationChoice(option: true, command: false, control: false) == .copy)
        #expect(OperationChoice(option: true, command: true, control: false) == .copy)
        #expect(OperationChoice(option: false, command: true, control: false) == .move)
        #expect(OperationChoice(option: true, command: false, control: true) == .link)
    }

    @Test("A drop is one job: a move on one volume, otherwise a copy", arguments: [true, false])
    func automatic(isOneVolume: Bool) async throws {
        let fixture = try DropFixture(isOneVolume: isOneVolume)
        try await fixture.drop([a, b], in: folder)
        let operation = isOneVolume ? moveOf([a, b], to: folder) : copyOf([a, b], to: folder)
        #expect(fixture.specs == [JobSpec(operation: operation, conflictPolicy: .ask, origin: .dragAndDrop)])
        #expect(fixture.compared.values == [[a.path, b.path, folder.path]])
        #expect(fixture.commands.prompt == nil)
    }

    @Test("While the window shows a sheet, it takes no drop")
    func sheet() throws {
        let fixture = try DropFixture()
        fixture.window.hasSheet = true
        #expect(fixture.badge([a], in: folder) == .failure(.notAvailable))
        fixture.window.hasSheet = false
        #expect(fixture.badge([a], in: folder) == .success(.move))
    }

    @Test("Option copies, on one volume too, and looks at no device number")
    func option() async throws {
        let fixture = try DropFixture()
        try await fixture.drop([a], .copy, in: folder)
        #expect(fixture.specs.map(\.operation) == [copyOf([a], to: folder)])
        #expect(fixture.compared.values.isEmpty)
    }

    @Test("Command moves on one volume, and between two it submits nothing and says why")
    func command() async throws {
        let one = try DropFixture()
        try await one.drop([a], .move, in: folder)
        #expect(one.specs.map(\.operation) == [moveOf([a], to: folder)])
        let two = try DropFixture(isOneVolume: false)
        try await two.drop([a], .move, in: folder)
        #expect(two.specs.isEmpty)
        #expect(two.commands.prompt?.kind == .moveNeedsOneVolume)
    }

    @Test("Between two file systems a drop copies, and a forced move is refused without a look at device numbers")
    func twoFileSystems() async throws {
        let server = FileSystemID.connection(UUID())
        let item = try location("x", "a", in: server)
        let fixture = try DropFixture()
        fixture.connect(server)
        #expect(fixture.badge([item], in: folder) == .success(.copy))
        try await fixture.drop([item], in: folder)
        #expect(fixture.specs.map(\.operation) == [copyOf([item], to: folder)])
        try await fixture.drop([item], .move, in: folder)
        #expect(fixture.specs.count == 1)
        #expect(fixture.commands.prompt?.kind == .moveNeedsOneVolume)
        #expect(fixture.compared.values.isEmpty)
    }

    @Test("Inside one connection a drop moves, and needs no device numbers")
    func oneServer() async throws {
        let server = FileSystemID.connection(UUID())
        let (item, folder) = (try location("x", "a", in: server), try location("y", in: server))
        let fixture = try DropFixture(isOneVolume: false)
        fixture.connect(server)
        #expect(fixture.badge([item], in: folder) == .success(.move))
        try await fixture.drop([item], in: folder)
        #expect(fixture.specs.map(\.operation) == [moveOf([item], to: folder)])
        #expect(fixture.compared.values.isEmpty)
    }

    @Test("A source that allows no move is copied, and refused when a move is forced")
    func sourceMask() async throws {
        let fixture = try DropFixture()
        #expect(fixture.badge([a], allowed: [.copy], in: folder) == .success(.copy))
        #expect(fixture.badge([a], allowed: [.copy], .move, in: folder) == .failure(.notAllowedBySource))
        try await fixture.drop([a], allowed: [.copy], in: folder)
        #expect(fixture.specs.map(\.operation) == [copyOf([a], to: folder)])
        try await fixture.drop([a], allowed: [.copy], .move, in: folder)
        #expect(fixture.specs.count == 1)
        #expect(fixture.commands.prompt?.kind == .failed(.move, .unsupported(operation: "drop")))
    }

    @Test("A source that allows only a move is moved on one volume and never between two")
    func moveOnly() async throws {
        let usb = try location("Volumes", "usb", "a")
        let fixture = try DropFixture(isOneVolume: false)
        #expect(fixture.badge([a], allowed: [.move], in: folder) == .success(.move))
        #expect(fixture.badge([usb], allowed: [.move], in: folder) == .failure(.notAllowedBySource))
        try await fixture.drop([usb], allowed: [.move], in: folder)
        #expect(fixture.specs.isEmpty)
        #expect(fixture.commands.prompt?.kind == .failed(.copy, .unsupported(operation: "drop")))
    }

    // MARK: - Links

    @Test("Control and Option make links in one job, each named like its item and with its absolute path")
    func links() async throws {
        let fixture = try DropFixture()
        try await fixture.drop([a, b], .link, in: folder)
        let links = [
            SymlinkSpec(at: try location("right", "a"), target: "/left/a"),
            SymlinkSpec(at: try location("right", "b"), target: "/left/b"),
        ]
        #expect(
            fixture.specs == [
                JobSpec(operation: .createSymlink(links: links), conflictPolicy: .ask, origin: .dragAndDrop)
            ])
    }

    @Test("Where the folder can have no links, or is on another file system, Control and Option are ignored")
    func noLinks() async throws {
        let fixture = try DropFixture(symlinks: false)
        try await fixture.drop([a], .link, in: folder)
        #expect(fixture.specs.map(\.operation) == [moveOf([a], to: folder)])
        let server = FileSystemID.connection(UUID())
        let other = try DropFixture()
        other.connect(server)
        let target = try location("y", in: server)
        try await other.drop([a], .link, in: target)
        #expect(other.specs.map(\.operation) == [copyOf([a], to: target)])
    }

    @Test("A path that is not UTF-8 makes no link, and nothing else either")
    func linkToBytes() async throws {
        let fixture = try DropFixture()
        let bytes = FileName(raw: Data([0x61, 0xFF]))
        let item = Location(fileSystem: .local, path: try a.path.parent!.appending(bytes))
        try await fixture.drop([b, item], .link, in: folder)
        #expect(fixture.specs.isEmpty)
        #expect(fixture.commands.prompt?.kind == .failed(.link, .nameInvalid(bytes.display)))
    }

    // MARK: - Refusals

    @Test("A read-only folder refuses, in the badge once that is known, and after the drop with a reason")
    func readOnly() async throws {
        let fixture = try DropFixture(readOnly: true)
        #expect(fixture.badge([a], in: folder) == .success(.move), "Not known yet")
        for _ in 0..<3 { fixture.commands.prepareDrop(in: folder) }
        try await until { fixture.badge([a], in: folder) == .failure(.readOnly) }
        #expect(fixture.asked.values == [folder.path])
        try await fixture.drop([a], .copy, in: folder)
        #expect(fixture.specs.isEmpty)
        #expect(fixture.commands.prompt?.kind == .failed(.copy, .readOnly))
    }

    @Test("When a drag is over, what the folder allowed is forgotten, and an answer that comes later is not kept")
    func forgets() async throws {
        let fixture = try DropFixture(readOnly: true)
        fixture.commands.prepareDrop(in: folder)
        try await until { fixture.badge([a], in: folder) == .failure(.readOnly) }
        fixture.commands.forgetHover()
        #expect(fixture.badge([a], in: folder) == .success(.move))

        fixture.commands.prepareDrop(in: folder)
        fixture.commands.forgetHover()
        try await until { fixture.asked.values.count == 2 }
        try await fixture.double.settle()
        #expect(fixture.commands.hoverCapabilities.isEmpty)
    }

    @Test("One folder that is read-only says nothing about another one")
    func readOnlyIsPerFolder() async throws {
        let fixture = try DropFixture()
        fixture.commands.fileSystem = { _ in
            InMemoryFileSystem { path in
                var capabilities = Capabilities.inMemoryDefault
                capabilities.readOnly = path == .root
                return capabilities
            }
        }
        let root = Location(fileSystem: .local, path: .root)
        fixture.commands.prepareDrop(in: root)
        fixture.commands.prepareDrop(in: folder)
        try await until { fixture.badge([a], in: root) == .failure(.readOnly) }
        try await fixture.double.settle()
        #expect(fixture.badge([a], in: folder) == .success(.move))
    }

    @Test("A folder on a server that is not connected refuses, and is not asked")
    func notConnected() async throws {
        let fixture = try DropFixture()
        let target = try location("y", in: .connection(UUID()))
        fixture.commands.prepareDrop(in: target)
        #expect(fixture.badge([a], in: target) == .failure(.notConnected))
        try await fixture.drop([a], in: target)
        #expect(fixture.specs.isEmpty && fixture.asked.values.isEmpty)
        #expect(fixture.commands.prompt?.kind == .failed(.copy, .connectionLost))
    }

    @Test("A folder that is a dragged item, or inside one, refuses", arguments: [OperationChoice.automatic, .copy])
    func intoItself(choice: OperationChoice) async throws {
        let item = try location("left", "folder")
        for target in [item, try location("left", "folder", "deep", "er")] {
            let fixture = try DropFixture()
            #expect(fixture.badge([a, item], choice, in: target) == .failure(.intoItself))
            try await fixture.drop([a, item], choice, in: target)
            #expect(fixture.specs.isEmpty)
            guard case .failed(_, .nameInvalid) = fixture.commands.prompt?.kind else {
                Issue.record("No reason is shown")
                return
            }
        }
        let fixture = try DropFixture()
        let sibling = try location("left", "folder 2")
        #expect(fixture.badge([item], in: sibling) == .success(.move), "Only the name begins the same")
    }

    @Test("A folder does not spring open under its own drag, whatever else is the matter with it")
    func springLoading() async throws {
        let fixture = try DropFixture(readOnly: true)
        let item = try location("left", "folder")
        func opens(_ items: [Location], in folder: Location) -> Bool {
            fixture.commands.operation(
                for: items.map(DropSource.location), allowed: [.copy], choice: .automatic, in: folder
            ).allowsSpringLoading
        }
        fixture.commands.prepareDrop(in: item)
        try await until { fixture.badge([a], in: item) == .failure(.readOnly) }
        #expect(opens([a], in: item))
        #expect(!opens([item], in: item) && !opens([], in: item))
        let remote = try location("y", in: .connection(UUID()))
        #expect(opens([a], in: remote))
        #expect(!opens([remote], in: remote))
    }

    @Test(
        "The folder that one of the items is in already refuses, whatever the keys say",
        arguments: [OperationChoice.automatic, .copy, .move, .link])
    func sameFolder(choice: OperationChoice) async throws {
        let fixture = try DropFixture()
        let items = [try location("x", "c"), a]
        #expect(fixture.badge(items, choice, in: try location("left")) == .failure(.alreadyThere))
        try await fixture.drop(items, choice, in: try location("left"))
        #expect(fixture.specs.isEmpty)
        guard case .failed(_, .alreadyExists) = fixture.commands.prompt?.kind else {
            Issue.record("No reason is shown")
            return
        }
    }

    @Test("Without items or without an engine there is no drop")
    func nothing() async throws {
        let fixture = try DropFixture()
        #expect(fixture.badge([], in: folder) == .failure(.notAvailable))
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: a)), second: PaneModel(tab: TabModel(location: folder)))
        let result = window.fileCommands.operation(
            for: [.location(a)], allowed: [.copy], choice: .automatic, in: folder)
        #expect(result == .failure(.notAvailable))
    }

    @Test("A folder that cannot say what it allows gives a reason and no job")
    func capabilitiesFail() async throws {
        let fixture = try DropFixture()
        fixture.commands.fileSystem = { _ in nil }
        try await fixture.drop([a], in: folder)
        #expect(fixture.specs.isEmpty)
        #expect(fixture.commands.prompt?.kind == .failed(.copy, .unsupported(operation: "drop")))
    }

    // MARK: - The badge

    @Test("The badge goes by the longest mount point, and the drop by the device")
    func badge() async throws {
        let usb = try location("Volumes", "usb", "a")
        let fixture = try DropFixture(isOneVolume: false)
        #expect(fixture.badge([a], in: folder) == .success(.move))
        #expect(fixture.badge([a, usb], in: folder) == .success(.copy))
        #expect(fixture.badge([usb], in: try location("Volumes", "usb", "x")) == .success(.move))
        #expect(fixture.badge([usb], .move, in: folder) == .success(.move), "The drop says why not")
        for (item, isRefused) in [(usb, true), (a, false)] {
            let offer = try fixture.commands.operation(
                for: [.location(item)], allowed: [.move, .copy], choice: .move, in: folder
            ).get()
            #expect(offer == DropOffer(operation: .move, isRefusedAtDrop: isRefused))
        }
        #expect(fixture.compared.values.isEmpty)
        try await fixture.drop([a], in: folder)
        #expect(fixture.specs.map(\.operation) == [copyOf([a], to: folder)])
    }

    @Test("The badge follows the volumes, and what another volume allowed is forgotten")
    func volumesChange() async throws {
        let usb = try location("Volumes", "usb", "a")
        let fixture = try DropFixture(readOnly: true)
        fixture.commands.prepareDrop(in: folder)
        try await until { fixture.badge([usb], in: folder) == .failure(.readOnly) }
        fixture.commands.mountPoints = { [.root] }
        #expect(fixture.badge([usb], in: folder) == .success(.move))
    }

    // MARK: - Untrusted input

    @Test(
        "A URL that is no absolute URL of a local file is ignored",
        arguments: [
            "file:left/a", "left/a", "/left/a", "http://localhost/left/a", "ftp:///left/a", "file://server/left/a",
            "file:///left/../etc/a", "file:///left/%2e%2e/a", "file:///left/./a", "file:///left%2Fa",
            "file:///left/a%00b", "file:///left/%FF", "file:///left/%zz", "file:///left/a b", "file:", "file://", "",
            "file:///left/a?b", "file:///left/a#b", "file:///.file/id=", "file:///.file/id=1/../../left/a",
            "file:///.file/id=1.2/a", "file:///.file/a",
        ])
    func badURLs(text: String) { #expect(DropSource(fileURL: text) == nil) }

    @Test("A file URL gives the path in its own bytes")
    func goodURLs() throws {
        for text in [
            "file:///left/a", "file://localhost/left/a", "FILE://LOCALHOST/left/a", "file:/left/a", "file:///left/a/",
        ] {
            #expect(DropSource(fileURL: text) == .location(a), "\(text)")
        }
        let decomposed = try location("e\u{301} =%2F?#;")
        #expect(
            DropSource(fileURL: "file:///e%CC%81%20=%252F%3F%23;") == .location(decomposed))
        #expect(DropSource(fileURL: try #require(fileURL(decomposed.path)).absoluteString) == .location(decomposed))
    }

    @Test("Private data is checked like a file URL, and broken or oversized data is ignored")
    func privateData() throws {
        let window = UUID()
        let data = try #require(DraggedLocation(location: a, window: window).pasteboardData)
        #expect(DropSource(privateData: data) == .location(a))
        #expect(DropSource(privateData: Data()) == nil)
        #expect(DropSource(privateData: data.dropLast()) == nil)
        #expect(DropSource(privateData: data + Data(repeating: UInt8(ascii: " "), count: 70_000)) == nil)

        let text = String(decoding: data, as: UTF8.self)
        func encoded(_ name: String) -> String { Data(name.utf8).base64EncodedString() }
        #expect(text.contains(encoded("left")))
        for name in ["..", ".", "a/b", "", "a\0"] {
            let bad = text.replacing("\"\(encoded("left"))\"", with: "\"\(encoded(name))\"")
            #expect(bad != text && DropSource(privateData: Data(bad.utf8)) == nil, "\(name)")
        }
        let reference = try #require(
            DraggedLocation(location: try location(".file", "id=1.2", "x"), window: window).pasteboardData)
        #expect(DropSource(privateData: reference) == nil)

        // A name for the user that is not that of the file.
        let liar = Location(
            fileSystem: .local, path: try VFSPath(components: [FileName(raw: Data("a".utf8), display: "b")]))
        let lie = try #require(DraggedLocation(location: liar, window: window).pasteboardData)
        #expect(DropSource(privateData: lie)?.location?.path.name == "a")
    }

    @Test("A location on a server that is not connected is ignored, and the others are dropped")
    func unknownConnection() async throws {
        let fixture = try DropFixture()
        let item = try location("x", in: .connection(UUID()))
        #expect(fixture.badge([item], in: folder) == .failure(.notAvailable))
        try await fixture.drop([item, a], in: folder)
        #expect(fixture.specs.map(\.operation) == [moveOf([a], to: folder)])
        try await fixture.drop([item], in: folder)
        #expect(fixture.specs.count == 1)
        #expect(fixture.commands.prompt?.kind == .failed(.copy, .unsupported(operation: "drop")))
    }

    @Test("An item that is dropped twice is in the job once")
    func duplicates() async throws {
        let fixture = try DropFixture()
        try await fixture.drop([a, b, a], in: folder)
        #expect(fixture.specs.map(\.operation) == [moveOf([a, b], to: folder)])
    }

    @Test("An item that is named by its numbers is found when it is dropped, and then checked like the others")
    func fileReference() async throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = scratch.appending(path: "a file=1")
        try Data().write(to: file)
        let reference = try #require(CFURLCreateFileReferenceURL(nil, file as CFURL, nil)?.takeRetainedValue())
        let text = CFURLGetString(reference)! as String
        try #require(text.hasPrefix("file:///.file/id="))
        let source = try #require(DropSource(fileURL: text))
        #expect(source.location == nil, "Nothing has looked for it")

        let fixture = try DropFixture()
        #expect(
            fixture.commands.operation(for: [source], allowed: [.move, .copy], choice: .automatic, in: folder)
                == .success(DropOffer(operation: .move, isRefusedAtDrop: false)))
        let gone = try #require(DropSource(fileURL: "file:///.file/id=1.999999999999999"))
        try await fixture.drop([gone, source], in: folder)
        guard case .move(let sources, _)? = fixture.specs.first?.operation, fixture.specs.count == 1 else {
            Issue.record("No move")
            return
        }
        #expect(sources.map(\.location.path.name) == ["a file=1"])
        // Into the folder that it is in, which only the drop can find out.
        let parent = Location(fileSystem: .local, path: try #require(sources.first?.location.path.parent))
        try await fixture.drop([source], in: parent)
        #expect(fixture.specs.count == 1)
        #expect(
            fixture.commands.prompt?.kind == .failed(.move, .alreadyExists(try #require(sources.first).location.path)))
    }

    // MARK: - The main window

    @Test("In a main window the volumes are those of the system, and only a connected server counts")
    func mainWindow() async throws {
        let usb = try path("Volumes", "usb")
        let services = testServices(
            InMemoryFileSystem(),
            volumes: {
                AsyncStream {
                    $0.yield([.root: MountedVolume(name: "Mac"), usb: MountedVolume(name: "USB")])
                    $0.finish()
                }
            })
        let connections = ConnectionStates()
        let coordinator = PromptCoordinator(
            prompts: PromptQueue(), connections: connections,
            credentials: CredentialStore(keychain: InMemoryKeychain()))
        let pasteboard = PasteboardModel()
        let windows = MainWindows(arguments: [], services: services, coordinator: coordinator, pasteboard: pasteboard) {
            _ in
        }
        let (main, other) = (windows.window(UUID()), windows.window(UUID()))
        #expect(main.model.pasteboard === pasteboard && other.model.pasteboard === pasteboard)
        let commands = main.model.fileCommands
        try await until { commands.mountPoints() == [.root, usb] }
        let id = UUID()
        #expect(commands.isConnected(.local) && !commands.isConnected(.connection(id)))
        connections.add(id)
        #expect(!commands.isConnected(.connection(id)), "Connecting")
        #expect(connections.change(id, to: .connected))
        #expect(commands.isConnected(.connection(id)))
        #expect(!commands.isConnected(.archive(container: a)))
    }

    // MARK: - The end of a job

    private func submit(
        _ fixture: DropFixture, _ ends: Recorder<JobState?>
    ) -> Task<Result<JobID, VFSError>, Never> {
        fixture.commands.submit(copyOf([a], to: folder), for: .copy, onEnd: { ends.append($0?.state) })
    }

    @Test("The end of a job is told once, whatever it was", arguments: [JobState.completed, .failed])
    func onEnd(state: JobState) async throws {
        let (fixture, ends, id) = (try DropFixture(), Recorder<JobState?>(), UUID())
        let task = submit(fixture, ends)
        try await fixture.double.nextSubmit().reply(.jobID(id))
        try await fixture.double.next(.listJobs).reply(.jobs([transferJob(id, .running)]))
        #expect(await task.value == .success(id))
        let transfers = try #require(fixture.window.transfers)
        try await until { transfers.job(id) != nil }
        #expect(ends.values.isEmpty)
        try await transfers.load([transferJob(id, state, revision: 1)], from: fixture.double)
        try await until { !ends.values.isEmpty }
        try await transfers.load([], from: fixture.double)
        try await fixture.double.settle()
        #expect(ends.values == [state])
    }

    @Test("A job whose row is removed, or that has gone before its row came, ends unknown", arguments: [true, false])
    func onEndUnknown(hasRow: Bool) async throws {
        let (fixture, ends, id) = (try DropFixture(), Recorder<JobState?>(), UUID())
        let task = submit(fixture, ends)
        let transfers = try #require(fixture.window.transfers)
        try await fixture.double.nextSubmit().reply(.jobID(id))
        try await fixture.double.next(.listJobs).reply(.jobs(hasRow ? [transferJob(id, .running)] : []))
        #expect(await task.value == .success(id))
        if hasRow {
            try await until { transfers.job(id) != nil }
            #expect(ends.values.isEmpty)
            try await transfers.load([], from: fixture.double)
        }
        try await until { !ends.values.isEmpty }
        try await transfers.load([transferJob(UUID(), .running)], from: fixture.double)
        try await fixture.double.settle()
        #expect(ends.values == [nil])
        #expect(fixture.commands.followed.isEmpty)
    }

    @Test("While the queue cannot be read nobody says that a job has gone", arguments: [true, false])
    func onEndUnreadable(isThere: Bool) async throws {
        let (fixture, ends, id) = (try DropFixture(), Recorder<JobState?>(), UUID())
        let task = submit(fixture, ends)
        let transfers = try #require(fixture.window.transfers)
        try await fixture.double.nextSubmit().reply(.jobID(id))
        try await fixture.double.next(.listJobs).fail(.timedOut)
        #expect(await task.value == .success(id))
        try await fixture.double.settle()
        #expect(ends.values.isEmpty)
        try await transfers.load([transferJob(isThere ? id : UUID(), .completed)], from: fixture.double)
        try await until { !ends.values.isEmpty }
        #expect(ends.values == [isThere ? .completed : nil])
    }

    @Test("A job whose row was missed has gone also when only other rows change")
    func onEndMissed() async throws {
        let (fixture, ends, other) = (try DropFixture(), Recorder<JobState?>(), UUID())
        let transfers = try #require(fixture.window.transfers)
        try await transfers.load([transferJob(other, .running)], from: fixture.double)
        let task = submit(fixture, ends)
        try await fixture.double.nextSubmit().reply(.jobID(UUID()))
        try await fixture.double.next(.listJobs).fail(.timedOut)
        _ = await task.value
        try await fixture.double.settle()
        #expect(ends.values.isEmpty)
        try await transfers.load([transferJob(other, .paused, revision: 1)], from: fixture.double)
        try await until { !ends.values.isEmpty }
        #expect(ends.values == [nil])
    }

    @Test("A job that the engine does not take gives no identifier, a reason and no end")
    func notTaken() async throws {
        let (fixture, ends) = (try DropFixture(), Recorder<JobState?>())
        let task = submit(fixture, ends)
        try await fixture.double.nextSubmit().fail(.timedOut)
        #expect(await task.value == .failure(.timedOut))
        #expect(fixture.commands.prompt?.kind == .failed(.copy, .timedOut))
        #expect(ends.values.isEmpty)
    }
}
