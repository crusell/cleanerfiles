import ConnectionStore
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import UniformTypeIdentifiers
import VFS

@testable import AppCore

private func app(_ name: String) -> Application {
    Application(url: URL(filePath: "/Applications/\(name).app"), name: name)
}

/// Open With, Share…, Copy URL and the commands that move tabs (ui.md section 3.1).
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_MenuCommands {
    private let pasteboard = FakePasteboard()
    private let window: WindowModel
    private let asked = Recorder<UTType>()
    private let opened = Recorder<[String]>()
    private var tab: TabModel { window.panes.first.currentTab }

    /// On /left, with files of different types.
    init() async throws {
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("left"))),
            second: PaneModel(tab: TabModel(location: try location("right"))),
            pasteboard: PasteboardModel(pasteboard))
        window.applications = Applications { [asked] type in
            asked.append(type)
            return type == .plainText
                ? [app("Edit"), app("View")] : type == .png ? [app("Paint"), app("View")] : []
        } open: { [opened] files, app in
            opened.append([app.name] + files.map { $0.path(percentEncoded: false) })
        }
        let files = InMemoryFileSystem()
        try await files.createDirectory(path("left"))
        for file in ["a b.txt", "c.txt", "d.png", "e.unknowntype"] {
            try await files.writeFile(path("left", file), Data())
        }
        let changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
    }

    private func select(_ names: String...) { tab.selection = Selection(names: Set(names.map(name))) }
    private var apps: [Command] { window.commands(inSubmenu: "file.openWith") }

    // MARK: - Open With and Share…

    @Test("Open With has the apps that open every selected item, the default one first, and asks once for a type")
    func openWith() {
        #expect(apps.isEmpty)
        select("a b.txt")
        #expect(apps == [.openWith(app("Edit")), .openWith(app("View"))])
        select("a b.txt", "c.txt", "d.png")
        #expect(apps == [.openWith(app("View"))])
        select("a b.txt", "e.unknowntype")
        #expect(apps.isEmpty)
        #expect(asked.values.count == 3)

        select("a b.txt", "d.png")
        window.perform(.openWith(app("View")))
        #expect(opened.values == [["View", "/left/a b.txt", "/left/d.png"]])
        window.applications?.forget()
        _ = apps
        #expect(asked.values.count == 5)
    }

    @Test("A menu that was built before the items arrived is built again")
    func itemsArrive() {
        select("later.txt")
        let changes = Recorder<Void>()
        withObservationTracking {
            _ = apps
        } onChange: {
            changes.append(())
        }
        tab.listingChanged()
        #expect(changes.values.count == 1)
    }

    @Test("Apps and the share picker take only items of this Mac")
    func onlyOnMac() throws {
        for command in [Command.share, .openWith(app("Edit"))] {
            #expect(window.state(of: command) == .disabled(.nothingSelected))
            select("c.txt")
            #expect(window.state(of: command) == .enabled)
            tab.selection = Selection()
        }
        #expect(window.selectedFileURLs.isEmpty)
        select("a b.txt")
        #expect(window.selectedFileURLs.map { $0.path(percentEncoded: false) } == ["/left/a b.txt"])
        tab.navigate(to: try location("left", in: .connection(ConnectionID())))
        select("c.txt")
        for command in [Command.share, .openWith(app("Edit"))] {
            #expect(window.state(of: command) == .disabled(.onlyOnMac))
        }
        #expect(apps.isEmpty && window.selectedFileURLs.isEmpty)
    }

    // MARK: - Copy URL

    @Test("Copy URL takes the selected items, or the folder when nothing is selected")
    func copyURL() {
        window.perform(.copyURL)
        #expect(pasteboard.text?.hasPrefix("file:///left") == true)
        select("a b.txt", "c.txt")
        window.perform(.copyURL)
        #expect(pasteboard.text == "file:///left/a%20b.txt\nfile:///left/c.txt")
    }

    @Test(
        "The URL of an item on a server is read by Connect to Server, and has no password",
        arguments: [
            "sftp://example.org/", "sftp://jo%40home@example.org:2222/srv/My%20files/a%3Fb%23c%25",
            "scp://jo@example.org/a", "ftp://jo@example.org/a", "ftpes://jo@example.org:2121/a",
            "ftps://jo@example.org:990/a", "sftp://jo@[fe80::1]/a", "sftp://example.org/%C3%A5",
            "s3://AKIAEXAMPLE@my-bucket/", "s3://my-bucket/photos/a%20b",
        ])
    func address(_ text: String) throws {
        guard case .connection(let spec) = QuickConnect(text) else { throw NotMet() }
        let path = try VFSPath(
            components: (spec.initialPath ?? "").split(separator: "/").map { FileName(raw: Data($0.utf8)) })
        #expect(spec.address(of: path) == text)
    }

    @Test("The URL of a WebDAV item goes on from that of the root folder", arguments: ["", "/"])
    func webDAVAddress(_ end: String) throws {
        guard case .connection(let spec) = QuickConnect("https://jo@example.org:8443/my%20dav" + end) else {
            throw NotMet()
        }
        #expect(spec.address(of: .root) == "https://jo@example.org:8443/my%20dav/")
        let address = try #require(spec.address(of: try path("a b", "c")))
        #expect(address == "https://jo@example.org:8443/my%20dav/a%20b/c")
        guard case .connection(let read) = QuickConnect(address) else { throw NotMet() }
        #expect(read.addressText == "https://example.org:8443/my%20dav/a%20b/c" && read.user == "jo")
    }

    @Test("Only S3 of Amazon has URLs, and only in a bucket")
    func s3Address() throws {
        var spec = ConnectionSpec(name: "a", protocol: .s3, host: "")
        #expect(spec.address(of: .root) == nil)
        #expect(spec.address(of: try path("b")) == "s3://b/")
        var options = S3Options()
        options.provider = .backblazeB2
        spec.options = .s3(options)
        #expect(spec.address(of: try path("b")) == nil)
    }

    @Test("The user that an anonymous connection keeps is not in its URL")
    func anonymous() throws {
        var spec = ConnectionSpec(name: "a", protocol: .ftp, host: "example.org")
        spec.user = "jo"
        var options = try #require(spec.options.ftp)
        options.anonymous = true
        spec.options = .ftp(options)
        #expect(spec.address(of: try path("pub")) == "ftp://example.org/pub")
    }

    @Test("Implicit FTPS on another port has no URL, because it would be read as explicit")
    func implicitFTPS() throws {
        var spec = ConnectionSpec(name: "a", protocol: .ftpsImplicit, host: "example.org")
        #expect(spec.address(of: .root)?.hasPrefix("ftps://") == true)
        spec.port = 2121
        #expect(spec.address(of: .root) == nil)
    }

    @Test("A menu that is open to a change of the installed apps is built again")
    func appsChange() {
        select("c.txt")
        let changes = Recorder<Void>()
        withObservationTracking {
            _ = apps
        } onChange: {
            changes.append(())
        }
        window.applications?.forget()
        #expect(changes.values.count == 1)
    }

    @Test("Without the connection there is no URL of a server")
    func unknownConnection() throws {
        tab.navigate(to: try location("left", in: .connection(ConnectionID())))
        #expect(window.state(of: .copyURL) == .disabled(.connectionUnknown))
    }

    // MARK: - Panes and tabs

    @Test("Swap Panes exchanges all tabs, and the active side stays")
    func swap() throws {
        let other = TabModel(location: try location("third"))
        window.panes.first.addTab(other)
        let (first, second) = (window.panes.first.tabs, window.panes.second.tabs)
        window.perform(.swapPanes)
        #expect(window.panes.first.tabs.map(ObjectIdentifier.init) == second.map(ObjectIdentifier.init))
        #expect(window.panes.second.tabs.map(ObjectIdentifier.init) == first.map(ObjectIdentifier.init))
        #expect(window.panes.second.currentTab === other && window.activePane == .first)
        window.perform(.swapPanes)
        #expect(window.panes.first.currentTab === other && window.panes.second.currentTab === second[0])
    }

    @Test("Equalise Panes needs two panes")
    func equalise() {
        window.paneSplit = 0.3
        window.perform(.equalisePanes)
        #expect(window.paneSplit == 0.5)
        window.layout = .single
        #expect(window.state(of: .equalisePanes) == .disabled(.onePaneShows))
    }

    @Test("Show Next and Previous Tab go round, and a pane's only tab stays")
    func tabs() throws {
        let commands = [Command.showNextTab, .showPreviousTab, .moveTabToOtherPane, .moveTabToNewWindow]
        for command in commands { #expect(window.state(of: command) == .disabled(.onlyTab), "\(command)") }
        let pane = window.panes.first
        for folder in ["b", "c"] { pane.addTab(TabModel(location: try location(folder))) }
        pane.selectTab(at: 0)
        for command in commands { #expect(window.state(of: command) == .enabled, "\(command)") }
        window.layout = .single
        #expect(window.state(of: .moveTabToOtherPane) == .disabled(.onePaneShows))
        window.layout = .sideBySide
        func press(_ command: Command) -> Int {
            window.perform(command)
            return pane.selectedTab
        }
        #expect((1...4).map { _ in press(.showNextTab) } == [1, 2, 0, 1])
        #expect((1...3).map { _ in press(.showPreviousTab) } == [0, 2, 1])
        let moved = pane.currentTab
        window.perform(.moveTabToOtherPane)
        #expect(pane.tabs.count == 2 && window.panes.second.tabs.contains { $0 === moved })
    }

    @Test("Move Tab to New Window opens a window whose first pane has the tab, with its history and selection")
    func newWindow() async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in ["left", "right", "home"] { try await files.createDirectory(path(folder)) }
        let windows = MainWindows(
            arguments: ["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right"],
            services: testServices(files, home: try path("home"))
        ) { _ in }
        let first = windows.window(windows.nextWindow())
        first.didOpen()
        var ids: [WindowID] = []
        windows.onNewWindow = { ids.append(windows.nextWindow()) }

        let pane = first.model.panes.first
        let tab = pane.currentTab
        pane.addTab(TabModel(location: try location("right")))
        pane.selectTab(at: 0)
        tab.navigate(to: try location("home"))
        tab.selection = Selection(names: [name("x")])
        first.model.perform(.moveTabToNewWindow)
        #expect(pane.tabs.count == 1 && ids.count == 1)

        let second = windows.window(try #require(ids.first))
        second.didOpen()
        #expect(second.model.id != first.model.id)
        #expect(second.model.panes.first.currentTab === tab && second.model.panes.first.tabs.count == 1)
        #expect(tab.selection.names == [name("x")] && tab.history.back.count == 1)
        #expect(second.model.panes.second.currentTab.location == (try location("home")))
        // The next new window is an ordinary one.
        let third = windows.window(windows.nextWindow())
        #expect(third.model.panes.first.currentTab !== tab)
    }
}
