import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import UniformTypeIdentifiers
import VFS

@testable import AppCore
@testable import PaneUI

private let server = FileSystemID.connection(ConnectionID())

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PromisedItem {
    /// The left pane shows the folder /left of a server.
    private func remoteApp(_ names: [String] = ["a.txt", "folder/"], mode: ViewMode = .list) async throws
        -> FileCommandApp
    {
        let app = try await FileCommandApp(names, mode: mode)
        app.model.fileCommands.isConnected = { _ in true }
        app.left.navigate(to: Location(fileSystem: server, path: path("left")))
        try await app.wait {
            app.fileView.folder.location == Location(fileSystem: server, path: path("left"))
                && app.shownNames(app.pane).count == names.count && app.fileView.dragWriter(forRow: 0) != nil
        }
        return app
    }

    private func writer(_ name: String, in app: FileCommandApp) throws -> PromisedItemWriter {
        let row = try #require(app.row(of: name))
        return try #require(app.fileView.dragWriter(forRow: row) as? PromisedItemWriter)
    }

    @Test("An item of a server is written with our type first and as a promise of its kind")
    func types() async throws {
        let app = try await remoteApp(["a.txt", "b.unknown-kind", "c", "App.app", "folder/", "folder.txt/"])
        defer { app.close() }
        let kinds = [
            "a.txt": "public.plain-text", "c": "public.data", "folder": "public.folder",
            "folder.txt": "public.folder",
        ]
        for (name, kind) in kinds { #expect(try writer(name, in: app).fileType == kind, "\(name)") }
        for name in ["b.unknown-kind", "App.app"] {
            let type = try #require(UTType(try writer(name, in: app).fileType))
            #expect(type.conforms(to: .data), "\(name)")
        }

        let writer = try writer("a.txt", in: app)
        let test = TestPasteboard()
        test.board.clearContents()
        #expect(test.board.writeObjects([writer]))
        let types = try #require(test.board.pasteboardItems?.first).types
        #expect(types.first == .cleanerLocation && !types.contains(.fileURL))
        #expect(!Set(types.map(\.rawValue)).isDisjoint(with: NSFilePromiseReceiver.readableDraggedTypes))
        #expect(writer.filePromiseProvider(writer, fileNameForType: writer.fileType) == "a.txt")
    }

    @Test("The queue on which the other app asks is never the main one, and is not held by a running job")
    func queue() async throws {
        let app = try await remoteApp()
        defer { app.close() }
        let writer = try writer("a.txt", in: app)
        let queue = try #require(writer.delegate?.operationQueue?(for: writer))
        #expect(queue !== OperationQueue.main && queue.underlyingQueue !== DispatchQueue.main)

        let ends = Recorder<Bool>()
        nonisolated(unsafe) let provider = writer
        for target in ["one", "two"] {
            queue.addOperation {
                provider.delegate?.filePromiseProvider(provider, writePromiseTo: URL(filePath: "/target/\(target)")) {
                    ends.append($0 == nil)
                }
            }
        }
        // Both, although neither has ended.
        try await app.wait { app.jobs.jobIDs.count == 2 }
        #expect(ends.values.isEmpty)
        #expect(app.jobs.specs.allSatisfy { $0.destinationIsHeld == true })
        for id in app.jobs.jobIDs { app.jobs.finish(id, .failed, in: []) }
        try await app.wait { ends.values.count == 2 }
        #expect(ends.values == [false, false])
    }

    @Test("Between our own panes the item is an ordinary copy and no promise", arguments: [true, false])
    func betweenPanes(isOwnDrag: Bool) async throws {
        let app = try await remoteApp()
        defer { app.close() }
        let item = Location(fileSystem: server, path: path("left", "a.txt"))
        let right = app.location("right")
        let board = TestPasteboard()
        board.board.clearContents()
        board.board.writeObjects([try writer("a.txt", in: app)])
        let info = isOwnDrag ? app.beganDrag([item], on: board) : FakeDraggingInfo(board)
        let over = DropTarget(folder: right, id: right, open: nil)
        #expect(app.pane.drops.update(info, over: over) == .copy)
        #expect(app.pane.drops.perform(info, on: over))
        try await app.wait { !app.jobs.specs.isEmpty }
        try await app.settle()
        #expect(app.jobs.specs == [copyOf([item], to: right)])
    }

    @Test(
        "Another app may only copy an item of a server, also after the pane has gone to another tab",
        arguments: fileViewModes + [.icons])
    func masks(mode: ViewMode) async throws {
        let app = try await remoteApp(mode: mode)
        defer { app.close() }
        func mask(_ context: NSDraggingContext) throws -> NSDragOperation {
            let content = app.fileView.content
            let source = try #require(app.fileView as? any NSDraggingSource ?? content as? any NSDraggingSource)
            return source.draggingSession(NSDraggingSession(), sourceOperationMaskFor: context)
        }
        let all: NSDragOperation = [.copy, .move, .link]
        #expect(try mask(.outsideApplication) == .copy)
        #expect(try mask(.withinApplication) == all)

        let pane = app.model.panes.first
        let local = TabModel(location: app.location("left"))
        local.viewMode = mode
        pane.addTab(local)
        pane.selectTab(at: 1)
        try await app.wait { app.fileView.folder.location == app.location("left") }
        #expect(try mask(.outsideApplication) == all)
        pane.selectTab(at: 0)
        try await app.wait { app.fileView.folder.location.fileSystem == server }
        #expect(try mask(.outsideApplication) == .copy)
    }

    @Test(
        "A drag keeps what it allows when its own tab opens another folder under the pointer",
        arguments: [true, false])
    func maskOfTheDrag(isRemote: Bool) async throws {
        let app = try await remoteApp()
        defer { app.close() }
        let (remote, local) = (Location(fileSystem: server, path: path("left")), app.location("left"))
        func show(_ location: Location) async throws {
            app.left.navigate(to: location)
            try await app.wait {
                app.fileView.folder.location == location && app.fileView.dragWriter(forRow: 0) != nil
            }
        }
        try await show(isRemote ? remote : local)
        let (view, session) = (app.fileView, SessionDouble.make(TestPasteboard()))
        let mask: NSDragOperation = isRemote ? .copy : [.copy, .move, .link]
        #expect(view.dragOperations(for: .outsideApplication) == mask)
        view.dragBegan(session, rows: [0])
        try await show(isRemote ? local : remote)
        #expect(view.dragOperations(for: .outsideApplication) == mask)
        view.dragEnded(session)
        #expect(view.dragOperations(for: .outsideApplication) != mask)
    }
}
