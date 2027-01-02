import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

private let transferCommands: [Command] = [
    .copyToOtherPane, .moveToOtherPane, .prepareCopyToOtherPane, .prepareMoveToOtherPane,
]

/// The commands of the two panes and of the pasteboard, when a folder is on a server.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ServerTransfers {
    private let one = FileSystemID.connection(ConnectionID())
    private let two = FileSystemID.connection(ConnectionID())

    /// /left with "a" selected, and /right, each on its file system. Both servers are connected.
    private func fixture(_ left: FileSystemID, _ right: FileSystemID) async throws -> DropFixture {
        let fixture = try DropFixture()
        for server in [one, two] { fixture.connect(server) }
        fixture.left.navigate(to: try location("left", in: left))
        fixture.window.panes.second.currentTab.navigate(to: try location("right", in: right))
        let files = InMemoryFileSystem(id: left)
        try await files.createDirectory(path("left"))
        try await files.writeFile(path("left", "a"), Data())
        let changes = fixture.left.listing.changes
        fixture.left.listing.list(fixture.left.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
        fixture.left.selection.select(name("a"))
        return fixture
    }

    // MARK: - States

    @Test("Both panes have to be connected, and the one that is not says so", arguments: [PaneSide.first, .second])
    func states(side: PaneSide) async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        let model = main.model
        model.activePane = side
        try await app.show(spec, in: main)
        model.activePane = .first
        model.panes.first.currentTab.selection.select(name("readme"))
        for command in transferCommands { #expect(model.state(of: command) == .enabled, "\(command)") }
        app.report(spec, .disconnected(.requested))
        for command in transferCommands { #expect(model.state(of: command) == .disabled(.notConnected), "\(command)") }
        model.panes.first.currentTab.selection = Selection()
        #expect(model.state(of: .copyToOtherPane) == .disabled(.notConnected), "Before what is selected")
    }

    @Test("A read-only server takes nothing, and nothing can be moved away from it")
    func readOnly() async throws {
        let fixture = try await fixture(one, two)
        var readOnly = Capabilities.inMemoryDefault
        readOnly.readOnly = true
        fixture.left.capabilities = readOnly
        #expect(fixture.window.state(of: .copyToOtherPane) == .enabled)
        for command in [Command.moveToOtherPane, .prepareMoveToOtherPane, .cut, .paste, .moveItemHere] {
            #expect(fixture.window.state(of: command) == .disabled(.readOnly), "\(command)")
        }
        fixture.left.capabilities = .inMemoryDefault
        fixture.window.panes.second.currentTab.capabilities = readOnly
        for command in transferCommands {
            #expect(fixture.window.state(of: command) == .disabled(.readOnly), "\(command)")
        }
    }

    @Test("Archives are still to come, on either side", arguments: [PaneSide.first, .second])
    func archives(side: PaneSide) async throws {
        let fixture = try await fixture(.local, .local)
        let archive = Location(
            fileSystem: .archive(container: try location("x.zip")), path: try path("left"))
        fixture.window.pane(side).currentTab.navigate(to: archive)
        fixture.left.selection.select(name("a"))
        for command in transferCommands {
            #expect(fixture.window.state(of: command) == .disabled(.notAvailableYet), "\(command)")
        }
    }

    // MARK: - Jobs

    @Test("Copy to Other Pane works from the Mac to a server, back, and between servers")
    func copies() async throws {
        for (left, right) in [(FileSystemID.local, one), (one, .local), (one, two), (one, one)] {
            let fixture = try await fixture(left, right)
            fixture.window.perform(.copyToOtherPane)
            try await fixture.settled()
            let copy = copyOf([try location("left", "a", in: left)], to: try location("right", in: right))
            #expect(fixture.specs == [JobSpec(operation: copy, conflictPolicy: .ask, origin: .user)])
            #expect(fixture.commands.prompt == nil && fixture.compared.values.isEmpty)
        }
    }

    @Test("Move to Other Pane works inside one connection, and nobody compares the volumes of a server")
    func moves() async throws {
        let fixture = try await fixture(one, one)
        fixture.window.perform(.moveToOtherPane)
        try await fixture.settled()
        let move = moveOf([try location("left", "a", in: one)], to: try location("right", in: one))
        #expect(fixture.specs == [JobSpec(operation: move, conflictPolicy: .ask, origin: .user)])
        #expect(fixture.compared.values.isEmpty)
    }

    @Test("A move between the Mac and a server, or two servers, is refused as the drag is")
    func refusedMoves() async throws {
        for (left, right) in [(FileSystemID.local, one), (one, .local), (one, two)] {
            let fixture = try await fixture(left, right)
            fixture.window.perform(.moveToOtherPane)
            try await fixture.settled()
            #expect(fixture.specs.isEmpty && fixture.compared.values.isEmpty)
            #expect(fixture.commands.prompt?.kind == .moveNeedsOneVolume)
        }
    }

    @Test("With the same folder in both panes a copy goes beside the original, and a move does nothing")
    func sameFolder() async throws {
        let fixture = try await fixture(one, one)
        fixture.window.panes.second.currentTab.navigate(to: try location("left", in: one))
        fixture.window.perform(.copyToOtherPane)
        try await fixture.settled()
        fixture.window.perform(.moveToOtherPane)
        try await fixture.double.settle()
        #expect(fixture.specs.map(\.conflictPolicy) == [.keepBoth] && fixture.commands.prompt == nil)
    }

    @Test("Only what is in the folder already gets another name, and the rest follows the setting")
    func partlyThere() async throws {
        let fixture = try DropFixture()
        let (there, other) = (try location("right", "a"), try location("left", "b"))
        fixture.commands.put([there, other], choice: .copy, in: try location("right"))
        try await until { fixture.specs.count == 2 }
        let right = try location("right")
        #expect(
            fixture.specs == [
                JobSpec(operation: copyOf([other], to: right), conflictPolicy: .ask, origin: .user),
                JobSpec(operation: copyOf([there], to: right), conflictPolicy: .keepBoth, origin: .user),
            ])
    }

    /// Two jobs run at the same time, so with Replace the first could replace what the second has not read yet.
    @Test("An item with the name of one that is in the folder already goes with it", arguments: ["a", "A", "e\u{301}"])
    func sameNameAsOneThatIsThere(other: String) async throws {
        let fixture = try DropFixture()
        fixture.window.settings.whenFileExists = .overwrite
        let right = try location("right")
        let items = [
            try location("right", "a"), try location("right", "\u{e9}"), try location("left", other),
            try location("left", "b"),
        ]
        fixture.commands.put(items, choice: .copy, in: right)
        try await fixture.settled()
        #expect(
            fixture.specs == [JobSpec(operation: copyOf(items, to: right), conflictPolicy: .keepBoth, origin: .user)])
    }

    @Test("A copy has the settings and the window of its start, also when the window is closed at once")
    func closedWindow() async throws {
        let double = JobEngineDouble()
        let commands: FileCommandsModel
        do {
            let window = WindowModel(
                first: PaneModel(tab: TabModel(location: try location("left"))),
                second: PaneModel(tab: TabModel(location: try location("right"))),
                transfers: TransferQueueModel(engine: double.engine))
            window.settings.whenFileExists = .skip
            commands = window.fileCommands
            commands.fileSystem = { InMemoryFileSystem(id: $0) }
            commands.put([try location("left", "a")], choice: .copy, in: try location("right"))
        }
        try await until { !double.requests.isEmpty }
        guard case .submit(let spec)? = double.requests.first else { throw NotMet() }
        #expect(spec.conflictPolicy == .skip)
        withExtendedLifetime(commands) {}
    }

    // MARK: - The pasteboard

    @Test("Cut, Paste and Move Item Here work in a folder on a server")
    func pasteboard() async throws {
        let item = try location("left", "a", in: one)
        for (isCut, command) in [(false, Command.paste), (true, .paste), (false, .moveItemHere)] {
            let fixture = try await fixture(one, one)
            let window = fixture.window
            #expect(window.state(of: .cut) == .enabled && window.state(of: .paste) == .disabled(.nothingToPaste))
            window.perform(isCut ? .cut : .copy)
            window.perform(.switchPane)
            #expect(window.state(of: command) == .enabled)
            window.perform(command)
            try await fixture.settled()
            let folder = try location("right", in: one)
            let isMove = isCut || command == .moveItemHere
            #expect(
                fixture.specs.map(\.operation) == [isMove ? moveOf([item], to: folder) : copyOf([item], to: folder)])
        }
    }
}
