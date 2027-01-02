import VFS

/// The selection of one tab, held as names so that it survives sorting, batches and refresh
/// (ui.md section 2.5).
public struct Selection: Equatable, Codable, Sendable {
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

    /// Adding a name makes it the anchor. Removing one moves the anchor to the next selected name in display `order`,
    /// else to the one before it.
    public mutating func toggle(_ name: FileName, in order: some RandomAccessCollection<FileName>) {
        if names.remove(name) == nil {
            names.insert(name)
            anchor = name
        } else {
            let row = order.firstIndex(of: name) ?? order.endIndex
            let isSelected = { [names] in names.contains($0) }
            anchor = order[row...].first(where: isSelected) ?? order[..<row].last(where: isSelected)
        }
    }

    /// Replaces the run of selected rows that holds the anchor with the run from the anchor to `name` in display
    /// `order`, and keeps the other runs, as `NSTableView` does on ⇧-click. Without a selected anchor it starts at the
    /// last selected row, and with no row selected at the first row; that row becomes the anchor. Names that are not
    /// listed are dropped. Does nothing when `name` is not listed.
    public mutating func extend(to name: FileName, in order: some RandomAccessCollection<FileName>) {
        guard let target = order.firstIndex(of: name) else { return }
        let anchorRun = anchorRun(in: order)
        let start = anchorRun?.anchor ?? order.startIndex
        var others = Set(order.lazy.filter { [names] in names.contains($0) })
        if let anchorRun { others.subtract(order[anchorRun.rows]) }
        names = others.union(order[min(start, target)...max(start, target)])
        anchor = order[start]
        focusRow = nil
    }

    /// The run of selected rows that holds the anchor. Without a selected anchor it is the last run and its last row.
    /// nil when no row is selected.
    private func anchorRun<Order: RandomAccessCollection<FileName>>(
        in order: Order
    ) -> (anchor: Order.Index, rows: Range<Order.Index>)? {
        let listedAnchor = anchor.flatMap { names.contains($0) ? order.firstIndex(of: $0) : nil }
        guard let anchor = listedAnchor ?? order.lastIndex(where: names.contains) else { return nil }
        let above = order[..<anchor].lastIndex { !names.contains($0) }
        let below = order[anchor...].firstIndex { !names.contains($0) }
        return (anchor, (above.map(order.index(after:)) ?? order.startIndex)..<(below ?? order.endIndex))
    }

    /// Selects the row next to the selection, as an arrow key does, or with no row selected the first (down) or the last
    /// (up). Returns it, or `nil` for an empty list. In a grid `step` is the number of items in a line, and `before` the
    /// number of places before the first item in its line.
    public mutating func move(
        _ direction: Direction, by step: Int = 1, before: Int = 0, in order: some RandomAccessCollection<FileName>
    ) -> FileName? {
        guard
            let target = rowNext(direction, by: step, before: before, in: order)
                ?? (direction == .down ? order.first : order.last)
        else {
            return nil
        }
        select(target)
        return target
    }

    /// Extends by one row, as ⇧ with an arrow key does. Returns the row it extends to, or `nil` for an empty list.
    public mutating func extend(
        _ direction: Direction, by step: Int = 1, before: Int = 0, in order: some RandomAccessCollection<FileName>
    ) -> FileName? {
        guard let target = rowNext(direction, by: step, before: before, in: order) else {
            return move(direction, in: order)
        }
        extend(to: target, in: order)
        return target
    }

    /// The row one step from the end of the run holding the anchor that is not the anchor, because that end is the one
    /// that moved last. nil when no row is selected.
    private func rowNext(
        _ direction: Direction, by step: Int, before: Int, in order: some RandomAccessCollection<FileName>
    ) -> FileName? {
        guard let (anchor, rows) = anchorRun(in: order) else { return nil }
        let last = order.index(before: rows.upperBound)
        let isAtLast = rows.lowerBound == anchor || (direction == .down && last != anchor)
        return Self.row(direction, by: step, before: before, from: isAtLast ? last : rows.lowerBound, in: order)
    }

    /// Stops at both ends of the list. From the last line but one of a grid, down goes to the last item if there is none
    /// right below.
    private static func row<Order: RandomAccessCollection<FileName>>(
        _ direction: Direction, by step: Int, before: Int, from start: Order.Index, in order: Order
    ) -> FileName {
        let down = direction == .down
        let last = order.index(before: order.endIndex)
        if let next = order.index(start, offsetBy: down ? step : -step, limitedBy: down ? last : order.startIndex) {
            return order[next]
        }
        let line = (order.distance(from: order.startIndex, to: start) + before) / step
        let lastLine = (order.count - 1 + before) / step
        return order[down && line < lastLine ? last : start]
    }

    /// The first row becomes the anchor. Does nothing without rows, because the names may still arrive.
    public mutating func selectAll(in order: some RandomAccessCollection<FileName>) {
        if order.isEmpty { return }
        self = Selection(names: Set(order), anchor: order.first)
    }

    /// An unused or unlisted focus row starts one row beyond the edge of the selection.
    public mutating func moveFocusRow(
        _ direction: Direction, by step: Int = 1, before: Int = 0, in order: some RandomAccessCollection<FileName>
    ) {
        guard let first = order.first, let last = order.last else { return }
        let down = direction == .down
        let isSelected = { [names] in names.contains($0) }
        let listed = focusRow.flatMap { order.firstIndex(of: $0) }
        guard let start = listed ?? (down ? order.lastIndex(where: isSelected) : order.firstIndex(where: isSelected))
        else {
            focusRow = down ? first : last
            return
        }
        focusRow = Self.row(direction, by: step, before: before, from: start, in: order)
    }

    /// Does nothing when the focus row is unused or not listed.
    public mutating func toggleFocusRow(in order: some RandomAccessCollection<FileName>) {
        if let focusRow, order.contains(focusRow) {
            toggle(focusRow, in: order)
        }
    }

    /// An unused or unlisted focus row starts at the last selected row, which the arrow keys or a click have brought there
    /// and which stays selected, or at the first row. Returns whether there is a row.
    mutating func toggleFocusRowOrFirst(in order: some RandomAccessCollection<FileName>) -> Bool {
        guard let first = order.first else { return false }
        if let focusRow, order.contains(focusRow) {
            toggle(focusRow, in: order)
        } else if let last = order.last(where: { [names] in names.contains($0) }) {
            focusRow = last
        } else {
            focusRow = first
            toggle(first, in: order)
        }
        return true
    }
}
