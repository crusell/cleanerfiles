import VFS

/// The selection of one tab, held as names so that it survives sorting, batches and refresh
/// (ui.md section 2.5).
public struct Selection: Equatable, Sendable {
    public enum Direction: Sendable { case up, down }

    public var names: Set<FileName>
    /// Where Extend starts.
    public var anchor: FileName?
    /// The keyboard position that moves without changing `names`; `nil` until it has been used.
    public var focusRow: FileName?

    public init(names: Set<FileName> = [], anchor: FileName? = nil, focusRow: FileName? = nil) {
        self.names = names
        self.anchor = anchor
        self.focusRow = focusRow
    }

    public mutating func select(_ name: FileName) {
        names = [name]
        anchor = name
        focusRow = nil
    }

    public mutating func toggle(_ name: FileName) {
        if names.remove(name) == nil {
            names.insert(name)
        }
        anchor = name
    }

    /// Selects the run from the anchor to `name` in display `order`. Does nothing when `name` is not
    /// listed, and selects `name` alone when the anchor is not.
    public mutating func extend(to name: FileName, in order: some RandomAccessCollection<FileName>) {
        guard let target = order.firstIndex(of: name) else { return }
        guard let anchor, let start = order.firstIndex(of: anchor) else {
            select(name)
            return
        }
        names = Set(order[min(start, target)...max(start, target)])
        focusRow = nil
    }

    /// An unused or unlisted focus row starts one row beyond the edge of the selection.
    public mutating func moveFocusRow(_ direction: Direction, in order: some RandomAccessCollection<FileName>) {
        guard !order.isEmpty else { return }
        guard let start = focusRow.flatMap({ order.firstIndex(of: $0) }) ?? edge(direction, in: order) else {
            focusRow = direction == .down ? order.first : order.last
            return
        }
        switch direction {
        case .down:
            let next = order.index(after: start)
            focusRow = order[next < order.endIndex ? next : start]
        case .up:
            focusRow = order[start > order.startIndex ? order.index(before: start) : start]
        }
    }

    public mutating func toggleFocusRow() {
        if let focusRow {
            toggle(focusRow)
        }
    }

    private func edge<Order: RandomAccessCollection<FileName>>(
        _ direction: Direction, in order: Order
    ) -> Order.Index? {
        switch direction {
        case .down: order.lastIndex { names.contains($0) }
        case .up: order.firstIndex { names.contains($0) }
        }
    }
}
