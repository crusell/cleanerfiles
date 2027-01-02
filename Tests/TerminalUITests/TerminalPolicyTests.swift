import AppCore
import AppKit
import TestSupport
import Testing

@testable import SwiftTerm
@testable import TerminalUI

/// What a server and a paste may do in the terminal (security.md section 15). Every pasteboard is the test's own.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_TerminalPolicy {
    private func until(_ what: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, what)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func text(_ emulator: TerminalEmulator) -> String { emulator.view.accessibilityValue() as? String ?? "" }

    // MARK: - Images

    /// One pixel.
    nonisolated private static let png =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="

    nonisolated private static let images = [
        "\u{1B}]1337;File=inline=1;width=4;height=2:\(png)\u{7}",
        "\u{1B}_Ga=T,f=100;\(png)\u{1B}\\",
        "\u{1B}Pq#0;2;100;0;0#0!40~-!40~\u{1B}\\",
    ]

    /// On the screen or in the memory of the terminal.
    private func hasImage(_ view: TerminalView) -> Bool {
        view.withTerminal { terminal in
            let kitty = terminal.kittyGraphicsState
            return [kitty.primary, kitty.alternate].contains { !$0.imagesById.isEmpty || !$0.placementsByKey.isEmpty }
                || kitty.pending != nil
                || (0..<terminal.buffer.lines.count).contains { terminal.buffer.lines[$0].images?.isEmpty == false }
        }
    }

    @Test("An image in the output is neither shown nor kept", arguments: images)
    func noImages(_ sequence: String) async throws {
        // The sequence is right: SwiftTerm as it comes takes it.
        let other = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        other.feed(text: sequence)
        try await until("The image") { hasImage(other) }

        let emulator = makeEmulator()
        emulator.view.setFrameSize(NSSize(width: 800, height: 400))
        emulator.terminal.feed(text: sequence + "done")
        try await until("The text") { text(emulator).contains("done") }
        #expect(!hasImage(emulator.terminal))
        #expect(text(emulator).hasPrefix("done"))
    }

    @Test("An image in parts is not kept either, nor one in a file on the Mac, which stays", arguments: ["f", "t"])
    func noImageFiles(_ medium: String) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "tty-graphics-protocol-\(UUID().uuidString)")
        try #require(Data(base64Encoded: Self.png)).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let emulator = makeEmulator()
        emulator.view.setFrameSize(NSSize(width: 800, height: 400))
        let path = Data(file.path.utf8).base64EncodedString()
        emulator.terminal.feed(text: "\u{1B}_Ga=T,f=100,t=\(medium);\(path)\u{1B}\\")
        emulator.terminal.feed(text: "\u{1B}_Ga=T,f=100,m=1;\(Self.png.prefix(40))\u{1B}\\done")
        try await until("The text") { text(emulator).contains("done") }
        #expect(!hasImage(emulator.terminal))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("A program that asks hears of no images")
    func noImageSupport() async throws {
        let emulator = makeEmulator()
        // A Kitty query, the device attributes, where 4 is for sixels, and the cursor as the last answer.
        let script =
            #"stty raw -echo; printf '\033_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\033\\\033[c\033[6n'; answer=; "#
            + #"while :; do c=$(dd bs=1 count=1 2>/dev/null); answer="$answer$c"; [ "$c" = R ] && break; done; "#
            + #"stty sane; printf '<%s>' "$answer" | tr '\033' '^'"#
        try emulator.run(["/bin/sh", "-c", script].map { Array($0.utf8) }) { _ in }
        try await until("The answers") { text(emulator).contains(">") }
        let answers = text(emulator)
        #expect(answers.contains("<^[?") && !answers.contains("_G"))
        let attributes = try #require(answers.split(separator: "c").first).split(separator: ";")
        #expect(!attributes.contains("4"))
    }

    // MARK: - The clipboard

    /// An emulator on a pasteboard with "secret", in a window that never shows.
    @MainActor private final class Fixture {
        let settings = SettingsModel()
        let pasteboard = NSPasteboard.withUniqueName()
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 800, height: 400), styleMask: .titled,
            backing: .buffered, defer: false)
        private(set) var questions: [(text: String, paste: @MainActor () -> Void)] = []
        private(set) var emulator: TerminalEmulator!

        init() {
            emulator = makeEmulator(settings, pasteboard: pasteboard) { [unowned self] text, _, paste in
                questions.append((text, paste))
            }
            copy("secret")
            // So that SwiftTerm itself could not get to one of the user either.
            emulator.terminal.selectionPasteboard = pasteboard
            emulator.terminal.primarySelectionPasteboard = pasteboard
            emulator.terminal.findPasteboard = pasteboard
            window.isReleasedWhenClosed = false
            window.contentView = emulator.view
        }

        func close() {
            emulator.end()
            window.close()
            pasteboard.releaseGlobally()
        }

        var clipboard: String? { pasteboard.string(forType: .string) }
        /// What the screen shows, without the ends of its lines.
        var text: String { (emulator.view.accessibilityValue() as? String ?? "").replacing("\n", with: "") }

        func copy(_ text: String) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }

        func paste(_ text: String) {
            copy(text)
            emulator.terminal.paste(self)
        }

        func show(_ output: String) { emulator.show(Array(output.utf8)[...]) }

        /// A program that shows every byte it gets.
        func start() throws {
            let script = "stty raw -echo; echo ready; LC_ALL=C exec cat -v"
            try emulator.run(["/bin/sh", "-c", script].map { Array($0.utf8) }) { _ in }
        }
    }

    /// Until the emulator has heard of a setting.
    private func turns() async { for _ in 0..<10 { await Task.yield() } }

    private func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    private func kitty(_ command: String) -> String { "\u{1B}]5522;\(command)\u{1B}\\" }

    private func write52(_ text: String) -> String { "\u{1B}]52;c;\(base64(text))\u{7}" }

    private func write5522(_ text: String, type: String = "text/plain") -> String {
        kitty("type=write") + kitty("type=wdata:mime=\(base64(type));\(base64(text))") + kitty("type=wdata")
    }

    /// Asks for the clipboard in both ways, and for the cursor as the last answer.
    private var reads: String {
        "\u{1B}]52;c;?\u{7}" + kitty("type=read;\(base64("."))") + kitty("type=read;\(base64("text/plain"))")
            + "\u{1B}[6n"
    }

    @Test("By default the clipboard sequences change nothing and get nothing")
    func clipboardRefused() async throws {
        let test = Fixture()
        defer { test.close() }
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.show(write52("bad") + write5522("bad") + reads)
        try await until("The last answer") { test.text.contains("R") }
        #expect(test.clipboard == "secret")
        #expect(test.text.contains("type=read:status=ENOSYS") && test.text.contains("type=write:status=ENOSYS"))
        #expect(!test.text.contains(base64("secret")) && !test.text.contains("]52;"))
    }

    @Test("With the setting they write text and still get nothing, until it is off again", arguments: [false, true])
    func clipboardWritten(byKitty: Bool) async throws {
        let test = Fixture()
        defer { test.close() }
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.settings.serversWriteClipboard = true
        await turns()
        test.show(byKitty ? write5522("new") : write52("new"))
        try await until("The text") { test.clipboard == "new" }
        if byKitty { try await until("The answer") { test.text.contains("type=write:status=DONE") } }
        test.show(reads)
        try await until("The last answer") { test.text.contains("R") }
        #expect(test.text.contains("type=read:status=ENOSYS"))
        #expect(!test.text.contains(base64("new")) && !test.text.contains("]52;") && test.clipboard == "new")

        test.settings.serversWriteClipboard = false
        await turns()
        test.show(write52("bad") + write5522("bad"))
        try await until("The refusal") { test.text.contains("type=write:status=ENOSYS") }
        #expect(test.clipboard == "new")
    }

    @Test("Only text gets on the clipboard")
    func clipboardTextOnly() async throws {
        let test = Fixture()
        defer { test.close() }
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.settings.serversWriteClipboard = true
        await turns()
        test.show("\u{1B}]52;c;/w==\u{7}" + write5522("<b>bad</b>", type: "text/html"))
        try await until("The answer") { test.text.contains("type=write:status=") }
        #expect(test.clipboard == "secret" && !test.text.contains("DONE"))
    }

    @Test("Copy puts the selection on the clipboard")
    func copy() async throws {
        let test = Fixture()
        defer { test.close() }
        test.show("hello")
        try await until("The text") { test.text.hasPrefix("hello") }
        test.emulator.terminal.selectAll(nil)
        test.emulator.terminal.copy(self)
        #expect(test.clipboard?.hasPrefix("hello") == true)
    }

    // MARK: - Pasting

    @Test("Text with the end of a line is pasted only after a question", arguments: ["ls\n", "a\rb", "a\r\nb"])
    func pasteAsks(_ lines: String) async throws {
        let test = Fixture()
        defer { test.close() }
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.paste("one")
        try await until("One line") { test.text.contains("one") }
        #expect(test.questions.isEmpty)
        test.paste(lines)
        #expect(test.questions.map(\.text) == [lines])
        test.show("\u{1B}[6n")
        try await until("The answer") { test.text.contains("R") }
        #expect(!test.text.contains("^M"))
        test.questions[0].paste()
        try await until("The lines") { test.text.contains("^M") }
    }

    @Test("The setting turns the question off")
    func pasteWithoutQuestion() async throws {
        let test = Fixture()
        defer { test.close() }
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.settings.confirmsTerminalPaste = false
        test.paste("a\nb")
        try await until("The lines") { test.text.contains("a^Mb") }
        #expect(test.questions.isEmpty)
    }

    @Test("A paste cannot end the brackets around it, and after the end of the program there is none")
    func pasteIsClean() async throws {
        let test = Fixture()
        defer { test.close() }
        test.paste("a\nb")
        #expect(test.questions.isEmpty, "Nothing runs")
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.show("\u{1B}[?2004h")
        test.paste("x\u{1B}[201~y")
        try await until("The text") { test.text.contains("^[[201~") }
        #expect(test.text.components(separatedBy: "^[[201~").count == 2)
    }

    // MARK: - Find

    @Test("Find searches the scrollback, and its end gives the keyboard back")
    func find() async throws {
        let test = Fixture()
        defer { test.close() }
        test.show("needle\r\n" + (0..<500).map { "line \($0)\r\n" }.joined())
        try await until("The lines") { test.text.contains("line 499") }
        test.window.makeFirstResponder(test.emulator.view)
        test.emulator.find()
        let editor = try #require(test.window.firstResponder as? NSTextView)
        #expect(editor.isDescendant(of: test.emulator.view))
        editor.selectAll(nil)
        editor.insertText("needle", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await until("The match") { test.emulator.terminal.getSelection() == "needle" }
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(test.window.firstResponder === test.emulator.view)
    }

    // MARK: - Shell integration

    @Test("The reports of a shell are read, whatever the pieces they come in")
    func marks() {
        let output = Array(
            ("text \u{1B}[31m\u{1B}]0;133;A\u{7}\u{1B}]133;A\u{7}$ \u{1B}]133;B\u{7}ls\r\n\u{1B}]133;C;cmd=ls\u{1B}\\"
                + "\u{1B}]133;D;0\u{1B}\\\u{1B}]133;A;k=s\u{7}\u{1B}]133;A;k=i;aid=1\u{1B}\\\u{1B}]133\u{7}"
                // fish reports the whole command.
                + "\u{1B}]133;C;cmdline_url=\(String(repeating: "x", count: 5_000))\u{7}").utf8)
        for size in [1, 2, 7, output.count] {
            var reader = PromptReader()
            var marks: [PromptReader.Mark] = []
            for start in stride(from: 0, to: output.count, by: size) {
                marks += reader.read(output[start..<min(start + size, output.count)])
            }
            #expect(marks == [.prompt, .commandStart, .commandEnd, .prompt, .commandStart], "\(size)")
        }
    }

    /// The beginning of a prompt, and the start and the end of a command.
    private static let (prompt, start, end) = ("\u{1B}]133;A\u{7}$ ", "\u{1B}]133;C\u{7}", "\u{1B}]133;D\u{7}")

    @Test("The shell is at its prompt until something is typed, and again after the command")
    func prompt() {
        let test = Fixture()
        defer { test.close() }
        var told: [Bool] = []
        func newly() -> [Bool] {
            defer { told = [] }
            return told
        }
        test.emulator.onPrompt = { told.append($0) }
        func type(_ text: String) { test.emulator.terminal.send(txt: text) }
        test.show("$ ")
        #expect(newly() == [])
        // What the terminal itself answers is not typed.
        test.show(Self.prompt + "\u{1B}[6n\u{1B}[c")
        #expect(newly() == [true])
        type("l")
        test.show(Self.prompt)
        #expect(newly() == [false], "Drawn again")
        type("s\r")
        test.show(Self.start + Self.end + Self.prompt)
        #expect(newly() == [false, true])

        // Typed for the next prompt while the command runs, and for the command itself.
        type("x\r")
        test.show(Self.start)
        type("git")
        test.show(Self.end + Self.prompt)
        #expect(newly() == [false, false])
        type("\u{3}")
        test.show(Self.prompt)
        #expect(newly() == [false, true])
        type("less\r")
        test.show(Self.start + "\u{1B}[?1049h")
        type("q")
        test.show("\u{1B}[?1049l" + Self.end + Self.prompt)
        #expect(newly() == [false, true])

        #expect(test.emulator.enter(Array("cd 'a'".utf8)) && !test.emulator.enter(Array("cd 'b'".utf8)))
        test.show(Self.start + Self.end + Self.prompt)
        #expect(newly() == [false, true])
    }

    @Test("A prompt that is drawn again under a half-typed line is no new one")
    func promptDrawnAgain() {
        let test = Fixture()
        defer { test.close() }
        var isAtPrompt = false
        test.emulator.onPrompt = { isAtPrompt = $0 }
        func type(_ text: String) { test.emulator.terminal.send(txt: text) }
        func comesBack(after key: String) -> Bool {
            type(key)
            test.show(Self.prompt)
            return isAtPrompt
        }
        // A shell that reports nothing but its prompts: Return is all there is to go by.
        #expect(comesBack(after: "\u{4}") && test.emulator.enter(Array("cd 'a'".utf8)) && comesBack(after: ""))
        type("gi")
        #expect(!comesBack(after: "\u{4}"), "^D lists what the line could become")
        #expect(comesBack(after: "\r"))
        type("gi")
        #expect(comesBack(after: "\u{3}"))

        // One that reports its commands.
        type("ls\r")
        test.show(Self.start + Self.end + Self.prompt)
        #expect(isAtPrompt)
        type("for x in a")
        #expect(!comesBack(after: "\r"), "The command goes on")
        type("end\r")
        test.show(Self.start + Self.end + Self.prompt)
        #expect(isAtPrompt)
        #expect(comesBack(after: "\r"), "An empty line is no command")

        // What is typed for a program that runs is no command either.
        type("sudo ls\r")
        test.show(Self.start)
        type("password\r")
        test.show(Self.end + Self.prompt)
        #expect(isAtPrompt)

        // A comment runs nothing. The next Return tells.
        #expect(!comesBack(after: "# note\r"))
        #expect(comesBack(after: "\r"))

        // It can also have been a shell inside this one that reported its commands.
        #expect(comesBack(after: "ls\r"))

        // ^O runs the line and puts the next one of the history at the prompt.
        type("ls\u{F}")
        test.show(Self.start + Self.end + Self.prompt)
        #expect(!isAtPrompt)
        type("\r")
        test.show(Self.start + Self.end + Self.prompt)
        #expect(isAtPrompt)

        // A line and a half, typed while a command runs.
        type("sleep 5\r")
        test.show(Self.start)
        type("pwd\rgi")
        test.show(Self.end + Self.prompt)
        #expect(!isAtPrompt)
        test.show(Self.start + Self.end + Self.prompt)
        #expect(!isAtPrompt)

        // Typed between Return and the report that the command runs.
        type("ls\rgi")
        test.show(Self.start + Self.end + Self.prompt)
        #expect(!isAtPrompt)
        #expect(comesBack(after: "\u{3}"))
    }

    @Test("^C and ^D are known in the keyboard protocol of Kitty too")
    func kittyKeys() {
        let test = Fixture()
        defer { test.close() }
        var isAtPrompt = false
        test.emulator.onPrompt = { isAtPrompt = $0 }
        func comesBack(after keys: String...) -> Bool {
            for key in keys { test.emulator.terminal.send(txt: key) }
            test.show(Self.prompt)
            return isAtPrompt
        }
        #expect(comesBack(after: "gi", "\u{1B}[99;5u"))
        #expect(comesBack(after: "\u{1B}[100;5u"))
        #expect(!comesBack(after: "gi", "\u{1B}[100;5u"))
        // With caps lock, and on a Cyrillic keyboard.
        #expect(comesBack(after: "\u{1B}[99;69u"))
        #expect(comesBack(after: "gi", "\u{1B}[1089::99;5u"))
        // Option and c, and Control and another key.
        #expect(!comesBack(after: "\u{1B}[99;3u"))
        #expect(comesBack(after: "\u{3}"))
        #expect(!comesBack(after: "\u{1B}[97;5u"))
        // Return with caps lock, and Enter of the keypad.
        for key in ["\u{1B}[13;65u", "\u{1B}[57414u"] {
            #expect(comesBack(after: "ls", key), "\(key.debugDescription)")
        }
    }

    @Test("A pasted control character ends no line")
    func pasteIsText() async throws {
        let test = Fixture()
        defer { test.close() }
        var isAtPrompt = false
        test.emulator.onPrompt = { isAtPrompt = $0 }
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.paste("rm -r old\u{3}")
        test.show(Self.prompt)
        #expect(!isAtPrompt)
    }

    @Test("A prompt is told of again when the shell takes a paste only after it")
    func pasteAfterPrompt() {
        let test = Fixture()
        defer { test.close() }
        var told: [Bool] = []
        test.emulator.onPrompt = { told.append($0) }
        // zsh turns the mode on when it has drawn its prompt.
        test.show(Self.prompt)
        test.show("\u{1B}[?2004h")
        #expect(told == [true, true] && test.emulator.enter(Array("cd 'Å'".utf8)))
        test.show("\u{1B}[?2004l" + Self.start + Self.end + Self.prompt + "\u{1B}[?2004h")
        test.show("more")
        #expect(told == [true, true, false, true])
        test.emulator.terminal.send(txt: "l")
        test.show("\u{1B}[?2004l")
        test.show("\u{1B}[?2004h")
        #expect(told == [true, true, false, true, false])
    }

    @Test("A line is entered as a paste, or only if it is ASCII where the shell knows no paste")
    func enter() async throws {
        let test = Fixture()
        defer { test.close() }
        try test.start()
        try await until("The program") { test.text.contains("ready") }
        test.show(Self.prompt)
        #expect(!test.emulator.enter(Array("cd 'Å'".utf8)))
        #expect(test.emulator.enter(Array("cd 'a'".utf8)))
        try await until("The line") { test.text.contains("$ cd 'a'^M") }
        test.show("\u{1B}[?2004h" + Self.prompt)
        #expect(test.emulator.enter(Array("cd 'Å'".utf8)))
        try await until("The paste") { test.text.contains("$ ^[[200~cd 'M-CM-^E'^[[201~^M") }
    }
}
