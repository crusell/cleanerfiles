/// The commands that the user has run from the palette of any window, newest first. Not stored.
@MainActor public final class RecentCommands {
    private(set) var commands: [Command] = []

    func add(_ command: Command) {
        commands = Array(([command] + commands.filter { $0 != command }).prefix(PaletteModel.groupLimit))
    }
}
