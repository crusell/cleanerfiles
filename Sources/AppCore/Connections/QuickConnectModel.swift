import Observation
import VFS

/// The Connect to Server sheet (ui.md section 7): what is typed, and what Return opens.
@MainActor @Observable
public final class QuickConnectModel: Identifiable {
    public struct Choice: Equatable, Sendable {
        public let connection: ConnectionSpec
        public let isSaved: Bool
        /// Store it in Connections after it has first connected. Always false for a saved one.
        public let saves: Bool
    }

    /// A password in a URL is gone as soon as it is set.
    public var text: String {
        get { typed }
        set {
            typed = QuickConnect.withoutPassword(newValue, typedUpTo: &userWithoutPassword)
            input = QuickConnect(typed)
        }
    }

    public private(set) var input = QuickConnect.empty

    /// All saved connections for an empty text, those that match for a search, none for a URL.
    public var matches: [ConnectionSpec] {
        switch input {
        case .empty: saved()
        case .search(let filter): saved().filter { $0.matches(filter: filter) }
        case .connection, .invalidURL, .unsupportedScheme: []
        }
    }

    /// Of `matches`; falls back to the first one when the chosen one is not among them.
    public var selection: ConnectionID? {
        get { selected?.id }
        set { chosen = newValue }
    }

    /// The Save to Connections check box. Off at first.
    public var saves = false

    /// What Return opens; nil when there is nothing.
    public var choice: Choice? {
        if case .connection(var connection) = input {
            connection.maxTransferSessions = settings.transferSessions
            return Choice(connection: connection, isSaved: false, saves: saves)
        }
        return selected.map { Choice(connection: $0, isSaved: true, saves: false) }
    }

    private var selected: ConnectionSpec? {
        let matches = matches
        return matches.first { $0.id == chosen } ?? matches.first
    }

    private var typed = ""
    @ObservationIgnored private var userWithoutPassword: String?
    private var chosen: ConnectionID?
    @ObservationIgnored private let saved: @MainActor () -> [ConnectionSpec]

    @ObservationIgnored private let settings: SettingsModel

    public init(settings: SettingsModel = SettingsModel(), saved: @escaping @MainActor () -> [ConnectionSpec]) {
        self.settings = settings
        self.saved = saved
    }
}
