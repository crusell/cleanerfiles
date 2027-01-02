import AppKit
import EngineClient
import EngineProtocol
import Foundation
import InMemoryFS
import PaneUI
import Synchronization
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// An engine that takes every job, and keeps what it was sent.
private final class Engine: Sendable {
    private struct State {
        var submitted: [JobSpec] = []
        var jobs: [Job] = []
        var items: [JobItem] = []
    }

    private let state = Mutex(State())
    let job = UUID()

    var submitted: [JobSpec] { state.withLock { $0.submitted } }

    /// What the job of the next submit has to report.
    func setItems(_ items: [JobItem]) { state.withLock { $0.items = items } }

    var engine: JobEngine {
        JobEngine(
            send: { [self] request in
                state.withLock { state in
                    switch request {
                    case .submit(let spec):
                        state.submitted.append(spec)
                        state.jobs = [Self.job(job, spec, .running)]
                        return .jobID(job)
                    case .listJobs: return .jobs(state.jobs)
                    case .jobItems: return .jobItems(JobItemPage(items: state.items, hasMore: false))
                    default: return .done
                    }
                }
            }, status: { .idle }, renewSession: {}, allowRelaunch: {})
    }

    private static func job(_ id: JobID, _ spec: JobSpec, _ state: JobState) -> Job {
        Job(
            id: id, spec: spec, priorityClass: .user, queuePosition: 0, groupID: nil, state: state, pauseReason: nil,
            counters: counters, createdAt: Date(timeIntervalSince1970: 0), startedAt: nil, finishedAt: nil,
            summary: nil, revision: 0)
    }

    static let counters = JobCounters(
        expansionComplete: true, itemsTotal: 1, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 0,
        bytesDone: 0, pendingDecisions: 0)
}

/// A main window over /a, /b, … with its alerts, which are recorded and never shown.
@MainActor private final class Fixture {
    static let names = (0..<12).map { String(UnicodeScalar(UInt8(ascii: "a") + UInt8($0))) }

    let engine = Engine()
    let transfers: TransferQueueModel
    let window: MainWindow
    var shown: [(alert: NSAlert, respond: FileCommandAlerts.Respond)] = []
    var closed: [NSAlert] = []
    private var alerts: FileCommandAlerts?

    var commands: FileCommandsModel { window.model.fileCommands }
    var tab: TabModel { window.model.pane(.first).currentTab }
    var alert: NSAlert? { shown.last?.alert }

    init(trash: Bool = true) async throws {
        let filling = InMemoryFileSystem(id: .local)
        for name in Self.names {
            try await filling.writeFile(try VFSPath.root.appending(name), Data())
        }
        var capabilities = Capabilities.inMemoryDefault
        capabilities.trash = trash
        let files = filling.view(capabilities: capabilities)
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { _ in AsyncStream { $0.finish() } })
        transfers = TransferQueueModel(engine: engine.engine)
        await transfers.load()
        window = MainWindows(arguments: [], services: services, transfers: transfers) { _ in }.window(UUID())
        window.didOpen()
        alerts = FileCommandAlerts(commands: commands) { [unowned self] alert, respond in
            shown.append((alert, respond))
        } close: { [unowned self] alert in
            closed.append(alert)
        }
        try await wait("The folder") { tab.listing.state == .loaded && tab.capabilities != nil }
    }

    /// Performs a command on the first `count` items and waits for the alert.
    func ask(_ command: Command, _ count: Int = 1) async throws {
        tab.selection = Selection(names: Set(Self.names.prefix(count).map { FileName(raw: Data($0.utf8)) }))
        let before = shown.count
        commands.perform(command)
        try await wait("An alert") { shown.count > before }
    }

    /// Gives the buttons what a presenter gives them, and sends Escape to the window that is never shown.
    func pressEscape() throws {
        let (alert, respond) = try #require(shown.last)
        let target = Target(respond)
        for (index, button) in alert.buttons.enumerated() {
            button.tag = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index
            button.target = target
            button.action = #selector(Target.pressed)
        }
        let window = alert.window
        withExtendedLifetime(target) { window.pressEscape() }
        #expect(!window.isVisible)
    }

    /// Lets what is under way happen, before something is expected not to have happened.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

@MainActor private final class Target: NSObject {
    private let respond: FileCommandAlerts.Respond

    init(_ respond: @escaping FileCommandAlerts.Respond) {
        self.respond = respond
    }

    @objc func pressed(_ button: NSButton) {
        respond(NSApplication.ModalResponse(rawValue: button.tag))
    }
}

