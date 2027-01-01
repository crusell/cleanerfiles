import EngineProtocol
import Foundation
import InMemoryFS
import Observation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// Never the pasteboard of the user.
@MainActor
final class FakePasteboard: FilePasteboard {
    private(set) var changeCount = 0
    private(set) var items: [DraggedLocation] = []
    private(set) var text: String?
    /// What another app has put there.
    private var others: [DropSource]?
    /// How often the items were read.
    private(set) var reads = 0

    var hasFiles: Bool { !items.isEmpty || others != nil }
    func sources() -> [DropSource] {
        reads += 1
        return others ?? items.map { .location($0.location) }
    }

    private func clear() {
        changeCount += 1
        (items, text, others) = ([], nil, nil)
    }

    func write(_ items: [DraggedLocation]) -> Int {
        clear()
        self.items = items
        return changeCount
    }

    func write(text: String) {
        clear()
        self.text = text
    }

    /// Another app copies these files, or text or an image.
    func change(to files: [DropSource]?) {
        clear()
        others = files
    }

    /// The second half of a change by another app, after `change(to: nil)`.
    func add(_ files: [DropSource]) { others = files }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_Pasteboard {
    private let a: Location
    private let b: Location
    private let right: Location

    init() throws {
        a = try location("left", "a")
        b = try location("left", "b")
        right = try location("right")
    }

    /// /left with a and b is listed in the active pane, and both are selected.
    private func fixture(isOneVolume: Bool = true) async throws -> DropFixture {
        let fixture = try DropFixture(isOneVolume: isOneVolume)
        let files = InMemoryFileSystem(id: .local)
        try await files.createDirectory(path("left"))
        for name in ["a", "b"] { try await files.writeFile(path("left", name), Data()) }
        let changes = fixture.left.listing.changes
        fixture.left.listing.list(fixture.left.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
        fixture.left.selection = Selection(names: [name("a"), name("b")])
        return fixture
    }

    /// In /right, which is then the active pane.
    private func paste(_ fixture: DropFixture, _ command: Command = .paste) async throws {
        fixture.window.activePane = .second
        fixture.window.pasteboard.refresh()
        #expect(fixture.window.state(of: command) == .enabled)
        fixture.window.perform(command)
        try await fixture.settled()
    }

    // MARK: - Copy, Cut and Paste

    @Test("Copy and Paste is one copy, in the order of the list")
    func copy() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.copy)
        #expect(fixture.pasteboard.items.map(\.location) == [a, b])
        #expect(fixture.pasteboard.items.allSatisfy { $0.window == fixture.window.id })
        #expect(fixture.window.pasteboard.cut.isEmpty)
        try await paste(fixture)
        #expect(fixture.specs == [JobSpec(operation: copyOf([a, b], to: right), conflictPolicy: .ask, origin: .user)])
    }

