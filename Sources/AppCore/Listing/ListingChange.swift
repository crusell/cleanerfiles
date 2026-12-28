import Foundation

/// What a view has to do to show a listing's rows as they are now (ui.md section 2.6).
public enum ListingChange: Equatable, Sendable {
    case reset
    /// Indexes in the new order.
    case inserted(IndexSet)
    /// `removed` are indexes in the old order, `inserted` and `updated` in the new.
    case refreshed(removed: IndexSet, inserted: IndexSet, updated: IndexSet)
    /// The rows are the same.
    case stateChanged
}

/// One change with the listing as it was right after it, because a consumer may run after the model has moved on.
public struct ListingUpdate: Sendable {
    public let change: ListingChange
    public let rows: ListingRows
    public let state: ListingState
    public let isRefreshing: Bool
}
