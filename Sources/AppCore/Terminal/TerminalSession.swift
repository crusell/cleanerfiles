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
    /// that reports its prompts (shell integration) makes the first known. Called with true again at the same prompt when
    /// the shell can take a line there that `enter` refused.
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
    /// Where the pane went in that time, or while the shell could not take the name.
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
        next = nil
        guard let path = Self.shellPath(of: folder) else { return }
        isMoving = screen.enter(Array("cd ".utf8) + Self.quoted(path, special: #"'\!"#))
        // The screen tells of this prompt again when the shell can take it.
        if !isMoving { next = folder }
    }
}
