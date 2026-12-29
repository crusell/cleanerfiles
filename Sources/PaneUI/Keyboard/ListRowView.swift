import AppKit

/// A row that can show the keyboard focus row: a 2 pt inner ring (design-spec.md section 8.1).
final class ListRowView: NSTableRowView {
    private static let ringWidth: CGFloat = 2
    /// The shape of a selected row in the inset style of the table.
    private static let shape = (margin: CGFloat(10), radius: CGFloat(7))

    var isFocusRow = false {
        didSet {
            if isFocusRow != oldValue { needsDisplay = true }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isFocusRow else { return }
        let half = Self.ringWidth / 2
        let ring = NSBezierPath(
            roundedRect: bounds.insetBy(dx: Self.shape.margin + half, dy: half),
            xRadius: Self.shape.radius - half, yRadius: Self.shape.radius - half)
        ring.lineWidth = Self.ringWidth
        NSColor.keyboardFocusIndicatorColor.setStroke()
        ring.stroke()
    }
}
