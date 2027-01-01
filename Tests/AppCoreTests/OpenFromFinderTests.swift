import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// /home and /other with a file, a folder, a package, a link to the folder and a link to nothing.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_OpenFromFinder {
    private let prompts = PromptQueue()
    private let newWindows = Recorder<Void>()
    private let windows: MainWindows

    init() async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in [["home"], ["other"], ["other", "folder"], ["other", "Some.app"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        try await files.writeFile(path("other", "file"), Data())
        try await files.createSymlink(at: path("other", "link"), target: "/other/folder")
        try await files.createSymlink(at: path("other", "to nothing"), target: "/gone")
        windows = MainWindows(
            arguments: [], services: testServices(ListingFileSystem(files), home: try path("home")), prompts: prompts
        ) { _ in }
        windows.onNewWindow = { [newWindows] in newWindows.append(()) }
    }

    private func openWindow() -> MainWindow {
        let window = windows.window(UUID())
        window.didOpen()
        return window
    }

    private func urls(_ paths: [String]) -> [URL] { paths.map { URL(filePath: $0) } }

    @Test(
        "What is shown for the items that are selected in Finder",
        arguments: [
            (["/other/folder"], ["other", "folder"]),
            (["/other/folder/"], ["other", "folder"]),
            (["/other/file"], ["other"]),
            (["/other/Some.app"], ["other"]),
            (["/other/link"], ["other", "link"]),
            (["/other/file", "/home", "/other/folder"], ["home"]),
            (["/gone", "/other/file"], ["other"]),
            (["/"], []),
        ])
    func folder(items: [String], shown: [String]) async throws {
        let window = openWindow()
        await windows.open(urls(items))
        #expect(
            window.folders.first.tab.location
                == Location(fileSystem: .local, path: try VFSPath(components: shown.map(name))))
        #expect(window.folders.second.tab.location == (try location("home")))
        #expect(newWindows.values.isEmpty)
    }

    @Test(
        "Nothing changes without an item that is there",
        arguments: [
            [], ["file:///gone"], ["file:///other/to%20nothing"], ["https://example.org/other"], ["file:other"],
        ])
    func nothing(items: [String]) async throws {
        let window = openWindow()
        var broughtToFront = 0
        window.onBringToFront = { broughtToFront += 1 }
        await windows.open(try items.map { try #require(URL(string: $0)) })
        #expect(window.folders.first.tab.location == (try location("home")))
        #expect(broughtToFront == 0)
        #expect(newWindows.values.isEmpty)
    }

    @Test("The active pane of the front window goes to the folder, and the window comes to the front")
    func frontWindow() async throws {
        let (back, front) = (openWindow(), openWindow())
        front.didBecomeKey()
        front.model.activePane = .second
        var calls: [String] = []
        back.onBringToFront = { calls.append("back") }
        front.onBringToFront = { calls.append("front") }
        front.model.onFocusFileView = { calls.append("focus") }

        await windows.open(urls(["/other"]))
        #expect(front.folders.second.tab.location == (try location("other")))
        for folder in [front.folders.first, back.folders.first, back.folders.second] {
            #expect(folder.tab.location == (try location("home")))
        }
        #expect(calls == ["focus", "front"])
    }

    @Test("Without a window a new one opens with the folder, and the one after that does not")
    func newWindow() async throws {
        openWindow().willClose()
        await windows.open(urls(["/other"]))
        #expect(newWindows.values.count == 1)
        #expect(openWindow().folders.first.tab.location == (try location("other")))
        #expect(openWindow().folders.first.tab.location == (try location("home")))
    }

    @Test(
        "An app that is being launched shows the folder in the window that it opens by itself",
        arguments: [true, false])
    func launch(opensWindow: Bool) async throws {
        let opening = Task { await windows.open(urls(["/other"])) }
        if opensWindow {
            try await Task.sleep(for: .milliseconds(100))
            #expect(openWindow().folders.first.tab.location == (try location("other")))
        }
        await opening.value
        #expect(newWindows.values.count == (opensWindow ? 0 : 1))
    }

    @Test("SwiftUI and a request for a new window mean the same window until it has opened")
    func sameWindow() {
        let id = windows.nextWindow()
        #expect(windows.nextWindow() == id)
        let window = windows.window(id)
        #expect(windows.nextWindow() == id)
        window.didOpen()
        #expect(windows.nextWindow() != id)
    }

    @Test("A file that is named by its number has its path")
    func fileReference() throws {
        let byNumber = try #require((URL(filePath: "/usr/bin") as NSURL).fileReferenceURL())
        #expect(VFSPath(byNumber) == (try path("usr", "bin")))
    }
}
