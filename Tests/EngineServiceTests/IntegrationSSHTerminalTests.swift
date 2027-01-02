import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import EngineService
@testable import SSHTransport
@testable import TerminalUI

/// The terminal as the app runs it: the argument list of the engine, with the command of AppCore, on the pty of
/// TerminalUI, against `sshd-main`.
@MainActor
@Suite(
    .serialized, .tags(.ssh), .requires(.sshMain), .requiresPasswordLogin, .timeLimit(.minutes(2)),
    .serverEvidence("sshd-main"))
struct Integration_SSH_Terminal {
    @Test(arguments: ["/home/test/seed", "/home/test/scratch/cfm it's \\a!"])
    func startsInTheFolderAndFollowsItsSize(_ folder: String) async throws {
        try await withSSHPool(harness()) { test in
            try await test.connect().value
            try await execute("mkdir -p \(quoted(folder))", on: test)
            let command = try TerminalSession.command(in: path(folder))
            let terminal = try await Terminal(test, adding: command)
            // A prompt of the shell, whatever it is, comes before the output. What is typed is also echoed.
            terminal.type("pwd\n")
            try await terminal.printsLine(folder)
            terminal.type("stty size\n")
            try await terminal.printsLine("24 80")
            terminal.pty.resize(to: TerminalSize(columns: 101, rows: 33))
            terminal.type("stty size\n")
            try await terminal.printsLine("33 101")
            #expect(test.passwordQuestions == 1)
            terminal.type("exit 3\n")
            #expect(try await terminal.status() == 3)
            if folder.contains("scratch") { try await execute("rmdir \(quoted(folder))", on: test) }
        }
    }

    @Test func aFolderThatIsNotThereLeavesAShell() async throws {
        try await withSSHPool(harness()) { test in
            try await test.connect().value
            let terminal = try await Terminal(test, adding: TerminalSession.command(in: path("/nonexistent")))
            terminal.type("pwd\nexit\n")
            try await terminal.printsLine("/home/test")
            _ = try await terminal.status()
            #expect(terminal.output.contains("nonexistent"))
        }
    }

    /// The control run shows that the key would do: the same arguments without the barrier log in.
    @Test(arguments: [Refusal.masterIsGone, .sessionIsRefused])
    func neverLogsInByItself(_ refusal: Refusal) async throws {
        try await withSSHPool(harness(offersKey: true)) { test in
            try await test.connect().value
            let arguments = try await test.pools.terminalInfo(test.spec.id).arguments
            let barrier = try #require(arguments.firstIndex(of: "ProxyCommand=/usr/bin/false"))
            var open = arguments
            open.removeSubrange(barrier - 1...barrier)
            let transport = try #require(test.links.first).transport

            var held: [any SSHChannel] = []
            switch refusal {
            case .masterIsGone: await test.disconnect()
            case .sessionIsRefused:
                while let channel = try? await transport.openExec("echo; exec cat"),
                    (try? await channel.read(upTo: 1)) == Data("\n".utf8)
                {
                    held.append(channel)
                    try #require(held.count < 50, "The server refuses no session")
                }
            }
            // The config file goes with the connection, so its content is kept for the control run.
            let control = try await Terminal(open + ["echo logged in"], config: refusal == .masterIsGone ? test : nil)
            #expect(try await control.status() == 0, "\(control.output)")
            #expect(control.output.contains("logged in"))

            let refused = try await Terminal(
                arguments + ["echo logged in"], config: refusal == .masterIsGone ? test : nil)
            #expect(try await refused.status() == 255, "\(refused.output)")
            let text = refused.output.lowercased()
            #expect(!text.contains("logged in") && !text.contains("password") && !text.contains("(yes/no"))
            #expect(test.passwordQuestions == 1)
            for channel in held { _ = await channel.close() }
        }
    }

    enum Refusal { case masterIsGone, sessionIsRefused }

    // MARK: Helpers

