/// What a tab searches for, and how (local-files.md section 8). It ends with every navigation.
public struct TabSearch: Equatable, Sendable {
    public enum Subject: Equatable, Sendable {
        case name(String)
        case tag(String)
    }
    /// Always `subfolders` for a tag.
    public enum Scope: Sendable { case subfolders, thisFolder }

    public let subject: Subject
    public internal(set) var scope: Scope
    public internal(set) var note: SearchNote?
    /// The folder as it was before results took its place, with its selection. nil while its own rows show.
    var folder: HistoryEntry?
    /// Of the Path column; nil for the default. Kept from one search to the next.
    var pathWidth: Double?

    init(_ subject: Subject, scope: Scope) {
        self.subject = subject
        self.scope = scope
    }

    /// Whether the rows are results and not those of the folder.
    public var showsResults: Bool { scope == .subfolders }

    /// The text of a search by name; nil for a tag.
    public var text: String? {
        if case .name(let text) = subject { text } else { nil }
    }
}
