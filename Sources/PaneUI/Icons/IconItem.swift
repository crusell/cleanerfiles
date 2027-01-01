import AppKit

/// The sizes of an item of the icon view (design-spec.md sections 5 and 8.4).
struct IconMetrics: Equatable {
    static let lines = 2
    static let padding: CGFloat = 6
    let iconSize: CGFloat
    let font: NSFont

    init(iconSize: Int, textSize: Int) {
        self.iconSize = CGFloat(iconSize)
        font = .systemFont(ofSize: CGFloat(textSize - 1))
    }

    /// The plate behind the icon of a selected item.
    var plateSize: CGFloat { iconSize + 2 * Self.padding }

    var itemSize: NSSize {
        NSSize(
            width: max(plateSize, 100) + 12,
            height: plateSize + 4 + CGFloat(Self.lines) * font.lineHeight + 2 * Self.padding)
    }
}

final class IconItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("icon")

    var icon: IconItemView { view as! IconItemView }

    override func loadView() { view = IconItemView() }

    override var isSelected: Bool { didSet { showSelection() } }
    /// While the mouse draws a frame, only this changes.
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { showSelection() } }

    private func showSelection() {
        icon.isSelected = highlightState == .forSelection || isSelected && highlightState != .forDeselection
    }
}

/// One item: its icon or thumbnail and the name below. It draws itself, as the cells of the list do.
final class IconItemView: NSView {
    struct Content: Equatable {
        var name: String
        var icon: NSImage
        var isDimmed: Bool
        /// What VoiceOver reads instead of the name.
        var spokenText: String?
        /// The item is being renamed: a spinner at the corner of the icon.
        var isBusy = false
    }

    private(set) var content: Content?
    private var metrics: IconMetrics?
    var isSelected = false { didSet { redraw(isSelected != oldValue) } }
    var isEmphasized = false { didSet { redraw(isSelected && isEmphasized != oldValue) } }
    var isFocusRow = false { didSet { redraw(isFocusRow != oldValue) } }
    /// Made for a busy item only.
    private var accessory: NSView?
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override var isFlipped: Bool { true }

    /// Redraws only when something differs.
    func show(_ content: Content, metrics: IconMetrics) {
        guard content != self.content || metrics != self.metrics else { return }
        self.content = content
        self.metrics = metrics
        toolTip = content.name
        setAccessibilityIdentifier("pane.icons.item." + content.name)
        if content.isBusy != (accessory != nil) {
            accessory?.removeFromSuperview()
            accessory = content.isBusy ? BusyAccessory.make(reducesMotion: reducesMotion()) : nil
            accessory.map(addSubview)
        }
        placeAccessory()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeAccessory()
    }

    private func plate(_ metrics: IconMetrics) -> NSRect {
        NSRect(
            x: ((bounds.width - metrics.plateSize) / 2).rounded(), y: IconMetrics.padding, width: metrics.plateSize,
            height: metrics.plateSize)
    }

    private func placeAccessory() {
        guard let accessory, let metrics else { return }
        let plate = plate(metrics)
        accessory.frame = NSRect(
            x: plate.maxX - BusyAccessory.size, y: plate.maxY - BusyAccessory.size, width: BusyAccessory.size,
            height: BusyAccessory.size)
    }

    private func redraw(_ isNeeded: Bool) {
        if isNeeded { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content, let metrics, let context = NSGraphicsContext.current?.cgContext else { return }
        let plate = plate(metrics)
        if isSelected {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: plate, xRadius: 8, yRadius: 8).fill()
        }

        context.saveGState()
        if content.isDimmed {
            // A layer, so that the icon and the text are dimmed whatever alpha they set themselves.
            context.setAlpha(0.5)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        drawIcon(content.icon, in: plate.insetBy(dx: IconMetrics.padding, dy: IconMetrics.padding))
        drawName(content.name, font: metrics.font, below: plate.maxY + 4)
        if content.isDimmed { context.endTransparencyLayer() }
        context.restoreGState()

        if isFocusRow {
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 7, yRadius: 7)
            ring.lineWidth = 2
            NSColor.keyboardFocusIndicatorColor.setStroke()
            ring.stroke()
        }
    }

    /// A thumbnail keeps its proportions.
    private func drawIcon(_ icon: NSImage, in square: NSRect) {
        guard icon.size.width > 0, icon.size.height > 0 else { return }
        let scale = square.width / max(icon.size.width, icon.size.height)
        let size = NSSize(width: icon.size.width * scale, height: icon.size.height * scale)
        icon.draw(
            in: NSRect(
                x: square.midX - size.width / 2, y: square.midY - size.height / 2, width: size.width,
                height: size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func drawName(_ name: String, font: NSFont, below top: CGFloat) {
        let margin: CGFloat = 6
        let lines = Self.lines(of: name, font: font, width: bounds.width - 2 * margin)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingMiddle
        let color: NSColor = isSelected && isEmphasized ? .alternateSelectedControlTextColor : .labelColor
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
        ]
        if isSelected {
            let widest = lines.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            let width = min(widest + 10, bounds.width)
            let background: NSColor =
                isEmphasized ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
            background.setFill()
            NSBezierPath(
                roundedRect: NSRect(
                    x: (bounds.width - width) / 2, y: top, width: width,
                    height: CGFloat(lines.count) * font.lineHeight),
                xRadius: 4, yRadius: 4
            ).fill()
        }
        for (index, line) in lines.enumerated() {
            (line as NSString).draw(
                with: NSRect(
                    x: margin, y: top + CGFloat(index) * font.lineHeight, width: bounds.width - 2 * margin,
                    height: font.lineHeight),
                options: .usesLineFragmentOrigin, attributes: attributes)
        }
    }

    /// The name in at most two lines. AppKit truncates in the middle only in a single line, so the first line is broken
    /// here and the second one, which can be too long, is drawn as a line of its own.
    static func lines(of name: String, font: NSFont, width: CGFloat) -> [String] {
        let text = NSAttributedString(string: name, attributes: [.font: font])
        guard text.size().width > width else { return [name] }
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let length = CTTypesetterSuggestLineBreak(typesetter, 0, width)
        guard length > 0, length < text.length else { return [name] }
        let whole = name as NSString
        return [whole.substring(to: length), whole.substring(from: length)]
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? {
        guard let content else { return nil }
        let name = content.spokenText ?? content.name
        return content.isBusy ? BusyAccessory.spoken(name) : name
    }
    override func isAccessibilitySelected() -> Bool { isSelected }
}
