import AppKit

/// A bar of a pane with the background of the window.
class OpaqueBarView: NSView {
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        // Not the dirty rectangle: it can reach beyond the view, over its neighbours.
        bounds.fill()
    }
}
