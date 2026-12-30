import AppCore
import AppKit

/// The bar on the icon in the Dock while transfers are active (design-spec.md section 12.1).
@MainActor final class DockProgress {
    private let transfers: TransferQueueModel
    private let draw: @MainActor (Int?) -> Void
    /// In percent; nil while there is no bar.
    private var shown: Int?

    init(transfers: TransferQueueModel, draw: @escaping @MainActor (Int?) -> Void = DockProgress.drawOnDockTile) {
        self.transfers = transfers
        self.draw = draw
        transfers.observe(self) { [weak self] _ in self?.update() }
        update()
    }

    private func update() {
        let totals = transfers.totals
        let new = totals.activeJobs > 0 ? Int((totals.fraction ?? 0) * 100) : nil
        guard new != shown else { return }
        shown = new
        draw(new)
    }

    static func drawOnDockTile(_ percent: Int?) {
        let tile = NSApplication.shared.dockTile
        tile.contentView = percent.map { DockBarView(fraction: Double($0) / 100) }
        tile.display()
    }
}

private final class DockBarView: NSView {
    private let fraction: Double

    init(fraction: Double) {
        self.fraction = fraction
        super.init(frame: NSRect(origin: .zero, size: NSApplication.shared.dockTile.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSApplication.shared.applicationIconImage.draw(in: bounds)
        let bar = NSRect(
            x: bounds.width * 0.1, y: bounds.height * 0.08, width: bounds.width * 0.8, height: bounds.height * 0.09)
        let radius = bar.height / 2
        NSColor.windowBackgroundColor.setFill()
        NSBezierPath(roundedRect: bar, xRadius: radius, yRadius: radius).fill()
        NSColor.separatorColor.setStroke()
        NSBezierPath(roundedRect: bar, xRadius: radius, yRadius: radius).stroke()
        var filled = bar.insetBy(dx: 1, dy: 1)
        filled.size.width *= fraction
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: filled, xRadius: radius, yRadius: radius).fill()
    }
}
