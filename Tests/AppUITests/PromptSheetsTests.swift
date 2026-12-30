import AppKit
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// A parent window that is never ordered in, with its state held here, and the sheets that the presenter puts on it.
@MainActor private final class Screen {
    let parent: NSWindow
    let other: NSWindow
    var isShown = true
    var hasOtherSheet = false
    var key: NSWindow?
    /// The sheet that is up.
    private(set) var sheet: NSPanel?
    private(set) var begun = 0
    private(set) var ended = 0

    init() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        parent = Self.window()
        other = Self.window()
        key = parent
    }

    private static func window() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 600, height: 400), styleMask: .titled,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    var surroundings: PromptSheetPresenter.Surroundings {
        var surroundings = PromptSheetPresenter.Surroundings(window: { [weak self] in self?.parent })
        surroundings.isShown = { [unowned self] _ in isShown }
        surroundings.hasOtherSheet = { [unowned self] _ in hasOtherSheet }
        surroundings.keyWindow = { [unowned self] in key }
        surroundings.begin = { [unowned self] sheet, _ in
            #expect(self.sheet == nil, "One sheet at a time")
            self.sheet = sheet as? NSPanel
            begun += 1
        }
        surroundings.end = { [unowned self] sheet, _ in
            #expect(self.sheet === sheet)
            self.sheet = nil
            ended += 1
        }
        return surroundings
    }

    /// As AppKit tells of the parent.
    func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: parent)
    }

    private func press(_ characters: String, keyCode: UInt16) throws {
        let sheet = try #require(sheet)
        sheet.layoutIfNeeded()
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: sheet.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false,
            keyCode: keyCode)!
        _ = sheet.performKeyEquivalent(with: event)
    }

    func pressReturn() throws { try press("\r", keyCode: 36) }
    func pressEscape() throws { try press("\u{1b}", keyCode: 53) }
}

/// A main window with its presenter over a queue of a fake engine.
@MainActor private final class Fixture {
    let engine = FakeEngine()
    let screen = Screen()
    let job = TransferSamples.job("a", .running, decisions: 1)
    let transfers: TransferQueueModel
    let prompts = PromptQueue()
    let conflicts: ConflictModel
    let window: MainWindow
    var presenter: PromptSheetPresenter!

