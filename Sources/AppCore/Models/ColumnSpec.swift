/// One column of the list view (design-spec.md section 9.1).
public struct ColumnSpec: Hashable, Codable, Sendable {
    public enum Field: Hashable, Codable, Sendable {
        case name, modified, size, kind, created, permissions, owner, tags
        /// The folder of a result of a search. Never stored in a tab's columns.
        case path
        /// A key of `Entry.backendSpecific`.
        case backendSpecific(String)
    }

    public var field: Field
    /// `nil` for the view's default width.
    public var width: Double?

    public init(_ field: Field, width: Double? = nil) {
        self.field = field
        self.width = width
    }

    public static let defaults: [ColumnSpec] = [.init(.name), .init(.modified), .init(.size), .init(.kind)]
}
