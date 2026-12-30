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
        let lines = try commands.map { try $0.line }
        try await takeTurn()
        defer { endTurn() }
        for index in lines.indices {
            let reply = try await exchange(within: limit) { try await connection.send(lines[index]) }
            if index == lines.count - 1 || reply.code >= 400 && !commands[index].canBeRefused { return (reply, index) }
        }
        preconditionFailure("no command")
    }
}