    @Test("What this app has copied is not read again, and what another app has put there since is")
    func ownCopy() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.copy)
        try await paste(fixture)
        #expect(fixture.pasteboard.reads == 0)
        fixture.pasteboard.change(to: [.location(b)])
        fixture.window.perform(.paste)
        try await until { fixture.specs.count == 2 }
        #expect(fixture.pasteboard.reads == 1)
        #expect(fixture.specs.map(\.operation) == [copyOf([a, b], to: right), copyOf([b], to: right)])
    }

    @Test("Files that come after the change count are seen")
    func lateFiles() async throws {
        let fixture = try await fixture()
        let pasteboard = fixture.window.pasteboard
        fixture.pasteboard.change(to: nil)
        pasteboard.refresh()
        #expect(!pasteboard.canPaste)
        fixture.pasteboard.add([.location(a)])
        pasteboard.refresh()
        #expect(pasteboard.canPaste)
    }

    @Test("Cut and Paste is one move, and the cut is over when it starts")
    func cut() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.cut)
        #expect(fixture.window.pasteboard.cut == [a, b])
        try await paste(fixture)
        #expect(fixture.specs == [JobSpec(operation: moveOf([a, b], to: right), conflictPolicy: .ask, origin: .user)])
        #expect(fixture.window.pasteboard.cut.isEmpty)
    }

    @Test("After any other change of the pasteboard, a cut is over and Paste copies", arguments: [true, false])
    func cutThenChange(isNoticed: Bool) async throws {
        let fixture = try await fixture()
        fixture.window.perform(.cut)
        fixture.pasteboard.change(to: [.location(a)])
        if isNoticed {
            fixture.window.pasteboard.refresh()
            #expect(fixture.window.pasteboard.cut.isEmpty)
        }
        fixture.window.activePane = .second
        fixture.window.perform(.paste)
        try await fixture.settled()
        #expect(fixture.specs.map(\.operation) == [copyOf([a], to: right)])
        #expect(fixture.window.pasteboard.cut.isEmpty)
    }

    @Test("Another Copy, and Copy Path, end a cut")
    func copyEndsCut() async throws {
        for command in [Command.copy, .copyPath] {
            let fixture = try await fixture()
            fixture.window.perform(.cut)
            fixture.window.perform(command)
            #expect(fixture.window.pasteboard.cut.isEmpty)
        }
    }

    @Test("Two quick pastes of a cut submit one move")
    func twoPastes() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.cut)
        fixture.window.activePane = .second
        fixture.window.perform(.paste)
        fixture.window.perform(.paste)
        try await until { fixture.specs.count == 2 }
        try await fixture.double.settle()
        // The second one finds no cut and is a copy like any other.
        let moves = fixture.specs.filter { if case .move = $0.operation { true } else { false } }
        #expect(moves.map(\.operation) == [moveOf([a, b], to: right)])
        #expect(fixture.specs.count == 2)
    }

    @Test("Move Item Here always moves, also what another app has copied")
    func moveItemHere() async throws {
        let copied = try await fixture()
        copied.window.perform(.copy)
        try await paste(copied, .moveItemHere)
        #expect(copied.specs.map(\.operation) == [moveOf([a, b], to: right)])
        let other = try await fixture()
        other.pasteboard.change(to: [.location(a)])
        try await paste(other, .moveItemHere)
        #expect(other.specs.map(\.operation) == [moveOf([a], to: right)])
    }

    @Test(
        "A move between two volumes is refused, never a copy, and the cut stays",
        arguments: [Command.paste, .moveItemHere])
    func twoVolumes(command: Command) async throws {
        let fixture = try await fixture(isOneVolume: false)
        fixture.window.perform(.cut)
        try await paste(fixture, command)
        #expect(fixture.specs.isEmpty)
        #expect(fixture.commands.prompt?.kind == .moveNeedsOneVolume)
        #expect(fixture.window.pasteboard.cut == [a, b])
    }

    @Test(
        "When the engine does not take the move the cut stays, unless the pasteboard has changed",
        arguments: [true, false])
    func notTaken(isChanged: Bool) async throws {
        let fixture = try await fixture()
        fixture.window.perform(.cut)
        fixture.window.activePane = .second
        fixture.window.perform(.paste)
        let call = try await fixture.double.nextSubmit()
        #expect(fixture.window.pasteboard.cut.isEmpty)
        if isChanged { fixture.pasteboard.change(to: nil) }
        call.fail(.timedOut)
        try await until { fixture.commands.prompt != nil }
        try await fixture.double.settle()
        #expect(fixture.window.pasteboard.cut == (isChanged ? [] : [a, b]))
    }

    // MARK: - In the same folder

    @Test("A copy into the folder of the items keeps both, and a move there is no job and no news")
    func sameFolder() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.copy)
        fixture.window.perform(.paste)
        try await fixture.settled()
        let left = try location("left")
        #expect(
            fixture.specs == [JobSpec(operation: copyOf([a, b], to: left), conflictPolicy: .keepBoth, origin: .user)])
        fixture.window.perform(.moveItemHere)
        fixture.window.perform(.cut)
        fixture.window.perform(.paste)
        try await fixture.double.settle()
        #expect(fixture.specs.count == 1 && fixture.commands.prompt == nil)
        #expect(fixture.window.pasteboard.cut == [a, b])
    }

    @Test("A move leaves out what is in the folder already")
    func moveOfSome() async throws {
        let fixture = try await fixture()
        let here = try location("right", "x")
        fixture.pasteboard.change(to: [.location(here), .location(a)])
        try await paste(fixture, .moveItemHere)
        #expect(fixture.specs.map(\.operation) == [moveOf([a], to: right)])
    }

    @Test("A folder is not pasted into itself", arguments: [Command.paste, .moveItemHere])
    func intoItself(command: Command) async throws {
        let fixture = try await fixture()
        fixture.pasteboard.change(to: [.location(right)])
        try await paste(fixture, command)
        #expect(fixture.specs.isEmpty)
        #expect(
            fixture.commands.prompt?.kind == .failed(command == .paste ? .copy : .move, .nameInvalid("right")))
    }

    // MARK: - State

    @Test("Paste is for files, not for text or an image, and no state is changed by asking")
    func pasteState() async throws {
        let fixture = try await fixture()
        let (window, pasteboard) = (fixture.window, fixture.window.pasteboard)
        for command in [Command.paste, .moveItemHere] {
            #expect(window.state(of: command) == .disabled(.nothingToPaste))
        }
        fixture.pasteboard.change(to: [.location(a)])
        #expect(window.state(of: .paste) == .disabled(.nothingToPaste), "Nobody has looked")
        pasteboard.refresh()
        #expect(window.state(of: .paste) == .enabled)
        fixture.pasteboard.change(to: nil)
        pasteboard.refresh()
        #expect(!pasteboard.canPaste)
        for command in [Command.paste, .moveItemHere] {
            #expect(window.state(of: command) == .disabled(.nothingToPaste))
            window.perform(command)
        }
        try await fixture.double.settle()
        #expect(fixture.specs.isEmpty && fixture.commands.prompt == nil)
    }

    @Test("A look at the pasteboard that finds no change tells no observer")
    func refresh() async throws {
        let fixture = try await fixture()
        let pasteboard = fixture.window.pasteboard
        fixture.window.perform(.cut)
        let changes = Recorder<Void>()
        withObservationTracking {
            _ = (pasteboard.canPaste, pasteboard.cut)
        } onChange: {
            changes.append(())
        }
        pasteboard.refresh()
        #expect(changes.values.isEmpty)
        fixture.pasteboard.change(to: nil)
        pasteboard.refresh()
        #expect(changes.values.count == 1)
        #expect(!pasteboard.canPaste && pasteboard.cut.isEmpty)
    }

    @Test("Copy and Cut need a selection, and nothing is cut or pasted while a name is edited")
    func states() async throws {
        let fixture = try await fixture()
        let window = fixture.window
        window.perform(.copy)
        fixture.left.selection = Selection()
        for command in [Command.copy, .cut, .copyPath] {
            #expect(window.state(of: command) == .disabled(.nothingSelected))
        }
        fixture.left.selection.select(name("a"))
        window.perform(.rename)
        for command in [Command.cut, .paste, .moveItemHere] {
            #expect(window.state(of: command) == .disabled(.nameIsBeingEdited))
        }
        #expect(window.state(of: .copy) == .enabled && window.state(of: .copyPath) == .enabled)
    }

    @Test("Results of a search can be copied and cut, and take nothing")
    func results() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.copy)
        fixture.left.search(for: "a")
        #expect(fixture.window.state(of: .paste) == .disabled(.resultsAreShown))
        #expect(fixture.window.state(of: .moveItemHere) == .disabled(.resultsAreShown))
        fixture.left.selection.select(name("/x/a"))
        #expect(fixture.window.state(of: .copy) == .enabled && fixture.window.state(of: .cut) == .enabled)
    }

    @Test("On a read-only file system items can be copied, and not cut or pasted")
    func readOnly() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.copy)
        var capabilities = Capabilities.inMemoryDefault
        capabilities.readOnly = true
        fixture.left.capabilities = capabilities
        #expect(fixture.window.state(of: .copy) == .enabled)
        for command in [Command.cut, .paste, .moveItemHere] {
            #expect(fixture.window.state(of: command) == .disabled(.readOnly))
        }
    }

    @Test("What was copied on a server is pasted as an ordinary copy")
    func fromServer() async throws {
        let fixture = try DropFixture()
        let item = try location("x", in: .connection(UUID()))
        fixture.connect(item.fileSystem)
        let pasteboard = PasteboardModel(FakePasteboard())
        pasteboard.write([DraggedLocation(location: item, window: UUID())], isCut: false)
        fixture.commands.paste(in: right, from: pasteboard, moves: false)
        try await fixture.settled()
        #expect(
            fixture.specs == [
                JobSpec(operation: copyOf([item], to: right), conflictPolicy: .ask, origin: .user)
            ])
    }

    @Test("On a server only Copy and Copy Path work, and without a pasteboard nothing does")
    func elsewhere() throws {
        let commands = [Command.copy, .cut, .paste, .moveItemHere, .copyPath]
        func window(_ fileSystem: FileSystemID, _ pasteboard: PasteboardModel) throws -> WindowModel {
            let window = WindowModel(
                first: PaneModel(tab: TabModel(location: try location("x", in: fileSystem))),
                second: PaneModel(tab: TabModel(location: right)),
                transfers: TransferQueueModel(engine: JobEngineDouble().engine), pasteboard: pasteboard)
            window.panes.first.currentTab.selection.select(name("a"))
            return window
        }
        let fake = FakePasteboard()
        fake.change(to: [.location(a)])
        for command in commands {
            let remote = try window(.connection(UUID()), PasteboardModel(fake)).state(of: command)
            #expect(
                remote == ([.copy, .copyPath].contains(command) ? .enabled : .disabled(.notAvailableYet)), "\(command)")
            #expect(try window(.local, PasteboardModel()).state(of: command) == .disabled(.notAvailableYet))
            #expect(try window(.local, PasteboardModel(fake)).state(of: command) == .enabled, "\(command)")
        }
    }

    // MARK: - Esc and Copy Path

    @Test("Esc first ends what the tab is doing, and then the cut")
    func escape() async throws {
        let fixture = try await fixture()
        let window = fixture.window
        #expect(window.state(of: .cancel) == .disabled(.nothingToCancel))
        window.perform(.cut)
        #expect(window.state(of: .cancel) == .enabled)
        window.perform(.filterInPane)
        window.perform(.cancel)
        #expect(fixture.left.filter == nil && window.pasteboard.cut == [a, b])
        window.perform(.cancel)
        #expect(window.pasteboard.cut.isEmpty)
        #expect(window.state(of: .cancel) == .disabled(.nothingToCancel))
        try await paste(fixture)
        #expect(fixture.specs.map(\.operation) == [copyOf([a, b], to: right)])
    }

    @Test("Copy Path writes one absolute path on each line")
    func copyPath() async throws {
        let fixture = try await fixture()
        fixture.window.perform(.copyPath)
        #expect(fixture.pasteboard.text == "/left/a\n/left/b")
        #expect(!fixture.window.pasteboard.canPaste)
    }
}
