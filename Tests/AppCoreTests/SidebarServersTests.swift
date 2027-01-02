import ConnectionStore
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_SidebarServers {
    private func spec(_ name: String, star: Bool = true, group: UUID? = nil) -> ConnectionSpec {
        var spec = sftp()
        spec.name = name
        spec.isFavourite = star
        spec.groupID = group
        return spec
    }

    private func servers(_ sidebar: SidebarModel) -> [String] {
        sidebar.sections.first { $0.kind == .servers }?.items.map(\.name) ?? []
    }

    private func expect(_ sidebar: SidebarModel, _ names: [String]) async throws {
        try await observed({ self.servers(sidebar) }, where: { $0 == names })
    }

    /// A window with this favourite server, which the sidebar lists.
    private func launched(_ spec: ConnectionSpec) async throws -> (RemotePaneFixture, MainWindow, ConnectionSpec) {
        let app = try await RemotePaneFixture()
        let saved = try await app.save(spec)
        let main = try app.launch()
        try await expect(main.sidebar, [saved.name])
        return (app, main, saved)
    }

    @Test("Only favourites, in the order of the Connections window, following the star, the name and a deletion")
    func following() async throws {
        let app = try await RemotePaneFixture()
        let group = ConnectionGroup(name: "Group")
        try await app.library.save(group)
        let grouped = try await app.save(spec("grouped", group: group.id))
        var plain = try await app.save(spec("plain", star: false))
        var first = try await app.save(spec("first"))
        let main = try app.launch()
        #expect(main.sidebar.sections.map(\.kind) == [.favourites, .locations, .servers, .tags])
        try await expect(main.sidebar, ["first", "grouped"])
        #expect(main.sidebar.sections[2].items.map(\.id) == [.server(first.id), .server(grouped.id)])
        #expect(main.sidebar.sections[2].items.allSatisfy { $0.location == nil })

        plain.isFavourite = true
        try await app.library.save(plain)
        try await expect(main.sidebar, ["plain", "first", "grouped"])
        first.name = "renamed"
        try await app.library.save(first)
        try await expect(main.sidebar, ["plain", "renamed", "grouped"])
        plain.isFavourite = false
        try await app.library.save(plain)
        try await app.library.deleteConnection(grouped.id)
        try await expect(main.sidebar, ["renamed"])
    }

    @Test(
        "A click on a closed server sends one connect with the stored pin, and the pane shows Connecting",
        arguments: [MainWindow.Target.activePane, .newTab, .otherPane])
    func closed(_ target: MainWindow.Target) async throws {
        let (app, main, spec) = try await launched(spec("server"))
        let start = main.model.panes.first.currentTab.location
        let opening = Task { await main.open(.server(spec.id), in: target) }
        let call = try await app.engine.next(.connect(spec, certificatePin: app.pin))
        app.report(spec, .connecting)
        let shown = target == .otherPane ? main.folders.second : main.folders.first
        try await app.shows(.connecting, shown)
        #expect(shown.tab.location == (try folder(spec, "srv")))
        #expect(main.model.panes.first.tabs.count == (target == .newTab ? 2 : 1))
        if target != .activePane { #expect(main.model.panes.first.tabs[0].location == start) }
        #expect(main.model.activePane == .first)
        app.report(spec, .connected)
        call.reply(.done)
        await opening.value
        #expect(app.connects == 1)
    }

    @Test("A click on the server that the tab shows keeps the folder, and connects only when it is not connected")
    func shown() async throws {
        let (app, main, spec) = try await launched(spec("server"))
        var focusCount = 0
        main.model.onFocusFileView = { focusCount += 1 }
        try await app.show(spec, in: main)
        let tab = main.model.panes.first.currentTab
        tab.navigate(to: try folder(spec, "srv", "www"))
        let (visit, before) = (tab.visit, focusCount)
        await main.open(.server(spec.id))
        try await app.engine.settle()
        #expect(tab.location == (try folder(spec, "srv", "www")) && tab.visit == visit)
        #expect(app.connects == 1 && focusCount == before + 1)

        app.report(spec, .disconnected(.requested))
        let opening = Task { await main.open(.server(spec.id)) }
        try await app.finish(spec, pin: app.pin)
        await opening.value
        #expect(app.connects == 2)
    }

    @Test("The row is highlighted anywhere on its connection, and a favourite folder that matches exactly wins")
    func highlight() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save(spec("server"))
        let other = try await app.save(self.spec("other", star: false))
        try await app.library.save(FavouriteFolder(name: "www", location: try folder(spec, "srv", "www")))
        let main = try app.launch()
        try await expect(main.sidebar, ["server"])
        try await observed({ main.sidebar.sections[0].items.map(\.name) }, where: { $0.contains("www") })
        let sidebar = main.sidebar
        #expect(sidebar.item(at: try folder(spec, "srv")) == .server(spec.id))
        #expect(sidebar.item(at: try folder(spec, "elsewhere", "deep")) == .server(spec.id))
        #expect(sidebar.item(at: try folder(spec, "srv", "www")) == sidebar.sections[0].items.last?.id)
        #expect(sidebar.item(at: try folder(other, "srv")) == nil)
        #expect(sidebar.item(at: try location("home")) != .server(spec.id))
        // A server is no folder.
        #expect(await sidebar.locate(.server(spec.id)) == nil)
    }
}
