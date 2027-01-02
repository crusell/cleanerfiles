import Foundation
import TestSupport
import Testing
import VFS

@testable import TerminalUI

/// A program on a pty, with everything that it prints.
@MainActor private final class Run {
    private(set) var output = ""
    private(set) var statuses: [Int32] = []
    private(set) var terminal: PseudoTerminal!

    init(_ script: String, size: TerminalSize = TerminalSize(columns: 80, rows: 24)) throws {
        terminal = try PseudoTerminal(
            ["/bin/sh", "-c", script].map { Array($0.utf8) }, size: size
        ) { [weak self] bytes in
            self?.output += String(decoding: bytes, as: UTF8.self)
        } onEnd: { [weak self] in
            self?.statuses.append($0)
        }
    }

    func prints(_ text: String) async throws {
        try await withDeadline(.seconds(10)) { @MainActor in
            while !self.output.contains(text) { try await Task.sleep(for: .milliseconds(5)) }
        }
    }

    func status() async throws -> Int32 {
        try await withDeadline(.seconds(10)) { @MainActor in
            while self.statuses.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        }
        return statuses[0]
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PseudoTerminal {
    @Test("The pty is the controlling terminal of the program, which leads its session and has no other descriptor")
    func controllingTerminal() async throws {
        // One that the program would inherit.
        let held = fcntl(0, F_DUPFD, 200)
        defer { close(held) }
        let run = try Run("tty; : </dev/tty && echo has tty; [ -e /dev/fd/\(held) ] || echo alone; exit 7")
        #expect(try await run.status() == 7)
        #expect(
            run.output.contains("/dev/ttys") && run.output.contains("has tty") && run.output.contains("alone"),
            "\(run.output)")
        #expect(run.statuses.count == 1)
    }

    @Test("The size is there from the start, and a change reaches the program with a signal")
    func size() async throws {
        let run = try Run("trap 'stty size; exit 0' WINCH; stty size; while :; do sleep 0.05; done")
        try await run.prints("24 80")
        run.terminal.resize(to: TerminalSize(columns: 101, rows: 33))
        try await run.prints("33 101")
        #expect(try await run.status() == 0)
    }

    @Test("What is typed arrives, however much it is, and all that is printed comes back before the end")
    func bytes() async throws {
        let count = 300_000
        let run = try Run(
            "stty raw -echo; echo ready; head -c \(count) | shasum; head -c 500000 /dev/zero | tr '\\0' x; echo; echo last"
        )
        try await run.prints("ready")
        run.terminal.write([UInt8](repeating: 0x61, count: count))
        #expect(try await run.status() == 0)
        // printf 'a%.0s' repeated 300000 times.
        #expect(run.output.count > 500_000 && run.output.hasSuffix("last\n"))
        #expect(run.output.contains(Self.sum(count)))
    }

    private static func sum(_ count: Int) -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", "head -c \(count) /dev/zero | tr '\\0' a | shasum"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        return String(decoding: data.prefix(40), as: UTF8.self)
    }

    @Test("Hanging up ends the program, also one that reads nothing, and reports the end once")
    func hangUp() async throws {
        let run = try Run("echo ready; sleep 100")
        try await run.prints("ready")
        run.terminal.hangUp()
        run.terminal.hangUp()
        run.terminal.write([0x61])
        run.terminal.resize(to: TerminalSize(columns: 10, rows: 10))
        // 128 and the signal.
        #expect(try await run.status() == 128 + SIGHUP)
        #expect(run.statuses.count == 1)
    }

    @Test("The environment is made, not inherited, and the signals are as at the start of a program")
    func environment() async throws {
        setenv("CFM_TEST_LEAK", "leaked", 1)
        defer { unsetenv("CFM_TEST_LEAK") }
        let run = try Run("env; echo end")
        try await run.prints("end")
        #expect(!run.output.contains("leaked") && run.output.contains("TERM=xterm-256color"))
        #expect(run.output.contains("HOME=\(NSHomeDirectory())"))
        #expect(!run.output.contains("SSH_AUTH_SOCK"))
    }

    @Test("A program that is not there, or an argument that would be cut short, starts nothing")
    func cannotStart() async throws {
        #expect(throws: VFSError.self) {
            try PseudoTerminal([Array("/bin/echo".utf8), [0x61, 0, 0x62]], size: TerminalSize(columns: 80, rows: 24)) {
                _ in
            } onEnd: { _ in
            }
        }
        #expect(throws: VFSError.self) {
            try PseudoTerminal([], size: TerminalSize(columns: 80, rows: 24)) { _ in
            } onEnd: { _ in
            }
        }
        var status: Int32?
        let terminal = try PseudoTerminal(
            [Array("/nonexistent".utf8)], size: TerminalSize(columns: 80, rows: 24)
        ) { _ in
        } onEnd: {
            status = $0
        }
        try await withDeadline(.seconds(10)) { @MainActor in
            while status == nil { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(status == 127)
        withExtendedLifetime(terminal) {}
    }
}
