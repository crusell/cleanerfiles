import NIOCore
import VFS

/// One command with the bytes of its argument, for several in one turn.
struct FTPCommand {
    let name: String
    let argument: [UInt8]?
    /// The next one is sent all the same.
    let canBeRefused: Bool

    init(_ name: String, _ argument: [UInt8]? = nil, canBeRefused: Bool = false) {
        self.name = name
        self.argument = argument
        self.canBeRefused = canBeRefused
    }

    var line: CommandLine { get throws { try FTPSession.line(name, argument) } }
}

extension FTPSession {
    /// Sends the commands in one turn, so that no other command comes between them. Stops at the first one that is refused
    /// and may not be. Returns the last reply and the index of its command. `limit` is that of each reply.
    func send(_ commands: [FTPCommand], within limit: Duration? = nil) async throws -> (reply: Reply, index: Int) {
        let lines = try commands.map { ($0, try $0.line) }
        try await takeTurn()
        defer { endTurn() }
        guard let last = try await exchange(lines, within: limit) else { preconditionFailure("no command") }
        return last
    }

    /// The same for a caller that has the turn. nil without a command.
    func exchange(
        _ commands: [(command: FTPCommand, line: CommandLine)], within limit: Duration? = nil
    ) async throws -> (reply: Reply, index: Int)? {
        var last: (reply: Reply, index: Int)?
        for (index, next) in commands.enumerated() {
            let reply = try await exchange(within: limit) { try await connection.send(next.line) }
            last = (reply, index)
            if reply.code >= 400, !next.command.canBeRefused { break }
        }
        return last
    }
}