/// The two rules of a delete confirmation: nothing but the second button deletes, and no key presses that one.
@MainActor private func expectSafeButtons(_ alert: NSAlert, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(alert.buttons.map(\.title) == ["Cancel", "Delete"], sourceLocation: sourceLocation)
    #expect(alert.buttons.map(\.keyEquivalent) == ["\r", ""], sourceLocation: sourceLocation)
    #expect(alert.buttons.map(\.hasDestructiveAction) == [false, true], sourceLocation: sourceLocation)
    #expect(alert.window.initialFirstResponder === alert.buttons.first, sourceLocation: sourceLocation)
}

/// A text that is missing from the String Catalog shows as its key.
private func expectText(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(!text.isEmpty && !text.contains("fileCommand."), "\(text)", sourceLocation: sourceLocation)
}

private func isolated(_ name: String) -> String { "\u{2068}\(name)\u{2069}" }

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_FileCommandAlerts {
    // MARK: - The alert that is presented

    @Test(
        "Delete Immediately, and Delete without a Trash, ask with Cancel as the default",
        arguments: [(Command.deleteImmediately, true), (.trashOrDelete, false)])
    func confirmation(command: Command, trash: Bool) async throws {
        let fixture = try await Fixture(trash: trash)
        try await fixture.ask(command)
        expectSafeButtons(try #require(fixture.alert))
        #expect(fixture.engine.submitted.isEmpty)
    }

    @Test("Items that a trash job could not trash are asked about in the same way")
    func notTrashed() async throws {
        let fixture = try await Fixture()
        let job = fixture.engine.job
        let source = Location(fileSystem: .local, path: try VFSPath.root.appending("a"))
        fixture.engine.setItems([
            JobItem(
                id: 1, jobID: job, kind: .file, action: .trash, source: source, destination: nil, size: 0,
                bytesDone: 0, state: .failed, lastError: .unsupported(operation: "trash"), conflict: nil,
                resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun, warnings: [],
                previousAttributes: nil)
        ])
        fixture.tab.selection = Selection(names: [FileName(raw: Data("a".utf8))])
        fixture.commands.perform(.trashOrDelete)
        try await wait("The job") { fixture.transfers.job(job) != nil }
        _ = fixture.transfers.receive(
            .jobStateChanged(
                JobStateChange(
                    jobID: job, state: .failed, pauseReason: nil, counters: Engine.counters, changedDirectories: [],
                    summary: nil, revision: 1)))
        try await wait("An alert") { fixture.alert != nil }
        let alert = try #require(fixture.alert)
        expectSafeButtons(alert)
        #expect(alert.messageText.contains("can’t be moved to the Trash"))
        #expect(fixture.engine.submitted.map(\.operation) == [.trash(targets: [source])])
        fixture.shown.last?.respond(.alertSecondButtonReturn)
        try await wait("The delete") { fixture.engine.submitted.count == 2 }
        #expect(fixture.engine.submitted.last?.operation == .delete(targets: [source]))
    }

    /// The presenter of the app, with keys that go the way of AppKit: to the sheet and from there to its buttons.
    @Test("In the sheet that is really shown, Return and Escape delete nothing", arguments: ["\r", "\u{1b}"])
    func keysInTheSheet(key: String) async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fixture = try await Fixture()
        // AppKit puts a sheet on a screen wherever its window is, so both are transparent. Neither takes the focus.
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 400), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        let alerts = FileCommandAlerts(commands: fixture.commands) { alert, respond in
            alert.window.alphaValue = 0
            alert.window.ignoresMouseEvents = true
            FileCommandAlerts.begin(alert, in: window, respond)
        } close: { _ in
        }
        try await fixture.ask(.deleteImmediately)
        try await wait("The sheet") { window.attachedSheet != nil }
        let sheet = try #require(window.attachedSheet)
        defer { window.endSheet(sheet) }

        func buttons(_ view: NSView) -> [NSButton] {
            ((view as? NSButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
        }
        let shown = sheet.contentView.map(buttons) ?? []
        #expect(shown.first { $0.title == "Cancel" }?.keyEquivalent == "\r")
        #expect(shown.first { $0.title == "Delete" }?.keyEquivalent == "")

        let event = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: key == "\r" ? 36 : 53))
        sheet.sendEvent(event)
        try await wait("The answer") { fixture.commands.prompt == nil && window.attachedSheet == nil }
        try await fixture.settle()
        #expect(fixture.engine.submitted.isEmpty)
        withExtendedLifetime(alerts) {}
    }

    @Test("Escape cancels")
    func escape() async throws {
        let fixture = try await Fixture()
        try await fixture.ask(.deleteImmediately)
        try fixture.pressEscape()
        #expect(fixture.commands.prompt == nil)
        try await fixture.settle()
        #expect(fixture.engine.submitted.isEmpty && fixture.shown.count == 1 && fixture.closed.isEmpty)
    }

    @Test(
        "Cancel, an abort and any other response submit nothing",
        arguments: [
            NSApplication.ModalResponse.alertFirstButtonReturn, .abort, .cancel, .stop, .OK, .alertThirdButtonReturn,
        ])
    func refused(response: NSApplication.ModalResponse) async throws {
        let fixture = try await Fixture()
        try await fixture.ask(.deleteImmediately)
        fixture.shown.last?.respond(response)
        #expect(fixture.commands.prompt == nil)
        try await fixture.settle()
        #expect(fixture.engine.submitted.isEmpty && fixture.shown.count == 1)
    }

    @Test("Delete deletes what was asked about, and an answer counts for its own question only")
    func confirmed() async throws {
        let fixture = try await Fixture()
        try await fixture.ask(.deleteImmediately, 2)
        fixture.tab.selection = Selection(names: [FileName(raw: Data("c".utf8))])
        fixture.commands.perform(.deleteImmediately)
        try await fixture.settle()
        #expect(fixture.shown.count == 1, "One at a time")
        let first = try #require(fixture.shown.first)
        first.respond(.alertSecondButtonReturn)
        try await wait("The second question") { fixture.shown.count == 2 }
        try await wait("The delete") { fixture.engine.submitted.count == 1 }
        let targets = try ["a", "b"].map { Location(fileSystem: .local, path: try VFSPath.root.appending($0)) }
        #expect(fixture.engine.submitted.map(\.operation) == [.delete(targets: targets)])
        // Once more from the alert that has been answered.
        first.respond(.alertSecondButtonReturn)
        try await fixture.settle()
        #expect(fixture.engine.submitted.count == 1 && fixture.commands.prompt != nil)
    }

    @Test("A question that has gone closes its alert, and that alert then answers nothing")
    func closedByTheApp() async throws {
        let fixture = try await Fixture()
        try await fixture.ask(.deleteImmediately)
        let first = try #require(fixture.shown.first)
        let prompt = try #require(fixture.commands.prompt)
        fixture.commands.dismiss(prompt.id)
        try await wait("Closed") { fixture.closed.count == 1 }
        #expect(fixture.closed.first === first.alert)
        first.respond(.alertSecondButtonReturn)
        try await fixture.settle()
        #expect(fixture.engine.submitted.isEmpty)
    }

    @Test("A move between volumes says so, with OK alone")
    func moveNeedsOneVolume() async throws {
        let fixture = try await Fixture()
        fixture.commands.isOneVolume = { _, _ in false }
        // Both panes show the same folder, where the item is already.
        fixture.window.model.pane(.second).currentTab.navigate(to: TransferSamples.location("/other"))
        try await fixture.ask(.moveToOtherPane)
        let alert = try #require(fixture.alert)
        #expect(alert.buttons.map(\.title) == ["OK"])
        #expect(alert.messageText == "Items can’t be moved to another volume yet")
        #expect(alert.informativeText.contains("Nothing was changed"))
        #expect(alert.informativeText.contains(Command.copyToOtherPane.title))
        fixture.shown.last?.respond(.alertFirstButtonReturn)
        #expect(fixture.commands.prompt == nil)
        #expect(fixture.engine.submitted.isEmpty)
    }

    @Test("A failure has OK alone")
    func failure() {
        let alert = FileCommandAlerts.makeAlert(FileCommandAlertContent(.failed(.rename, .readOnly)))
        #expect(alert.buttons.map(\.title) == ["OK"])
        #expect(alert.buttons.map(\.hasDestructiveAction) == [false])
        #expect(alert.messageText == "Couldn’t rename")
        #expect(alert.informativeText == VFSError.readOnly.transferReason)
    }

    // MARK: - Texts

    @Test(
        "A confirmation names what is deleted and says that it cannot be undone",
        arguments: [FileCommandPrompt.DeleteReason.immediately, .permanent, .notTrashed], [1, 3, 12])
    func deleteTexts(reason: FileCommandPrompt.DeleteReason, count: Int) {
        let names = Array(Fixture.names.prefix(count))
        let content = FileCommandAlertContent(.confirmDelete(names: names, reason: reason))
        expectText(content.title)
        expectText(content.message)
        #expect(content.confirm == "Delete" && content.isDestructive)
        if count == 1 {
            #expect(content.title.contains(isolated("a")))
        } else {
            #expect(content.title.contains("\(count) items"))
        }
        for (index, name) in names.enumerated() {
            #expect(content.message.contains("“\(isolated(name))”") == (index < 5), "\(name)")
        }
        #expect(content.message.contains("and 7 more") == (count == 12))
        #expect(!content.message.contains("and and"))
        #expect(content.message.hasSuffix("You can’t undo this."))
        #expect(content.message.contains("has no Trash") == (reason == .permanent))
        #expect(content.title.contains("can’t be moved to the Trash") == (reason == .notTrashed))
    }

    @Test("A name cannot break or reorder the text")
    func hostileName() {
        let content = FileCommandAlertContent(.confirmDelete(names: ["a\n\u{202E}b"], reason: .immediately))
        #expect(!content.title.contains("\u{202E}") && !content.title.contains("\n"))
        #expect(!content.message.contains("\u{202E}") && content.message.contains("\\u{0A}"))
    }

    @Test(
        "Every failure and every error has a text from the catalog, and none shows raw text",
        arguments: [
            FileCommandFailure.copy, .move, .trash, .delete, .rename, .newFolder, .newFile, .duplicate, .link,
        ])
    func failureTexts(failure: FileCommandFailure) {
        let path = VFSPath.root
        let raw = "RAW-SERVER-TEXT"
        let errors: [VFSError] = [
            .notFound(path), .alreadyExists(path), .permissionDenied(path), .notADirectory(path), .isADirectory(path),
            .directoryNotEmpty(path), .insufficientSpace, .quotaExceeded, .nameInvalid(raw), .readOnly,
            .unsupported(operation: raw), .authenticationFailed(reason: raw), .hostKeyRejected,
            .certificateRejected(reason: raw), .connectionLost, .timedOut, .serverBusy(), .hostNotFound("host"),
            .connectionRefused, .cancelled, .protocolViolation(detail: raw), .other(domain: raw, code: 7, message: raw),
        ]
        for error in errors {
            let content = FileCommandAlertContent(.failed(failure, error))
            expectText(content.title)
            expectText(content.message)
            #expect(content.confirm == nil && !content.isDestructive)
            #expect(!content.title.contains(raw) && !content.message.contains(raw), "\(error)")
        }
    }

    @Test("When promised files are missing, the alert says whether any have come, and has nothing to confirm")
    func promisedFiles() {
        let none = FileCommandAlertContent(.promisedFilesMissing(all: true))
        let some = FileCommandAlertContent(.promisedFilesMissing(all: false))
        #expect(none.title == "The files didn’t arrive" && none.message.contains("Nothing was changed"))
        #expect(some.title == "Some files didn’t arrive" && some.message.contains("are being moved"))
        for content in [none, some] { #expect(content.confirm == nil && !content.isDestructive) }
    }

    @Test("An undo that is refused or fails says why, and names what has failed")
    func undoTexts() {
        for obstacle in [UndoObstacle.folderIsMissing, .itemsAreMissing, .needsOneVolume] {
            let content = FileCommandAlertContent(.cannotUndo(.undo, obstacle))
            #expect(content.title == "Couldn’t undo" && content.confirm == nil)
            expectText(content.message)
        }
        let content = FileCommandAlertContent(.undoFailed(.redo, names: ["a", "b"], .readOnly))
        #expect(content.title == "Couldn’t redo" && content.confirm == nil)
        #expect(content.message.contains("“\(isolated("a"))”") && content.message.contains("“\(isolated("b"))”"))
        #expect(content.message.hasSuffix(VFSError.readOnly.transferReason!))
        #expect(
            FileCommandAlertContent(.undoFailed(.undo, names: [], .readOnly)).message
                == VFSError.readOnly.transferReason)
    }

    // MARK: - Names and titles

    @Test("New items are named from the catalog")
    func newItemNames() {
        #expect(NewItemNames.localised == NewItemNames(folder: "untitled folder", file: "untitled file"))
    }

    @Test("Without a Trash the command that deletes says so, in the context menu too")
    func titles() {
        let trash = Command.trashOrDelete.id
        // Through the protocol, as PaneUI asks: the default of its extension would give the identifier.
        let chrome: any PaneChromeProvider = PaneChrome()
        #expect(chrome.contextMenuTitle(for: trash, hasTrash: true) == "Move to Trash")
        #expect(chrome.contextMenuTitle(for: trash, hasTrash: false) == "Delete…")
        #expect(chrome.contextMenuTitle(for: Command.rename.id, hasTrash: false) == Command.rename.title)
        #expect(chrome.contextMenuTitle(for: "view.sortBy", hasTrash: false) == Command.title(for: "view.sortBy"))
        #expect(Command.deleteImmediately.title == "Delete Immediately…")
    }
}
