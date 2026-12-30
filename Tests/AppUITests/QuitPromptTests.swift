import AppKit
import EngineProtocol
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The alert of a quit, which is recorded and never shown.
@MainActor private final class Quit {
    let engine = FakeEngine()
    var alert: NSAlert?
    var respond: QuitPrompt.Respond?
    var closed = 0
    var replies: [Bool] = []
    var gate: QuitGate!
    var prompt: QuitPrompt!
    var transfers: TransferQueueModel!

    init(_ jobs: [Job]) async {
        transfers = await engine.model(jobs)
        gate = QuitGate(transfers: transfers, engine: engine.engine)
        gate.onReply = { [unowned self] in replies.append($0) }
        prompt = QuitPrompt(gate: gate) { [unowned self] alert, respond in
            (self.alert, self.respond) = (alert, respond)
        } close: { [unowned self] _ in
            closed += 1
        }
    }

    func wait(until condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "The condition was not met in time")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Asks to quit and waits for the alert.
    func ask() async throws {
        #expect(gate.shouldTerminate() == .later)
        try await wait { alert != nil }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_QuitPrompt {
    private let running = [TransferSamples.job("a", .running), TransferSamples.job("b", .queued)]

    @Test("The alert has exactly three buttons, the first is the default and Escape cancels")
    func buttons() async throws {
        let quit = await Quit(running)
        try await quit.ask()
        let alert = try #require(quit.alert)
        #expect(alert.buttons.map(\.title) == ["Quit When Transfers Finish", "Quit Now", "Cancel"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["\r", "", "\u{1b}"])
        #expect(alert.messageText == "2 transfers are active")
    }

    @Test("Each button leads to its choice")
    func choices() async throws {
        var quit = await Quit(running)
        try await quit.ask()
        quit.respond?(.alertFirstButtonReturn)
        #expect(quit.gate.isWaitingToQuit && quit.replies == [false])

        quit = await Quit(running)
        try await quit.ask()
        quit.respond?(.alertSecondButtonReturn)
        try await quit.wait { quit.replies == [true] }
        #expect(!quit.gate.isWaitingToQuit)

        quit = await Quit(running)
        try await quit.ask()
        quit.respond?(.alertThirdButtonReturn)
        #expect(!quit.gate.isWaitingToQuit && quit.replies == [false])
        #expect(quit.gate.question == nil && quit.closed == 0)
    }

    @Test("A window that is hidden already comes back too, behind those hidden after it")
    func hiddenWindows() {
        let windows = (0..<3).map { _ in NSWindow() }
        #expect(AppDelegate.hidden([], before: windows) == windows)
        #expect(AppDelegate.hidden([windows[2]], before: windows) == [windows[2], windows[0], windows[1]])
    }

    @Test("The text follows the number of jobs")
    func count() async throws {
        let quit = await Quit(running)
        try await quit.ask()
        quit.engine.jobs = [running[0]]
        await quit.transfers.load()
        try await quit.wait { quit.alert?.messageText == "1 transfer is active" }
        quit.engine.jobs = []
        await quit.transfers.load()
        try await quit.wait { quit.alert?.messageText == "The transfers have finished" }
    }

    @Test("The alert closes when the question goes")
    func closes() async throws {
        let quit = await Quit(running)
        try await quit.ask()
        quit.gate.choose(.cancel)
        try await quit.wait { quit.closed == 1 }
        // What the closed alert still answers counts for nothing.
        quit.respond?(.alertSecondButtonReturn)
        #expect(quit.replies == [false])
    }
}
