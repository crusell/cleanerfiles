import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

/// A window with a staging folder on the disk, and a drag of promised files over its first pane.
@MainActor private final class PromisedDrag {
    let root = FileManager.default.temporaryDirectory.appending(path: "promises-\(UUID().uuidString)")
    let app: FileCommandApp
    let info: FakeDraggingInfo
    let receivers: [PromiseDouble]
    var drops: DropController { app.pane.drops }
    var target: DropTarget { DropTarget(folder: app.location("left", "folder"), id: "folder", open: nil) }

    init(
        _ receivers: [PromiseDouble], mask: NSDragOperation = .copy, hasStaging: Bool = true, isBlocked: Bool = false
    ) async throws {
        self.receivers = receivers
        info = FakeDraggingInfo(mask: mask)
        if isBlocked {
            // No folder can be made below a file.
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: root.appending(path: "Drops"))
        }
        app = try await FileCommandApp(
            staging: hasStaging ? DropStaging(directory: root.appending(path: "Drops")) : nil)
        app.pane.drops.promiseReceivers = { _ in receivers }
    }

    func close() {
        app.close()
        try? FileManager.default.removeItem(at: root)
    }

    /// The names of the staging folders, with their marks.
    var staged: [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Drops").path)) ?? []
    }

    /// Hovers until the folder is ready.
    func hover() async throws {
        #expect(drops.update(info, over: target) == .copy)
        try await app.wait { self.drops.stagedFolder != nil }
        #expect(staged == [drops.stagedFolder?.id.uuidString])
    }

    func moveOfStaged(_ names: String...) throws -> JobSpec {
        let folder = try #require(receivers[0].folder).path
        let sources = try names.map {
            SourceRef(location: Location(fileSystem: .local, path: try DiskFileSystem.path("\(folder)/\($0)")))
        }
        return JobSpec(
            operation: .move(sources: sources, destinationDirectory: target.folder), conflictPolicy: .ask,
            origin: .dragAndDrop)
    }
}

private struct Refused: Error {}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PromiseStaging {
    @Test("Promised files go into the staging folder, and one job moves them when every receiver has reported")
    func receives() async throws {
        let (one, several) = (PromiseDouble("a"), PromiseDouble("b", "c"))
        let drag = try await PromisedDrag([one, several])
        defer { drag.close() }
        try await drag.hover()
        #expect(!one.isAsked && !several.isAsked)
        #expect(drag.app.pane.statusBar.label.stringValue == "Copy 3 items to “folder”")

        #expect(drag.drops.perform(drag.info, on: drag.target))
        // Before anything else could run: macOS 27 ends the app otherwise.
        #expect(one.isAsked && several.isAsked)
        #expect(one.folder == several.folder)
        #expect(one.folder?.lastPathComponent == drag.staged.first)

        try one.write("a")
        try several.write("b")
        try await drag.app.settle()
        #expect(drag.app.jobs.specs.isEmpty)
        try several.write("c")
        try await drag.app.wait { !drag.app.jobs.specs.isEmpty }
        try await drag.app.settle()
        let spec = try #require(drag.app.jobs.specs.first)
        #expect(drag.app.jobs.specs.count == 1)
        guard case .move(let sources, let folder) = spec.operation else {
            Issue.record("Not a move")
            return
        }
        #expect(folder == drag.target.folder)
        #expect(Set(sources.compactMap { $0.location.path.components.last?.display }) == ["a", "b", "c"])
        #expect(drag.app.model.fileCommands.prompt == nil)
    }

    @Test("If one receiver fails, the files of the others are moved and the user is told")
    func oneFails() async throws {
        let (good, bad) = (PromiseDouble("a"), PromiseDouble("b"))
        let drag = try await PromisedDrag([good, bad])
        defer { drag.close() }
        try await drag.hover()
        #expect(drag.drops.perform(drag.info, on: drag.target))
        try bad.write("b", error: Refused())
        try await drag.app.settle()
        #expect(drag.app.jobs.specs.isEmpty)
        try good.write("a")
        try await drag.app.wait { drag.app.model.fileCommands.prompt != nil }
        #expect(drag.app.jobs.specs == [try drag.moveOfStaged("a")])
        #expect(drag.app.model.fileCommands.prompt?.kind == .promisedFilesMissing(all: false))
    }

    @Test("A drop before the staging folder is ready is refused, asks for nothing and leaves nothing")
    func notReady() async throws {
        let receiver = PromiseDouble("a")
        let drag = try await PromisedDrag([receiver])
        defer { drag.close() }
        #expect(drag.drops.update(drag.info, over: drag.target) == .copy)
        #expect(!drag.drops.perform(drag.info, on: drag.target))
        #expect(!receiver.isAsked)
        try await drag.app.settle()
        try await drag.app.wait { drag.staged.isEmpty }
        #expect(drag.app.jobs.specs.isEmpty)
    }

    @Test("A drag that ends without a drop discards the folder, and one that only leaves the pane keeps it")
    func noDrop() async throws {
        let drag = try await PromisedDrag([PromiseDouble("a")])
        defer { drag.close() }
        try await drag.hover()
        let folder = drag.staged
        drag.drops.exited()
        try await drag.app.settle()
        #expect(drag.drops.update(drag.info, over: drag.target) == .copy)
        try await drag.app.settle()
        #expect(drag.staged == folder)
        drag.drops.ended()
        drag.drops.ended()
        try await drag.app.wait { drag.staged.isEmpty }
    }

    @Test("The next drag discards the folder of one whose end nobody has told of")
    func nextDrag() async throws {
        let drag = try await PromisedDrag([PromiseDouble("a")])
        defer { drag.close() }
        try await drag.hover()
        let folder = try #require(drag.staged.first)
        drag.app.pane.drops.promiseReceivers = { _ in [] }
        _ = drag.drops.update(FakeDraggingInfo(), over: drag.target)
        try await drag.app.wait { !drag.staged.contains(folder) }
    }

    @Test("Promised files are only copied, whatever the keys, and only if their app allows a copy")
    func onlyCopy() async throws {
        let drag = try await PromisedDrag([PromiseDouble("a")], mask: [.copy, .move, .generic, .link])
        defer { drag.close() }
        for flags: NSEvent.ModifierFlags in [[], .command, .option, [.option, .control]] {
            drag.drops.modifierFlags = { flags }
            #expect(drag.drops.update(drag.info, over: drag.target) == .copy)
        }
        drag.info.draggingSourceOperationMask = [.move, .generic]
        #expect(drag.drops.update(drag.info, over: drag.target) == [])
        #expect(
            drag.app.pane.statusBar.label.stringValue == DropFeedback.refused(.notAllowedBySource).text())
        #expect(!drag.drops.perform(drag.info, on: drag.target))
    }

    @Test("Without a place for the files the drop is refused", arguments: [true, false])
    func noStaging(isBlocked: Bool) async throws {
        let drag = try await PromisedDrag([PromiseDouble("a")], hasStaging: isBlocked, isBlocked: isBlocked)
        defer { drag.close() }
        try await drag.app.wait { drag.drops.update(drag.info, over: drag.target) == [] }
        #expect(drag.app.pane.statusBar.label.stringValue == DropFeedback.refused(.notAvailable).text())
        #expect(!drag.drops.perform(drag.info, on: drag.target))
        #expect(!drag.receivers[0].isAsked)
    }
}
