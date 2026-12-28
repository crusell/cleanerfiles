public enum SortKey: Hashable, Sendable {
    case name, modified, created, size, kind
}

public struct SortDescriptor: Hashable, Sendable {
    public var key: SortKey
    public var ascending: Bool

    public init(key: SortKey = .name, ascending: Bool = true) {
        self.key = key
        self.ascending = ascending
    }
}