    private func harness(offersKey: Bool = false) throws -> SSHPoolHarness {
        let parts = try #require(TestEndpoints.sshMain).split(separator: ":")
        let test = try SSHPoolHarness(
            host: String(parts[0]), port: try #require(UInt16(parts[1])), user: try #require(TestEndpoints.user),
            password: try #require(TestEndpoints.password))
        if offersKey {
            try writeClientConfig(test.root, identityFile: "\(try #require(TestEndpoints.keyDirectory))/id_ed25519")
        }
        return test
    }

    private func path(_ text: String) throws -> VFSPath {
        try VFSPath(components: text.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
    }

    private func quoted(_ text: String) -> String { "'\(text.replacing("'", with: #"'\''"#))'" }

    private func execute(_ command: String, on test: SSHPoolHarness) async throws {
        let channel = try await #require(test.links.first).transport.openExec(command)
        while try await channel.read(upTo: 4096) != nil {}
        try #require(await channel.close() == 0)
    }
}

/// The login shells of `sshd-nosftp`, which are newer than those of a Mac, in the emulator with its session.
@MainActor
@Suite(
    .serialized, .tags(.ssh), .requires(.sshNoSFTP), .requiresPasswordLogin, .timeLimit(.minutes(2)),
    .serverEvidence("sshd-nosftp"))
struct Integration_SSH_TerminalShells {
    /// tcsh reports no prompts, and goes home in the `/etc/csh.login` of this server. Only bash comes back from there.
    @Test(arguments: [("bash", "/home/test/seed"), ("fish", "/home/test/seed"), ("tcsh", "/home/cfmtest-tcsh")])
    func startsInTheFolderAndFollows(_ shell: String, first: String) async throws {
        let hasShellIntegration = shell != "tcsh"
        let user = "\(try #require(TestEndpoints.user))-\(shell)"
        try await withSSHPool(legacyHarness(on: .sshNoSFTP) { $0.user = user }) { test in
            try await test.connect().value
            let arguments = try await test.pools.terminalInfo(test.spec.id).arguments.map { Array($0.utf8) }
            let folder = "/tmp/cfm-\(UUID().uuidString.prefix(8))-Å it's !x"
            let start = try self.folder("/home/test/seed")
            let emulator = TerminalEmulator(
                settings: SettingsModel(), pasteboard: .withUniqueName(), confirmPaste: { _, _, _ in })
            let session = TerminalSession(connection: test.spec, folder: start, window: WindowID(), screen: emulator)
            session.state = .running
            session.followsPane = true
            var isAtPrompt = false
            let tell = emulator.onPrompt
            emulator.onPrompt = {
                isAtPrompt = $0
                tell?($0)
            }
            defer { emulator.end() }
            @MainActor func text() -> String { emulator.view.accessibilityValue() as? String ?? "" }
            @MainActor func until(_ condition: @escaping @MainActor () -> Bool) async throws {
                do {
                    try await withDeadline(.seconds(15)) { @MainActor in
                        while !condition() { try await Task.sleep(for: .milliseconds(10)) }
                    }
                } catch {
                    Issue.record("The terminal shows: \(text().debugDescription)")
                    throw error
                }
            }
            /// A line of its own, and not what was typed.
            @MainActor func prints(_ line: String) -> Bool { text().split(separator: "\n").contains { $0 == line } }

            try emulator.run(arguments + [try #require(TerminalSession.command(in: start))]) { _ in }
            if hasShellIntegration { try await until { isAtPrompt } }
            emulator.terminal.send(txt: "pwd\r")
            try await until { prints(first) }
            guard hasShellIntegration else {
                #expect(!session.hasShellIntegration)
                return
            }
            try await until { isAtPrompt }

            // Not in a line that is half typed, and again after it was dropped.
            emulator.terminal.send(txt: "ech")
            session.follow(to: try self.folder("/"))
            emulator.terminal.send(txt: shell == "fish" ? "\u{1B}[99;5u" : "\u{3}")
            emulator.terminal.send(txt: "\r")
            try await until { isAtPrompt }
            let bytes = folder.utf8.map { "\\" + String($0, radix: 8) }.joined()
            emulator.terminal.send(txt: "sh -c 'mkdir \"$(printf \"\(bytes)\")\"'\r")
            try await until { isAtPrompt }
            session.follow(to: try self.folder(folder))
            try await until { isAtPrompt }
            emulator.terminal.send(txt: "pwd; rmdir \"$PWD\"\r")
            try await until { prints(folder) }
            try await until { isAtPrompt }
        }
    }

    private func folder(_ text: String) throws -> VFSPath {
        try VFSPath(components: text.split(separator: "/").map { FileName(raw: Data($0.utf8)) })
    }
}

@MainActor private final class Terminal {
    private(set) var output = ""
    private var end: Int32?
    private(set) var pty: PseudoTerminal!

    convenience init(_ test: SSHPoolHarness, adding command: [UInt8]?) async throws {
        let arguments = try await test.pools.terminalInfo(test.spec.id).arguments.map { Array($0.utf8) }
        try self.init(bytes: arguments + [try #require(command)])
    }

    /// With `config`, the file after `-F` is written again, as it is while the connection stands.
    convenience init(_ arguments: [String], config test: SSHPoolHarness?) async throws {
        if let test {
            let file = arguments[try #require(arguments.firstIndex(of: "-F")) + 1]
            let paths = try SSHRuntimePaths(runtimeDirectory: "\(test.root)/run", connection: test.spec.id)
            let contents = try SSHInvocation(spec: test.spec, paths: paths, homeDirectory: "\(test.root)/home")
                .configFile(knownHostsFile: "\(test.root)/known_hosts").contents
            try contents.write(toFile: file, atomically: true, encoding: .utf8)
        }
        try self.init(bytes: arguments.map { Array($0.utf8) })
    }

    private init(bytes: [[UInt8]]) throws {
        pty = try PseudoTerminal(bytes, size: TerminalSize(columns: 80, rows: 24)) { [weak self] in
            // Without the carriage returns: to Swift, one and a line feed are a single character.
            self?.output += String(decoding: $0.filter { $0 != 0x0D }, as: UTF8.self)
        } onEnd: { [weak self] in
            self?.end = $0
        }
    }

    func type(_ text: String) { pty.write(text.utf8) }

    /// Not the echo of something that was typed: a line of its own.
    func printsLine(_ line: String) async throws {
        try await wait { self.output.contains("\n\(line)\n") }
    }

    func status() async throws -> Int32 {
        try await wait { self.end != nil }
        return try #require(end)
    }

    private func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
        do {
            try await withDeadline(.seconds(15)) { @MainActor in
                while !condition() { try await Task.sleep(for: .milliseconds(10)) }
            }
        } catch {
            Issue.record("The terminal shows: \(output.debugDescription)")
            throw error
        }
    }
}
