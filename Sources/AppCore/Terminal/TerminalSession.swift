import Foundation
import Observation
import VFS

/// The emulator of one session with its process. `TerminalUI` has the real one.
@MainActor public protocol TerminalScreen: AnyObject {
    /// Starts the program on a pty. `onEnd` gets its exit status once, also after `end`.
    func run(_ arguments: [[UInt8]], onEnd: @escaping @MainActor (Int32) -> Void) throws(VFSError)
    /// Hangs up. What the screen shows stays, and nothing can be typed any more.
    func end()
    /// Called with true when the shell shows an empty prompt, and with false whenever something is typed. Only a shell
    /// that reports its prompts (shell integration) makes the first known.
    var onPrompt: (@MainActor (Bool) -> Void)? { get set }
    /// Types a line and Return at an empty prompt. Returns false, and types nothing, if the shell could take a byte of it
    /// for a command of its line editor.
    func enter(_ line: [UInt8]) -> Bool
}

/// One shell on a server, in the terminal panel of one window.
@MainActor @Observable public final class TerminalSession: Identifiable {
    public enum State: Equatable, Sendable {
        /// Or its connection is still connecting.
        case opening
        case running
        case ended(Ending)
    }

    public enum Ending: Equatable, Sendable {
        /// The shell ended, whatever its status.
        case exited
        case connectionLost
        /// `ssh` got no session, or lost it.
        case failed
    }

    public let connection: ConnectionID
    /// The user and the server.
    public let name: String
    /// Where the shell started.
    public let folder: VFSPath
    public let screen: any TerminalScreen
    public internal(set) var state = State.opening
    /// Its shell reports its prompts, so the session can follow the pane.
    public private(set) var hasShellIntegration = false
    /// Goes to each folder of the server that the active pane shows.
    public var followsPane = false
    let window: WindowID

    private var isAtPrompt = false
    /// From the `cd` of `follow` to the next prompt.
    private var isMoving = false
    /// Where the pane went in that time.
    private var next: VFSPath?

    init(connection: ConnectionSpec, folder: VFSPath, window: WindowID, screen: any TerminalScreen) {
        self.connection = connection.id
        name = (connection.user.map { "\($0)@" } ?? "") + connection.host
        self.folder = folder
        self.window = window
        self.screen = screen
        screen.onPrompt = { [weak self] in self?.promptChanged(to: $0) }
    }

    /// The pane shows this folder. Does nothing while a command of the user runs or is being typed.
    func follow(to folder: VFSPath) {
        guard followsPane, state == .running else { return }
        if isAtPrompt { move(to: folder) } else if isMoving { next = folder }
    }

    private func promptChanged(to isAtPrompt: Bool) {
        let folder = next
        // What the user types ends it too.
        (self.isAtPrompt, isMoving, next) = (isAtPrompt, false, nil)
        guard isAtPrompt else { return }
        hasShellIntegration = true
        if let folder { follow(to: folder) }
    }

    private func move(to folder: VFSPath) {
        guard let path = Self.shellPath(of: folder) else { return }
        isMoving = screen.enter(Array("cd ".utf8) + Self.quoted(path, special: #"'\!"#))
    }

    /// What the server runs in place of the login shell: the same shell, in the folder. If it cannot go there, the shell
    /// says so and starts where a login does. nil for a folder with a control character in its name, which is not handed
    /// to a shell (security.md section 4.2), and for one on Windows, whose shell has no `exec`.
    ///
    /// `sh` is asked for because the login shell can be one that reads `cd` and `$SHELL` in another way.
    static func command(in folder: VFSPath) -> [UInt8]? {
        guard let path = shellPath(of: folder) else { return nil }
        let script = Array("cd ".utf8) + quoted(path, special: "'") + Array(#"; exec "${SHELL:-sh}" -l"#.utf8)
        // `\` is special between the quotes of fish, and `!` between those of tcsh.
        return Array("exec sh -c ".utf8) + quoted(script, special: #"'\!"#)
    }

    private static func shellPath(of folder: VFSPath) -> [UInt8]? {
        let path = folder.components.flatMap { [UInt8(ascii: "/")] + $0.raw }
        guard !path.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }
        // Windows, where the first folder is a drive.
        if let drive = folder.components.first?.raw, drive.count == 2, drive.last == UInt8(ascii: ":") { return nil }
        return path.isEmpty ? [UInt8(ascii: "/")] : path
    }

    /// Between single quotes, and each special byte outside them with a backslash.
    private static func quoted(_ bytes: [UInt8], special: String) -> [UInt8] {
        let special = Array(special.utf8)
        let quote = UInt8(ascii: "'")
        return [quote]
            + bytes.flatMap { special.contains($0) ? [quote, UInt8(ascii: #"\"#), $0, quote] : [$0] } + [quote]
    }
}