    init() async {
        transfers = await engine.model([job])
        conflicts = ConflictModel(transfers: transfers, prompts: prompts)
        let files = InMemoryFileSystem(id: .local)
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { _ in AsyncStream { $0.finish() } })
        window = MainWindows(
            arguments: [], services: services, transfers: transfers, prompts: prompts, conflicts: conflicts
        ) { _ in }.window(UUID())
        window.didOpen()
        presenter = PromptSheetPresenter(main: window, surroundings: screen.surroundings)
    }

    func question(_ item: JobItemID = 1, name: String = "a.txt", size: UInt64 = 10) -> Conflict {
        let entry = Entry(
            name: FileName(raw: Data(name.utf8)), kind: .file, size: size, modified: nil, isHidden: false,
            backendSpecific: [:])
        return Conflict(
            jobID: job.id, itemID: item, kind: .fileExists, source: entry, destination: entry, remaining: 0)
    }

    func raise(_ conflict: Conflict) {
        _ = transfers.receive(.conflictRaised(conflict))
    }

    var resolutions: [ConflictResolution] {
        engine.requests.compactMap { if case .resolveConflict(let resolution) = $0 { resolution } else { nil } }
    }

    /// Long enough for a loaded machine.
    func wait(
        _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, what, sourceLocation: sourceLocation)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lets what is under way happen, before something is expected not to have happened.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PromptSheets {
    @Test("A question opens one sheet, an answer closes it and is sent once, and the next one gets a new sheet")
    func answering() async throws {
        let fixture = await Fixture()
        let screen = fixture.screen
        #expect(screen.sheet == nil)
        fixture.raise(fixture.question(1))
        try await fixture.wait("A sheet") { screen.sheet != nil }
        let first = screen.sheet
        fixture.raise(fixture.question(2, name: "b.txt"))
        try await fixture.settle()
        #expect(screen.begun == 1 && screen.sheet === first)
        try screen.pressReturn()
        try await fixture.wait("The next sheet") { screen.begun == 2 }
        #expect(screen.ended == 1 && screen.sheet !== first)
        #expect(fixture.resolutions.map(\.itemID) == [1])
        #expect(fixture.presenter.shown?.itemID == 2)
        try screen.pressReturn()
        try await fixture.wait("No sheet") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 2 && fixture.resolutions.map(\.itemID) == [1, 2])
    }

    @Test("A newer question for the same item updates the open sheet, also after an answer that was out of date")
    func replaced() async throws {
        let fixture = await Fixture()
        let screen = fixture.screen
        fixture.raise(fixture.question())
        try await fixture.wait("A sheet") { screen.sheet != nil }
        let sheet = screen.sheet
        fixture.raise(fixture.question(size: 20))
        try await fixture.wait("The new question") { fixture.presenter.shown == fixture.question(size: 20) }
        #expect(screen.sheet === sheet && screen.begun == 1)
        // The answer is under way when the next question arrives.
        try screen.pressReturn()
        fixture.raise(fixture.question(size: 30))
        try await fixture.wait("The newest question") { fixture.presenter.shown == fixture.question(size: 30) }
        #expect(screen.sheet === sheet && fixture.resolutions.isEmpty)
        try screen.pressReturn()
        try await fixture.wait("No sheet") { screen.sheet == nil }
        try await fixture.wait("One answer") { fixture.resolutions.count == 1 }
    }

    @Test("The sheet waits while another sheet is attached or the window is hidden, and comes afterwards")
    func waiting() async throws {
        let fixture = await Fixture()
        let screen = fixture.screen
        screen.hasOtherSheet = true
        fixture.raise(fixture.question())
        try await fixture.settle()
        #expect(screen.begun == 0)
        screen.hasOtherSheet = false
        screen.post(NSWindow.didEndSheetNotification)
        try await fixture.wait("After the other sheet") { screen.sheet != nil }

        // Quit When Transfers Finish orders the window out.
        screen.isShown = false
        screen.post(NSWindow.didChangeOcclusionStateNotification)
        try await fixture.wait("Gone with its window") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 1 && fixture.resolutions.isEmpty)
        screen.isShown = true
        screen.post(NSWindow.didDeminiaturizeNotification)
        try await fixture.wait("Back with its window") { screen.sheet != nil }
        #expect(screen.begun == 2 && fixture.resolutions.isEmpty)
    }

    @Test("It is presented when the parent is key or no window is, else when the parent becomes key")
    func keyWindow() async throws {
        let fixture = await Fixture()
        let screen = fixture.screen
        screen.key = nil
        fixture.raise(fixture.question(1))
        try await fixture.wait("No window is key") { screen.sheet != nil }
        // It stays when another window becomes key.
        screen.key = screen.other
        screen.post(NSWindow.didChangeOcclusionStateNotification)
        try await fixture.settle()
        #expect(screen.ended == 0)

        fixture.raise(fixture.question(2))
        try screen.pressReturn()
        try await fixture.wait("The first one is answered") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 1, "Another window is key")
        screen.key = screen.parent
        screen.post(NSWindow.didBecomeKeyNotification)
        try await fixture.wait("The parent is key") { screen.sheet != nil }
        #expect(screen.begun == 2)
    }

    @Test("Loss of the engine closes the sheet without an answer")
    func engineLost() async throws {
        let fixture = await Fixture()
        fixture.raise(fixture.question())
        try await fixture.wait("A sheet") { fixture.screen.sheet != nil }
        fixture.transfers.engineChanged(to: .interrupted)
        try await fixture.wait("No sheet") { fixture.screen.sheet == nil }
        try await fixture.settle()
        #expect(fixture.resolutions.isEmpty)
    }

    @Test("Escape puts the question aside, and Resolve brings it back")
    func later() async throws {
        let fixture = await Fixture()
        let screen = fixture.screen
        fixture.raise(fixture.question())
        try await fixture.wait("A sheet") { screen.sheet != nil }
        try screen.pressEscape()
        try await fixture.wait("Put aside") { screen.sheet == nil }
        try await fixture.settle()
        #expect(screen.begun == 1 && fixture.resolutions.isEmpty)
        fixture.conflicts.resolve(fixture.job.id, in: fixture.window.model.id)
        try await fixture.wait("Back") { screen.sheet != nil }
        #expect(screen.begun == 2 && fixture.resolutions.isEmpty)
    }

    @Test("Once the quit cannot be cancelled no sheet opens, and nor after the presenter is taken down")
    func over() async throws {
        let fixture = await Fixture()
        fixture.raise(fixture.question())
        try await fixture.wait("A sheet") { fixture.screen.sheet != nil }
        fixture.prompts.cancelAll()
        try await fixture.wait("No sheet") { fixture.screen.sheet == nil }
        fixture.raise(fixture.question(2))
        try await fixture.settle()
        #expect(fixture.screen.begun == 1 && fixture.resolutions.isEmpty)

        let other = await Fixture()
        other.raise(other.question())
        try await other.wait("A sheet") { other.screen.sheet != nil }
        other.presenter.takeDown()
        #expect(other.screen.sheet == nil)
        other.screen.post(NSWindow.didBecomeKeyNotification)
        try await other.settle()
        #expect(other.screen.begun == 1 && other.resolutions.isEmpty)
    }

    @Test("The sheet can be key but not main, and holds up neither a quit nor a hidden app")
    func panel() async throws {
        let fixture = await Fixture()
        fixture.raise(fixture.question())
        try await fixture.wait("A sheet") { fixture.screen.sheet != nil }
        let sheet = try #require(fixture.screen.sheet)
        #expect(sheet.canBecomeKey)
        #expect(!sheet.canBecomeMain)
        #expect(!sheet.preventsApplicationTerminationWhenModal)
        #expect(!sheet.hidesOnDeactivate)
        #expect(!sheet.isVisible && !fixture.screen.parent.isVisible)
        // As it opens, before anything has laid it out.
        #expect(sheet.frame.width == ConflictSheet.contentWidth + 40 && sheet.frame.height > 100)
    }

    @Test("Attention is asked for once each time a question has no window")
    func attention() async throws {
        let fixture = await Fixture()
        var requests = 0
        let attention = PromptAttention(conflicts: fixture.conflicts) { requests += 1 }
        fixture.raise(fixture.question(1))
        try await fixture.settle()
        #expect(requests == 0, "A window is open")
        fixture.window.willClose()
        try await fixture.wait("Asked") { requests == 1 }
        fixture.raise(fixture.question(2))
        try await fixture.settle()
        #expect(requests == 1)
        _ = attention
    }
}
