import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import TerminalUI

/// Shells of this Mac with the start command of AppCore, in the emulator, with a home of the test's own.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_TerminalShells {
    @Test(
        "bash starts in the folder after its login files, keeps what they set, and follows the pane",
        arguments: [
            "",
            "PROMPT_COMMAND=\"echo x >> ~/hook; $PROMPT_COMMAND\"",
            "PROMPT_COMMAND=\"$PROMPT_COMMAND; echo x >> ~/hook\"",
            "PROMPT_COMMAND=\"$PROMPT_COMMAND\"$'\\n''PS1=\"new $ \"; echo x >> ~/hook'",
            "PROMPT_COMMAND+=('echo x >> ~/hook')",
            "trap 'echo x >> ~/hook' DEBUG",
            "PS1='\\[\\e]133;A;user=1\\a\\]$ '",
            "set -u",
            "KEEP=$PROMPT_COMMAND; pre() { eval \"$KEEP\"; echo x >> ~/hook; }; PROMPT_COMMAND=pre",
            "PROMPT_COMMAND=\"{ $PROMPT_COMMAND; } 2>/dev/null; echo x >> ~/hook\"",
            "PROMPT_COMMAND=\"$PROMPT_COMMAND && echo x >> ~/hook\"",
            "foo2() { echo $? >> ~/hook; }; PROMPT_COMMAND=\"${PROMPT_COMMAND:+$PROMPT_COMMAND; }foo2\"",
        ])
    func bash(_ line: String) async throws {
        let test = try Shell(
            "bash", folder: "it's !x $(echo RAN) Å",
            files: [".bash_profile": "PS1='P$ '\nalias hey='echo alias'\nfoo() { echo function; }\n\(line)\ncd\n"])
        defer { test.close() }
        // A prompt that is made anew each time has the mark from the second one on.
        if line.contains("new $") { test.type("\r") }
        try await test.prompt()
        #expect(test.session.hasShellIntegration)
        #expect(try await test.answer("pwd") == test.path("it's !x $(echo RAN) Å"))
        #expect(try await test.answer("hey; foo") == "alias\nfunction")
        #expect(try await test.answer("env | grep -c cfm-begin") == "0")
        // Three commands so far, and this one.
        #expect(try await test.answer("history | grep -c .") == "4")
        if line.contains("hook"), !line.contains("+=") { #expect(test.hasFile("hook")) }
        #expect(!test.text.contains("syntax error"))
        if line.contains("echo $?") {
            _ = try await test.answer("false")
            test.type("false\r")
            #expect(try await test.answer("tail -1 ~/hook") == "1")
        }

        try await test.follow(to: "b c")
        #expect(try await test.answer("pwd") == test.path("b c"))
        // Another shell has nothing of ours.
        #expect(try await test.answer("bash -c 'echo \"${PROMPT_COMMAND-none}\"'") == "none")
    }

    @Test("bash starts as it would by itself when a login file replaces PROMPT_COMMAND")
    func bashWithoutIt() async throws {
        let test = try Shell(
            "bash", folder: "a", files: [".bash_profile": "PS1='P$ '\nPROMPT_COMMAND='echo x >> ~/hook'\n"])
        defer { test.close() }
        #expect(try await test.answer("pwd") == test.path("a"))
        #expect(try await test.answer("echo \"$PROMPT_COMMAND\"; declare -F") == "echo x >> ~/hook")
        #expect(!test.session.hasShellIntegration)
        // bash keeps a variable from the environment in the environment, whatever its value.
        #expect(try await test.answer("env | grep PROMPT_COMMAND") == "PROMPT_COMMAND=echo x >> ~/hook")
    }

    @Test("bash keeps a PROMPT_COMMAND that the server has in its environment")
    func bashWithInheritedCommand() async throws {
        let test = try Shell(
            "bash", folder: "a", files: [".bash_profile": "PS1='P$ '\ncd\n"],
            environment: ["PROMPT_COMMAND=echo x >> ~/hook"])
        defer { test.close() }
        try await test.prompt()
        #expect(try await test.answer("pwd") == test.path("a") && test.hasFile("hook"))
        // And hands just that on.
        #expect(try await test.answer("bash -c 'echo \"$PROMPT_COMMAND\"'") == "echo x >> ~/hook")
    }

    @Test("A folder that is not there leaves bash where it was")
    func bashNoFolder() async throws {
        let test = try Shell("bash", folder: "a", files: [".bash_profile": "PS1='P$ '\n"], removesFolder: true)
        defer { test.close() }
        try await test.prompt()
        #expect(try await test.answer("pwd") == FileManager.default.currentDirectoryPath)
    }

    @Test("zsh follows into a folder that waited for it to take a paste, and not into a half-typed line")
    func zsh() async throws {
        let marks = "PROMPT=$'%{\\e]133;A\\a%}%% '\npreexec() { printf '\\e]133;C\\a' }\nsetopt no_always_last_prompt\n"
        let test = try Shell("zsh", folder: "a", files: [".zshrc": marks, "git1": "", "git2": ""])
        defer { test.close() }
        try await test.prompt()
        try await test.follow(to: "Å it's !x")
        #expect(try await test.answer("pwd") == test.path("Å it's !x"))

        _ = try await test.answer("cd")
        try await test.prompt()
        test.type("ls gi")
        test.type("\u{4}")
        // The list, and the prompt again.
        try await test.until("The list") { test.text.contains("git1") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!test.isAtPrompt)
        test.session.follow(to: try test.folder("a"))
        test.type("\u{3}")
        try await test.prompt()
        #expect(try await test.answer("pwd") == test.home)
    }
}

