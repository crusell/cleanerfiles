import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A terminal without a process or a view.
@MainActor private final class FakeScreen: TerminalScreen {
    private(set) var commands: [[String]] = []
    private(set) var ends = 0
    private let error: VFSError?
    private var onEnd: (@MainActor (Int32) -> Void)?

    init(error: VFSError?) { self.error = error }

    func run(_ arguments: [[UInt8]], onEnd: @escaping @MainActor (Int32) -> Void) throws(VFSError) {
        if let error { throw error }
        commands.append(arguments.map { String(decoding: $0, as: UTF8.self) })
        self.onEnd = onEnd
    }

    func end() { ends += 1 }
    var onPrompt: (@MainActor (Bool) -> Void)?
    private(set) var typed: [String] = []
    var refuses = false
    func enter(_ line: [UInt8]) -> Bool {
        if refuses { return false }
        typed.append(String(decoding: line, as: UTF8.self))
        onPrompt?(false)
        return true
    }
    func exit(_ status: Int32) { onEnd?(status) }
}

/// A window on /srv of a server, with an engine whose answers the test writes.
@MainActor private final class Terminals {
    let app: RemotePaneFixture
    let spec: ConnectionSpec
    let main: MainWindow
    private(set) var screens: [FakeScreen] = []
    var nextError: VFSError?
    var window: WindowModel { main.model }
    var model: TerminalSessionModel { window.terminals! }
    var engine: JobEngineDouble { app.engine }
    let info = Reply.terminalInfo(TerminalInfo(arguments: ["ssh", "h"]))

    init(_ spec: ConnectionSpec = sftp()) async throws {
        app = try await RemotePaneFixture()
        self.spec = try await app.save(spec)
        app.makeTerminal = { FakeScreen(error: nil) }
        main = try app.launch()
        try await app.show(self.spec, in: main)
        model.makeScreen = { [unowned self] in
            let screen = FakeScreen(error: nextError)
            screens.append(screen)
            return screen
        }
    }

    /// What the engine was asked about terminals.
    var requests: [Request] {
        engine.requests.filter {
            switch $0 {
            case .openTerminalInfo, .terminalOpened, .terminalClosed: true
            default: false
            }
        }
    }

    /// Opens one with the command, until it runs.
    @discardableResult
    func open(isFirst: Bool = true) async throws -> TerminalSession {
        window.perform(.openTerminalHere)
        let session = try #require(window.terminal)
        try await start(session, isFirst: isFirst)
        return session
    }

    func start(_ session: TerminalSession, isFirst: Bool = true) async throws {
        try await engine.next(.openTerminalInfo(spec.id)).reply(info)
        if isFirst { try await engine.next(.terminalOpened(spec.id)).reply(.done) }
        try await until { session.state == .running }
    }

    func engineHearsOfTheEnd() async throws { try await engine.next(.terminalClosed(spec.id)).reply(.done) }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_TerminalSessions {
    // MARK: - The command

    @Test("Open Terminal Here needs a connected server with a shell", arguments: [ConnectionProtocol.sftp, .scp])
    func enabledOverSSH(_ proto: ConnectionProtocol) async throws {
        var spec = sftp()
        if proto == .scp {
            spec = ConnectionSpec(name: "Example", protocol: .scp, host: "example.org")
            spec.user = "demo"
        }
        let test = try await Terminals(spec)
        #expect(test.window.state(of: .openTerminalHere) == .enabled)
        test.app.report(test.spec, .reconnecting(attempt: 1))
        #expect(test.window.state(of: .openTerminalHere) == .disabled(.notConnected))
        test.window.perform(.openTerminalHere)
        #expect(test.model.sessions.isEmpty)
        test.window.activePane = .second
        #expect(test.window.state(of: .openTerminalHere) == .disabled(.notOnServer))
    }

    @Test(
        "A server without a shell has no terminal",
        arguments: ConnectionProtocol.allCases.filter { $0 != .sftp && $0 != .scp })
    func disabledWithoutShell(_ proto: ConnectionProtocol) async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save(ConnectionSpec(name: "Example", protocol: proto, host: "example.org"))
        app.makeTerminal = { FakeScreen(error: nil) }
        let main = try app.launch()
        try await until { main.remote?.saved.isEmpty == false }
        app.base.connections.add(spec.id)
        app.report(spec, .connected)
        main.model.pane(.first).currentTab.navigate(to: try folder(spec, "srv"))
        #expect(main.model.state(of: .openTerminalHere) == .disabled(.noShell))
        main.model.perform(.showTerminal)
        #expect(main.model.bottomPanel.tab == .terminal && main.model.terminals?.sessions.isEmpty == true)
    }

