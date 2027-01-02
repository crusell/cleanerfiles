import AppKit
import TestSupport
import Testing

@testable import SwiftTerm
@testable import TerminalUI

/// What a server may do in the terminal (security.md section 15).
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

        let emulator = TerminalEmulator()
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
        let emulator = TerminalEmulator()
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
        let emulator = TerminalEmulator()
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
}
