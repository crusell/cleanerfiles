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

    public mutating func toggleFocusRow() {
        if let focusRow {
            toggle(focusRow)
        }
    }
}