    // MARK: - Opening

    @Test("Opening asks for the arguments, runs them in the folder of the pane, and then tells the engine")
    func open() async throws {
        let test = try await Terminals()
        test.window.perform(.openTerminalHere)
        let session = try #require(test.window.terminal)
        #expect(session.state == .opening && session.connection == test.spec.id && session.name == "demo@example.org")
        #expect(test.window.bottomPanel.tab == .terminal && test.window.bottomPanelHasFocus)
        let call = try await test.engine.next(.openTerminalInfo(test.spec.id))
        #expect(test.requests == [.openTerminalInfo(test.spec.id)] && test.screens[0].commands.isEmpty)
        call.reply(test.info)
        try await test.engine.next(.terminalOpened(test.spec.id)).reply(.done)
        #expect(session.state == .running)
        let command = String(decoding: try #require(TerminalSession.command(in: try path("srv"))), as: UTF8.self)
        #expect(test.screens[0].commands == [["ssh", "h", command]])
        #expect(test.requests == [.openTerminalInfo(test.spec.id), .terminalOpened(test.spec.id)])
    }

    @Test("Only the first session of a connection is announced, and only the end of the last one")
    func count() async throws {
        let test = try await Terminals()
        let first = try await test.open()
        let second = try await test.open(isFirst: false)
        #expect(first !== second && test.window.terminal === second)
        test.model.close(second)
        #expect(test.window.terminal === first && test.screens[1].ends == 1)
        try await test.engine.settle()
        #expect(!test.requests.contains(.terminalClosed(test.spec.id)))
        test.model.close(first)
        try await test.engineHearsOfTheEnd()
        #expect(test.model.sessions.isEmpty && test.window.terminal == nil)
        #expect(test.requests.count { $0 == .terminalOpened(test.spec.id) } == 1)
        #expect(test.requests.last == .terminalClosed(test.spec.id))
    }

    @Test("A session that cannot open ends, and the engine hears of no terminal", arguments: [true, false])
    func cannotOpen(engineRefuses: Bool) async throws {
        let test = try await Terminals()
        if !engineRefuses { test.nextError = .serverBusy(retryAfter: nil) }
        test.window.perform(.openTerminalHere)
        let call = try await test.engine.next(.openTerminalInfo(test.spec.id))
        if engineRefuses { call.fail(.serverBusy(retryAfter: nil)) } else { call.reply(test.info) }
        let session = try #require(test.window.terminal)
        try await until { session.state == .ended(.failed) }
        try await test.engine.settle()
        #expect(test.requests == [.openTerminalInfo(test.spec.id)])
    }

    @Test("A session that is closed before the engine answers runs nothing")
    func closedEarly() async throws {
        let test = try await Terminals()
        test.window.perform(.openTerminalHere)
        let call = try await test.engine.next(.openTerminalInfo(test.spec.id))
        test.model.close(try #require(test.window.terminal))
        call.reply(test.info)
        try await test.engine.settle()
        #expect(test.screens[0].commands.isEmpty && test.requests == [.openTerminalInfo(test.spec.id)])
    }

    // MARK: - The end

    @Test("When the shell ends the screen stays", arguments: [Int32(0), 1, 255])
    func exit(_ status: Int32) async throws {
        let test = try await Terminals()
        let session = try await test.open()
        test.screens[0].exit(status)
        // 255 is that of ssh itself.
        #expect(session.state == .ended(status == 255 ? .failed : .exited))
        try await test.engineHearsOfTheEnd()
        #expect(test.window.terminal === session && session.screen === test.screens[0])
        test.model.close(session)
        try await test.engine.settle()
        #expect(test.requests.count { $0 == .terminalClosed(test.spec.id) } == 1)
    }

    @Test("A lost connection ends the session and keeps its screen; Reconnect starts a new session")
    func lost() async throws {
        let test = try await Terminals()
        let session = try await test.open()
        test.app.report(test.spec, .reconnecting(attempt: 1))
        try await until { session.state == .ended(.connectionLost) }
        #expect(test.screens[0].ends == 1 && test.window.terminal === session)
        try await test.engineHearsOfTheEnd()
        // What ssh says afterwards changes nothing.
        test.screens[0].exit(255)
        #expect(session.state == .ended(.connectionLost))

        test.app.report(test.spec, .disconnected(.idle))
        test.model.reconnect(session)
        let next = try #require(test.window.terminal)
        #expect(next !== session && next.state == .opening && next.folder == session.folder)
        try await test.app.finish(test.spec, pin: test.app.pin)
        try await test.start(next)
        #expect(test.screens.count == 2 && test.screens[0].commands.count == 1)
        #expect(test.model.sessions.map(\.id) == [session.id, next.id])
        let expected: [Request] = [
            .openTerminalInfo(test.spec.id), .terminalOpened(test.spec.id), .terminalClosed(test.spec.id),
            .openTerminalInfo(test.spec.id), .terminalOpened(test.spec.id),
        ]
        #expect(test.requests == expected)
    }

    @Test("A connection that is lost and back at once has still ended the session")
    func blink() async throws {
        let test = try await Terminals()
        let session = try await test.open()
        test.app.report(test.spec, .reconnecting(attempt: 1), .connected)
        try await until { session.state == .ended(.connectionLost) }
        try await test.engineHearsOfTheEnd()
    }

    @Test("Reconnect over a connection that stands does not connect")
    func reconnectConnected() async throws {
        let test = try await Terminals()
        let session = try await test.open()
        test.screens[0].exit(0)
        try await test.engineHearsOfTheEnd()
        let connects = test.app.connects
        test.model.reconnect(session)
        try await test.start(try #require(test.window.terminal))
        #expect(test.app.connects == connects)
    }

    @Test("A Reconnect that fails ends the new session")
    func reconnectFails() async throws {
        let test = try await Terminals()
        let session = try await test.open()
        test.app.report(test.spec, .disconnected(.idle))
        try await test.engineHearsOfTheEnd()
        test.model.reconnect(session)
        try await test.engine.next(.connect(test.spec, certificatePin: test.app.pin)).fail(.connectionLost)
        let next = try #require(test.window.terminal)
        try await until { next.state == .ended(.failed) }
        #expect(next !== session)
    }

    @Test("A window takes its sessions with it, and no others")
    func windowCloses() async throws {
        let test = try await Terminals()
        try await test.open()
        let other = test.app.open()
        #expect(other.model.terminal == nil)
        other.willClose()
        #expect(test.model.sessions.count == 1)
        test.main.willClose()
        #expect(test.model.sessions.isEmpty && test.screens[0].ends == 1)
        try await test.engineHearsOfTheEnd()
    }

    // MARK: - The panel

    @Test("Show Terminal opens a session for the server of the pane, shows it again, and hides the panel")
    func show() async throws {
        let test = try await Terminals()
        #expect(test.window.state(of: .showTerminal) == .enabled)
        test.window.perform(.showTerminal)
        #expect(test.window.bottomPanel.tab == .terminal && test.window.bottomPanelHasFocus)
        let session = try #require(test.window.terminal)
        #expect(test.window.state(of: .showTerminal) == CommandState(isChecked: true))
        test.window.perform(.showTerminal)
        #expect(test.window.bottomPanel.tab == nil && !test.window.bottomPanelHasFocus)
        test.window.perform(.showTerminal)
        #expect(test.window.terminal === session && test.model.sessions.count == 1)
        test.window.perform(.showTransfers)
        #expect(test.window.bottomPanel.tab == .transfers && test.model.sessions.count == 1)
    }

    @Test("In a folder on the Mac the panel opens without a session")
    func showLocally() async throws {
        let test = try await Terminals()
        test.window.activePane = .second
        test.window.perform(.showTerminal)
        #expect(test.window.bottomPanel.tab == .terminal && test.model.sessions.isEmpty)
        // There is nothing in it that takes the keyboard.
        #expect(!test.window.bottomPanelHasFocus)
        test.window.perform(.focusNextRegion)
        #expect(!test.window.bottomPanelHasFocus)
    }

    @Test("Closing the last session gives the keyboard back to the pane, and closing another one does not")
    func closeWithFocus() async throws {
        let test = try await Terminals()
        try await test.open()
        try await test.open(isFirst: false)
        var focused = 0
        test.window.onFocusFileView = { focused += 1 }
        test.window.closeTerminal()
        #expect(focused == 0 && test.window.bottomPanelHasFocus && test.model.sessions.count == 1)
        test.window.closeTerminal()
        #expect(focused == 1 && !test.window.bottomPanelHasFocus && test.model.sessions.isEmpty)
        try await test.engineHearsOfTheEnd()
    }

    @Test("A new session of the engine hears of the terminals that run")
    func renewal() async throws {
        let test = try await Terminals()
        let session = try await test.open()
        test.app.base.connections.engineChanged(to: .idle)
        try await test.engine.next(.terminalOpened(test.spec.id)).reply(.done)
        #expect(session.state == .running)
        #expect(test.requests.count { $0 == .terminalOpened(test.spec.id) } == 2)
    }

    @Test("Reconnect shows a question that waits in the background")
    func reconnectAsks() async throws {
        let test = try await Terminals()
        let session = try await test.open()
        test.app.report(test.spec, .reconnecting(attempt: 1))
        try await test.engineHearsOfTheEnd()
        let reply = test.app.base.ask(.password, test.spec)
        try await until { test.app.base.coordinator.needsAttention(test.spec.id) }
        test.model.reconnect(session)
        try await until { test.app.base.queue.prompt(in: test.window.id) != nil }
        // The same login goes on.
        let call = try await test.engine.next(.connect(test.spec, certificatePin: test.app.pin))
        reply.cancel()
        test.app.report(test.spec, .connected)
        call.reply(.done)
        try await test.start(try #require(test.window.terminal))
    }

    @Test("The keys of the tabs go around the sessions of the window")
    func step() async throws {
        let test = try await Terminals()
        test.window.showTerminalSession(by: 1)
        let first = try await test.open()
        test.window.showTerminalSession(by: 1)
        #expect(test.window.terminal === first)
        let second = try await test.open(isFirst: false)
        let third = try await test.open(isFirst: false)
        test.window.showTerminalSession(by: 1)
        #expect(test.window.terminal === first)
        test.window.showTerminalSession(by: 1)
        #expect(test.window.terminal === second)
        test.window.showTerminalSession(by: -1)
        test.window.showTerminalSession(by: -1)
        #expect(test.window.terminal === third)
    }

    // MARK: - Follow active pane

    @Test("A session follows the pane only at a prompt that its shell reports, and when the user wants it")
    func follow() async throws {
        let test = try await Terminals()
        let session = try await test.open()
        let screen = test.screens[0]
        let tab = test.window.pane(.first).currentTab
        func go(_ name: String) async throws {
            tab.navigate(to: try folder(test.spec, name))
            await mainActorTurns()
        }
        #expect(!session.hasShellIntegration)
        session.followsPane = true
        try await go("a")
        #expect(screen.typed.isEmpty)
        screen.onPrompt?(true)
        #expect(session.hasShellIntegration && screen.typed.isEmpty, "Nothing by itself")

        session.followsPane = false
        try await go("b")
        #expect(screen.typed.isEmpty)
        session.followsPane = true
        try await go("it's")
        #expect(screen.typed == ["cd '/it'\\''s'"])

        // While that runs, only the last folder counts.
        try await go("c")
        try await go("d")
        #expect(screen.typed.count == 1)
        screen.onPrompt?(true)
        #expect(screen.typed.count == 2 && screen.typed.last == "cd '/d'")

        // What the user types ends it, and a folder that waited.
        try await go("x")
        screen.onPrompt?(false)
        screen.onPrompt?(true)
        #expect(screen.typed.count == 2)

        // A command of the user runs or is being typed: the folder is not caught up with.
        screen.onPrompt?(false)
        try await go("e")
        screen.onPrompt?(true)
        #expect(screen.typed.count == 2)

        // One that the shell cannot take yet waits at this prompt, the last of them, and not for the next one.
        screen.refuses = true
        try await go("y")
        screen.onPrompt?(false)
        screen.onPrompt?(true)
        screen.refuses = false
        screen.onPrompt?(true)
        #expect(screen.typed.count == 2)
        screen.refuses = true
        try await go("y")
        try await go("z")
        screen.refuses = false
        screen.onPrompt?(true)
        #expect(screen.typed.count == 3 && screen.typed.last == "cd '/z'")
        screen.onPrompt?(true)
        #expect(screen.typed.count == 3)

        // Not to a folder on the Mac, nor to one whose name no shell gets.
        test.window.activePane = .second
        await mainActorTurns()
        #expect(screen.typed.count == 3)
        test.window.activePane = .first
        await mainActorTurns()
        #expect(screen.typed.count == 4 && screen.typed.last == "cd '/z'")
        screen.onPrompt?(true)
        try await go("a\nb")
        #expect(screen.typed.count == 4)

        screen.exit(0)
        try await go("f")
        #expect(screen.typed.count == 4)
        try await test.engineHearsOfTheEnd()
    }

    // MARK: - The folder

    @Test(
        "The login shell starts in the folder, whatever its name and whichever shell the server runs",
        arguments: ["it's", #"a\b"#, "!x $HOME `id` \"q\"", "-n", "å ö"], ["sh", "zsh", "tcsh"])
    func startsInFolder(_ name: String, shell: String) throws {
        // `pwd` prints no symbolic link here.
        let root = URL(filePath: "/private/tmp/cfm-\(UUID().uuidString.prefix(8))")
        let folder = root.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let login = root.appending(path: "login")
        try "#!/bin/sh\npwd\necho \"$1\"\n".write(to: login, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: login.path)

        let components = folder.pathComponents.dropFirst().map { FileName(raw: Data($0.utf8)) }
        let command = try #require(TerminalSession.command(in: VFSPath(components: components)))
        let process = Process()
        process.executableURL = URL(filePath: "/bin/\(shell)")
        process.arguments = ["-c", String(decoding: command, as: UTF8.self)]
        // No start-up file of the user.
        process.environment = ["HOME": root.path, "SHELL": login.path, "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        #expect(text == "\(folder.path)\n-l\n")
    }

    /// The csh of BSD takes no word of 1,024 bytes.
    @Test("No word of the command is long, and no character is cut")
    func shortWords() throws {
        let name = String(repeating: "å'!", count: 60)
        let folder = try VFSPath(components: (0..<20).map { _ in FileName(raw: Data(name.utf8)) })
        let bytes = try #require(TerminalSession.command(in: folder))
        let command = try #require(String(bytes: bytes, encoding: .utf8))
        let words = command.components(separatedBy: "' '")
        #expect(words.count > 5 && words.allSatisfy { $0.utf8.count < 1_000 })
    }

    @Test("Bytes that are no text reach the shell as they are, and a control character does not")
    func rawNames() throws {
        func command(_ name: [UInt8]) throws -> [UInt8]? {
            TerminalSession.command(in: try VFSPath(components: [FileName(raw: Data(name))]))
        }
        #expect(try command([0xFF, 0x41])?.contains(0xFF) == true)
        #expect(try command([UInt8]("a\nb".utf8)) == nil)
        #expect(try command([0x1B]) == nil)
        // A drive, as the SFTP server of Windows names it. Its shell knows no `exec`.
        #expect(try command([UInt8]("C:".utf8)) == nil)
    }
}
