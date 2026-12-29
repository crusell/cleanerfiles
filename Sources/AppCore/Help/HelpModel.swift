import Observation

/// What the Help window shows.
@MainActor @Observable
public final class HelpModel {
    /// Read when the Help is first opened, not when the app starts.
    @ObservationIgnored public private(set) lazy var topics = load()
    @ObservationIgnored private let load: @MainActor () -> [HelpTopic]
    /// Stays when a list clears it, which a click below the last row does.
    public var selection: HelpTopic.ID? {
        didSet { if selection == nil { selection = oldValue } }
    }
    public var query = "" {
        didSet {
            let results = results
            if !results.contains(where: { $0.id == selection }), let first = results.first { selection = first.id }
        }
    }

    public init(load: @escaping @MainActor () -> [HelpTopic]) {
        self.load = load
    }

    /// The topics that match the query, all without one.
    public var results: [HelpTopic] { topics.filter { $0.matches(query) } }

    public var topic: HelpTopic? { topics.first { $0.id == selection } }

    /// The first topic without an identifier.
    public func show(_ id: HelpTopic.ID? = nil) {
        query = ""
        selection = id ?? topics.first?.id
    }
}