/// A login shell, with the session that follows.
@MainActor private final class Shell {
    let session: TerminalSession
    let home: String
    private let root: String
    private let emulator = makeEmulator()
    private(set) var isAtPrompt = false
    private var answers = 0

    init(
        _ name: String, folder: String, files: [String: String], removesFolder: Bool = false, environment: [String] = []
    ) throws {
        // `pwd` prints no symbolic link here.
        root = "/private/tmp/cfm-\(UUID().uuidString.prefix(8))"
        home = "\(root)/home"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        for (file, text) in files { try text.write(toFile: "\(home)/\(file)", atomically: true, encoding: .utf8) }
        let start = try Self.folder(root, folder)
        if removesFolder { try FileManager.default.removeItem(atPath: "\(root)/\(folder)") }
        session = TerminalSession(
            connection: ConnectionSpec(protocol: .sftp, host: "example.org"), folder: start, window: WindowID(),
            screen: emulator)
        session.state = .running
        session.followsPane = true
        let tell = emulator.onPrompt
        emulator.onPrompt = { [weak self] in
            self?.isAtPrompt = $0
            tell?($0)
        }
        let shell = "/bin/\(name)"
        let arguments =
            [
                "/usr/bin/env", "-i", "HOME=\(home)", "SHELL=\(shell)", "TERM=xterm-256color", "LANG=en_US.UTF-8",
                "PATH=/usr/bin:/bin", "BASH_SILENCE_DEPRECATION_WARNING=1",
            ].map { Array($0.utf8) } + (environment + [shell, "-c"]).map { Array($0.utf8) } + [
                try #require(TerminalSession.command(in: start))
            ]
        try emulator.run(arguments) { _ in }
    }

    func close() {
        emulator.end()
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Makes it too.
    private static func folder(_ root: String, _ name: String) throws -> VFSPath {
        try FileManager.default.createDirectory(atPath: "\(root)/\(name)", withIntermediateDirectories: true)
        return try VFSPath(components: "\(root)/\(name)".split(separator: "/").map { FileName(raw: Data($0.utf8)) })
    }

    func folder(_ name: String) throws -> VFSPath { try Self.folder(root, name) }
    func path(_ name: String) -> String { "\(root)/\(name)" }
    func hasFile(_ name: String) -> Bool { FileManager.default.fileExists(atPath: "\(home)/\(name)") }
    var text: String { emulator.view.accessibilityValue() as? String ?? "" }

    func until(_ what: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "\(what). The terminal shows: \(text.debugDescription)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func type(_ text: String) { emulator.terminal.send(txt: text) }

    func prompt() async throws { try await until("The prompt") { isAtPrompt } }

    /// The pane shows the folder, and the shell goes there.
    func follow(to name: String) async throws {
        try await prompt()
        session.follow(to: try folder(name))
        try await until("The command") { text.contains("cd '\(root)") }
        try await prompt()
    }

    /// What a command prints, by way of a file.
    func answer(_ command: String) async throws -> String {
        answers += 1
        let file = "\(home)/answer\(answers)"
        type("{ \(command); } > ~/out; mv ~/out \(file)\r")
        try await until("The answer") { FileManager.default.fileExists(atPath: file) }
        return try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .newlines)
    }
}
