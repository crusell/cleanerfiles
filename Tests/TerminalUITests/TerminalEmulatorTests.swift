import AppCore
import AppKit
import SwiftTerm
import TestSupport
import Testing

@testable import TerminalUI

/// With a pasteboard of its own: no test touches that of the user.
@MainActor func makeEmulator(
    _ settings: SettingsModel = SettingsModel(), pasteboard: NSPasteboard = .withUniqueName(),
    confirmPaste: @escaping TerminalEmulator.ConfirmPaste = { _, _, _ in }
) -> TerminalEmulator {
    TerminalEmulator(settings: settings, pasteboard: pasteboard, confirmPaste: confirmPaste)
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_TerminalEmulator {
    private func until(_ what: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, what)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func text(_ emulator: TerminalEmulator) -> String { emulator.view.accessibilityValue() as? String ?? "" }

    private func sh(_ script: String) -> [[UInt8]] { ["/bin/sh", "-c", script].map { Array($0.utf8) } }

    @Test("It shows what a program prints, gives it what is typed, and keeps the text after the end")
    func program() async throws {
        let emulator = makeEmulator()
        var status: Int32?
        try emulator.run(sh("echo ready; read line; echo \"got $line\"; exit 3")) { status = $0 }
        try await until("The first line") { text(emulator).contains("ready") }
        emulator.terminal.send(txt: "hello\r")
        try await until("The end") { status != nil }
        #expect(status == 3)
        try await until("The answer") { text(emulator).contains("got hello") }
        emulator.terminal.send(txt: "more")
        #expect(text(emulator).contains("ready"))
    }

    @Test("The program follows the size of the view")
    func size() async throws {
        let emulator = makeEmulator()
        try emulator.run(sh("trap 'stty size' WINCH; echo ready; while :; do sleep 0.05; done")) { _ in }
        defer { emulator.end() }
        try await until("The start") { text(emulator).contains("ready") }
        emulator.view.setFrameSize(NSSize(width: 300, height: 200))
        try await until("A smaller size") { emulator.size.columns < 80 }
        let size = emulator.size
        try await until("The new size") { text(emulator).contains("\(size.rows) \(size.columns)") }
    }

    @Test("The program starts with the size that the view has, and a locale with UTF-8")
    func start() async throws {
        let emulator = makeEmulator()
        let (columns, rows) = (emulator.size.columns, emulator.size.rows)
        #expect(emulator.terminal.terminalContentSnapshot(region: .viewport)?.dimensions.cols == columns)
        try emulator.run(sh("stty size; echo \"<$LANG>\"; locale charmap")) { _ in }
        try await until("The locale") { text(emulator).contains("UTF-8\n") }
        #expect(text(emulator).contains("\(rows) \(columns)"))
    }

    @Test("Option types the characters of the keyboard, and stays Meta for the arrows")
    func option() {
        let terminal = makeEmulator().terminal
        #expect(!terminal.optionAsMetaKey && terminal.optionAsMetaKeyForFunctionalKeys)
    }

    @Test("Clearing the scrollback keeps the screen")
    func clear() async throws {
        let emulator = makeEmulator()
        emulator.terminal.feed(text: (0..<500).map { "line \($0)\r\n" }.joined())
        try await until("The lines") { text(emulator).contains("line 499") }
        #expect(text(emulator).contains("line 1\n"))
        emulator.clearScrollback()
        #expect(!text(emulator).contains("line 1\n") && text(emulator).contains("line 499"))
    }

    @Test("Output from another thread, with every sequence that calls back, reaches the main actor")
    func background() async throws {
        let emulator = makeEmulator()
        try #require(emulator.kittyClipboardCapabilities(source: emulator.terminal).isEmpty)
        let view = emulator.terminal
        await Task.detached {
            #expect(pthread_main_np() == 0)
            // Title, folder, bell-less progress, status reports that are answered, a resize, notification, iTerm content.
            for sequence in [
                "\u{1B}]0;title\u{7}", "\u{1B}]7;file:///tmp\u{7}", "\u{1B}]9;4;1;50\u{7}", "\u{1B}[6n", "\u{1B}[c",
                "\u{1B}[8;30;100t", "\u{1B}]777;notify;a;b\u{7}", "\u{1B}]1337;x=y\u{7}", "\u{1B}]52;c;?\u{7}",
            ] { view.feed(text: sequence) }
            view.feed(text: "done\r\n")
        }.value
        try await until("The text") { text(emulator).contains("done") }
    }

    @Test("A server neither reads nor writes the clipboard")
    func clipboard() async throws {
        let emulator = makeEmulator()
        // First, so that no sequence below could get to the pasteboard of the user.
        try #require(emulator.kittyClipboardCapabilities(source: emulator.terminal).isEmpty)
        #expect(emulator.clipboardRead(source: emulator.terminal) == nil)
        // The program reads all answers, up to the one about the cursor.
        try emulator.run(
            sh(
                #"stty raw -echo; printf '\033]52;c;?\007\033]5522;type=read;Lg==\033\\\033[6n'; answer=; "#
                    + #"while :; do c=$(dd bs=1 count=1 2>/dev/null); answer="$answer$c"; [ "$c" = R ] && break; done; "#
                    + #"stty sane; printf '<%s>' "$answer" | tr '\033' '^'"#)
        ) { _ in }
        try await until("The answer") { text(emulator).contains(">") }
        // To the Kitty protocol it says that there is no such thing, to the other one nothing.
        #expect(text(emulator).contains("<^]5522;type=read:status=ENOSYS^\\^[1;1R>"))
    }

    @Test("Assistive apps get a text area with the text")
    func accessibility() async throws {
        let emulator = makeEmulator()
        emulator.terminal.feed(text: "hello")
        try await until("The text") { text(emulator).hasPrefix("hello") }
        #expect(emulator.view.isAccessibilityElement() && emulator.view.accessibilityRole() == .textArea)
        #expect(emulator.view.accessibilityString(for: NSRange(location: 1, length: 3)) == "ell")
        #expect(emulator.view.accessibilityNumberOfCharacters() >= 5)
    }
}
