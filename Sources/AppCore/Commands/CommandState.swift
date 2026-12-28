/// How a menu item, button or palette row shows a command.
public struct CommandState: Equatable, Sendable {
    /// Why the command is disabled; nil when it is enabled.
    public var disabledReason: String?
    public var isChecked: Bool

    public var isEnabled: Bool { disabledReason == nil }

    public init(disabledReason: String? = nil, isChecked: Bool = false) {
        self.disabledReason = disabledReason
        self.isChecked = isChecked
    }

    public static let enabled = CommandState()

    public static func disabled(_ reason: String) -> CommandState {
        CommandState(disabledReason: reason)
    }
}
