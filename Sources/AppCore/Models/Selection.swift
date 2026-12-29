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
        let isSelected = { [names] in names.contains($0) }
        let listedAnchor = anchor.flatMap { isSelected($0) ? order.firstIndex(of: $0) : nil }
        let selectedStart = listedAnchor ?? order.lastIndex(where: isSelected)
        let start = selectedStart ?? order.startIndex
        var others = Set(order.lazy.filter(isSelected))
        if selectedStart != nil {
            others.subtract(order[start...].prefix(while: isSelected))
            others.subtract(order[..<start].reversed().prefix(while: isSelected))
        }
        names = others.union(order[min(start, target)...max(start, target)])
        anchor = order[start]
        focusRow = nil
    }

    /// Selects the row next to the selection, as an arrow key does. Returns it, or `nil` for an empty list.
    @discardableResult
    public mutating func move(_ direction: Direction, in order: some RandomAccessCollection<FileName>) -> FileName? {
        guard let (target, _) = row(next: direction, in: order) else { return nil }
        select(target)
        return target
    }

    /// Extends by one row, as ⇧ with an arrow key does. Returns the row it extends to, or `nil` for an empty list.
    @discardableResult
    public mutating func extend(_ direction: Direction, in order: some RandomAccessCollection<FileName>) -> FileName? {
        guard let (target, isNextToSelection) = row(next: direction, in: order) else { return nil }
        // Without a selected row, `extend(to:in:)` would start at the first one.
        if isNextToSelection { extend(to: target, in: order) } else { select(target) }
        return target
    }

    /// The row one step from the end of the run holding the anchor that is not the anchor, because that end is the one
    /// that moved last. It stops at both ends of the list. With no row selected it is the first row (down) or the last (up).
    private func row<Order: RandomAccessCollection<FileName>>(
        next direction: Direction, in order: Order
    ) -> (name: FileName, isNextToSelection: Bool)? {
        guard let first = order.first, let last = order.last else { return nil }
        let down = direction == .down
        let isSelected = { [names] in names.contains($0) }
        let listedAnchor = anchor.flatMap { isSelected($0) ? order.firstIndex(of: $0) : nil }
        guard let start = listedAnchor ?? order.lastIndex(where: isSelected) else {
            return (down ? first : last, false)
        }
        let rowsAbove = order[..<start].reversed().prefix(while: isSelected).count
        let rowsBelow = order[start...].prefix(while: isSelected).count - 1
        let end = rowsAbove == 0 || (down && rowsBelow > 0) ? rowsBelow : -rowsAbove
        let limit = down ? order.index(before: order.endIndex) : order.startIndex
        return (order[order.index(start, offsetBy: end + (down ? 1 : -1), limitedBy: limit) ?? limit], true)
    }

    /// The first row becomes the anchor. Does nothing without rows, because the names may still arrive.
    public mutating func selectAll(in order: some RandomAccessCollection<FileName>) {
        if order.isEmpty { return }
        self = Selection(names: Set(order), anchor: order.first)
    }

    /// An unused or unlisted focus row starts one row beyond the edge of the selection.
    public mutating func moveFocusRow(_ direction: Direction, in order: some RandomAccessCollection<FileName>) {
        guard let first = order.first, let last = order.last else { return }
        let down = direction == .down
        let isSelected = { [names] in names.contains($0) }
        let listed = focusRow.flatMap { order.firstIndex(of: $0) }
        guard let start = listed ?? (down ? order.lastIndex(where: isSelected) : order.firstIndex(where: isSelected))
        else {
            focusRow = down ? first : last
            return
        }
        let limit = down ? order.index(before: order.endIndex) : order.startIndex
        focusRow = order[order.index(start, offsetBy: down ? 1 : -1, limitedBy: limit) ?? limit]
    }

    /// Does nothing when the focus row is unused or not listed.
    public mutating func toggleFocusRow(in order: some RandomAccessCollection<FileName>) {
        if let focusRow, order.contains(focusRow) {
            toggle(focusRow, in: order)
        }
    }
}
