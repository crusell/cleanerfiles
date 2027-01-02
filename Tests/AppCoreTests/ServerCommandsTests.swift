import ConnectionStore
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The commands that are about a connection, and Save to Connections.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_ServerCommands {
    private let all: [Command] = [.connectToServer, .connect(ConnectionID()), .disconnect, .reconnect]

    @Test("Without anything that connects they are not available, and the submenu is empty")
    func unavailable() throws {
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try folder(sftp()))),
            second: PaneModel(tab: TabModel(location: try location("b"))))
        for command in all {
            #expect(window.state(of: command) == .disabled(.notAvailableYet), "\(command)")
            window.perform(command)
        }
        #expect(window.connectSheet == nil && window.commands(inSubmenu: "server.connect").isEmpty)
        #expect(window.state(of: .reload) == .enabled)
    }

    @Test("Disconnect and Reconnect say why they are disabled")
    func states() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await until { main.remote?.saved.isEmpty == false }
        let model = main.model
        func expect(_ disconnect: CommandState, _ reconnect: CommandState, _ comment: Comment) {
            #expect(model.state(of: .disconnect) == disconnect, comment)
            #expect(model.state(of: .reconnect) == reconnect, comment)
        }
        expect(.disabled(.notOnServer), .disabled(.notOnServer), "A folder on the Mac")
        #expect(model.state(of: .connectToServer) == .enabled && model.state(of: .connect(spec.id)) == .enabled)
        #expect(model.state(of: .connect(ConnectionID())) == .disabled(.connectionUnknown))

        try await app.show(spec, in: main)
        expect(.enabled, .disabled(.alreadyConnected), "connected")
        app.report(spec, .reconnecting(attempt: 1))
        expect(.enabled, .enabled, "reconnecting")
        app.report(spec, .disconnected(.requested))
        expect(.disabled(.notConnected), .enabled, "disconnected")
        model.activePane = .second
        main.folders.second.tab.navigate(to: try folder(sftp()))
        expect(.disabled(.notConnected), .disabled(.connectionUnknown), "unknown")
    }

    @Test("Disconnect ends the connection of the tab")
    func disconnect() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        main.model.perform(.disconnect)
        try await app.engine.next(.disconnect(spec.id)).reply(.done)
        app.report(spec, .disconnected(.requested))
        try await app.shows(.disconnected, main.folders.first)
    }

    @Test("Connect to Server opens its sheet with the saved connections")
    func sheet() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        main.model.perform(.connectToServer)
        let sheet = try #require(main.model.connectSheet)
        try await until { sheet.matches == [spec] }
        #expect(sheet.choice?.isSaved == true)
    }

    @Test("Favourite Servers holds the connections with a star, in the order of the list, and follows the star")
    func favourites() async throws {
        let app = try await RemotePaneFixture()
        var specs: [ConnectionSpec] = []
        for (host, isFavourite) in [("a.example.org", true), ("b.example.org", false), ("c.example.org", true)] {
            var spec = sftp(host: host)
            spec.isFavourite = isFavourite
            specs.append(try await app.save(spec))
        }
        let model = try app.launch().model
        func expect(_ indices: Int...) async throws {
            try await until {
                model.commands(inSubmenu: "server.connect") == indices.map { Command.connect(specs[$0].id) }
            }
        }
        try await expect(0, 2)
        specs[1].isFavourite = true
        try await app.library.save(specs[1])
        try await expect(0, 1, 2)
        specs[0].isFavourite = false
        try await app.library.save(specs[0])
        try await expect(1, 2)
    }

    @Test("A favourite server opens in the active pane, as a saved connection")
    func connect() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await until { main.remote?.saved.isEmpty == false }
        main.model.perform(.switchPane)
        main.model.perform(.connect(spec.id))
        try await app.finish(spec, pin: app.pin)
        try await app.shows(.content, main.folders.second)
        #expect(main.folders.second.tab.location == (try folder(spec, "srv")))
        #expect(main.folders.first.connection == nil)
    }

    @Test("Reload of a closed connection connects, and then reads the folder, also one that could not be read before")
    func reload() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        let gone = try folder(spec, "srv", "gone")
        main.folders.first.tab.navigate(to: gone)
        try await app.shows(.error(.notFound(gone.path)), main.folders.first)
        #expect(app.lists == 2)
        app.report(spec, .disconnected(.idle))
        main.model.perform(.reload)
        try await app.engine.settle()
        #expect(app.lists == 2)
        try await app.finish(spec, pin: app.pin)
        try await until { app.lists == 3 }
        // Not what the pane shows, which can still be the error from before.
        let listing = main.folders.first.tab.listing
        try await until { listing.state == .error(.notFound(gone.path)) }
        main.model.perform(.reload)
        try await until { app.lists == 4 }
        #expect(app.connects == 2)
    }

    // MARK: - Esc

    enum Esc: CaseIterable { case earlierFolder, otherTab, noEarlierFolder, otherWindow }

    @Test(
        "Esc while connecting goes back and ends the connection, unless a tab is on it still", arguments: Esc.allCases)
    func cancel(_ esc: Esc) async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        let second = esc == .otherWindow ? app.open() : main
        let opening = Task { await main.open(spec, isSaved: true, in: esc == .noEarlierFolder ? .newTab : .activePane) }
        let call = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        app.report(spec, .connecting)
        try await app.shows(.connecting, main.folders.first)
        if esc == .otherTab || esc == .otherWindow {
            second.model.panes.second.addTab(TabModel(location: try folder(spec)))
        }
        #expect(main.model.state(of: .cancel) == .enabled)
        main.model.perform(.cancel)
        let stays = esc == .noEarlierFolder
        #expect(main.folders.first.tab.location == (stays ? try folder(spec, "srv") : try location("home")))
        if esc == .otherTab || esc == .otherWindow {
            try await app.engine.settle()
            #expect(app.disconnects == 0)
            call.fail(.cancelled)
        } else {
            try await app.engine.next(.disconnect(spec.id)).reply(.done)
            app.report(spec, .disconnected(.requested))
            call.fail(.cancelled)
            try await app.shows(stays ? .notConnected : .emptyFolder, main.folders.first)
            #expect(app.connects == 1)
            #expect(main.model.state(of: .cancel) == .disabled(.nothingToCancel))
        }
        await opening.value
    }

    @Test("Esc does not connect the closed server that it goes back to, and Back does")
    func cancelToClosedServer() async throws {
        let app = try await RemotePaneFixture()
        let (earlier, spec) = (try await app.save(), try await app.save())
        let main = try app.launch()
        try await app.show(earlier, in: main)
        app.report(earlier, .disconnected(.idle))
        for command in [Command.cancel, .back] {
            let opening = Task { await main.open(spec, isSaved: true) }
            let call = try await app.engine.next(.connect(spec, certificatePin: app.pin))
            app.report(spec, .connecting)
            try await app.shows(.connecting, main.folders.first)
            if command == .back {
                main.model.perform(.back)
                _ = try await app.engine.next(.connect(earlier, certificatePin: app.pin))
                call.fail(.cancelled)
            } else {
                main.model.perform(.cancel)
                #expect(main.folders.first.tab.location == (try folder(earlier, "srv")))
                try await app.engine.next(.disconnect(spec.id)).reply(.done)
                app.report(spec, .disconnected(.requested))
                call.fail(.cancelled)
                try await app.shows(.notConnected, main.folders.first)
                try await app.engine.settle()
                #expect(app.connects == 2)
            }
            await opening.value
        }
        #expect(app.connects == 4)
    }

    @Test("Esc first closes a filter, and stays with the rows when the connection is made anew")
    func cancelReconnect() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        app.report(spec, .disconnected(.idle))
        main.model.perform(.reconnect)
        _ = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        app.report(spec, .connecting)
        main.model.perform(.filterInPane)
        main.model.perform(.cancel)
        try await app.engine.settle()
        #expect(app.disconnects == 0 && main.folders.first.tab.filter == nil)
        // Files that are open in an editor stay so, and nobody is asked about them.
        main.model.remote?.beforeDisconnect = { _ in
            Issue.record("Esc is no Disconnect")
            return false
        }
        main.model.perform(.cancel)
        _ = try await app.engine.next(.disconnect(spec.id))
        #expect(main.folders.first.tab.location == (try folder(spec, "srv")))
        #expect(app.isShown("readme", in: main.folders.first))
    }

    // MARK: - Changes

    @Test("Nothing is changed in a folder whose server is not connected")
    func changes() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        main.folders.first.tab.selection.select(name("readme"))
        let commands: [Command] = [.newFolder, .newFile, .rename, .duplicate, .trashOrDelete, .deleteImmediately]
        for command in commands { #expect(main.model.state(of: command) == .enabled, "\(command)") }
        for state in [ConnectionState.reconnecting(attempt: 1), .disconnected(.failed(.timedOut))] {
            app.report(spec, state)
            #expect(!main.folders.first.isOfflineWithoutRows)
            for command in commands {
                #expect(main.model.state(of: command) == .disabled(.notConnected), "\(command)")
            }
        }
        #expect(main.model.state(of: .undo) == .disabled(.nothingToUndo))
    }

    // MARK: - Save to Connections

    private func choice(_ saves: Bool) -> QuickConnectModel.Choice {
        var spec = sftp()
        spec.initialPath = "/srv"
        return .init(connection: spec, isSaved: false, saves: saves)
    }

    @Test("A connection that cannot be made is not stored")
    func notSaved() async throws {
        let app = try await RemotePaneFixture()
        let main = try app.launch()
        let choice = choice(true)
        let opening = Task { await main.open(choice) }
        try await app.engine.next(.connect(choice.connection, certificatePin: nil)).fail(.timedOut)
        await opening.value
        #expect(await app.library.contents.connections.isEmpty)
        try await app.shows(.offline, main.folders.first)
        #expect(main.folders.first.isOfflineWithoutRows)
    }

    @Test("The first connect is an ad-hoc one, also when the connection is to be kept, and only the next a saved one")
    func saves() async throws {
        let app = try await RemotePaneFixture()
        let main = try app.launch()
        let choice = choice(true)
        let id = choice.connection.id
        let opening = Task { await main.open(choice) }
        let call = try await app.engine.next(.connect(choice.connection, certificatePin: nil))
        app.report(choice.connection, .connecting)
        try await expectQuestion(app, main, of: choice.connection, offersRemember: false)
        #expect(await app.library.contents.connections.isEmpty)
        app.report(choice.connection, .connected)
        call.reply(.done)
        await opening.value
        let stored = try #require(await app.library.contents.connections.first { $0.id == id })
        try await app.library.setCertificatePin(app.pin, for: id)

        app.report(stored, .disconnected(.idle))
        main.model.perform(.reconnect)
        _ = try await app.engine.next(.connect(stored, certificatePin: app.pin))
        app.report(stored, .connecting)
        try await expectQuestion(app, main, of: stored, offersRemember: true)
    }

    private func expectQuestion(
        _ app: RemotePaneFixture, _ main: MainWindow, of spec: ConnectionSpec, offersRemember: Bool
    ) async throws {
        let reply = app.base.ask(.password, spec)
        let question = try await app.base.waitForQuestion(in: main.model.id)
        #expect(question.offersRemember == offersRemember)
        try app.base.type("typed", remember: false, in: main.model.id)
        #expect(await reply.value == .secret("typed"))
    }
}
