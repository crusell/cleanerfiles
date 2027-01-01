import AppKit

extension NSFont {
    /// The row height and the place of the text in the row both follow from this.
    var lineHeight: CGFloat { ceil(ascender - descender + leading) }
}

package struct ListMetrics: Equatable {
    package var nameFont: NSFont
    package var detailFont: NSFont
    package var rowHeight: CGFloat
    package var iconSize: CGFloat

    package init(nameFont: NSFont, detailFont: NSFont, rowHeight: CGFloat, iconSize: CGFloat) {
        self.nameFont = nameFont
        self.detailFont = detailFont
        self.rowHeight = rowHeight
        self.iconSize = iconSize
    }
}

/// One view per cell that draws its icon and text itself: the variant of spike S14 that is fast enough (ADR 0003).
package final class ListCellView: NSTableCellView {
    package struct Content: Equatable {
        package var text: String
        package var icon: NSImage?
        package var isName: Bool
        package var isDimmed: Bool
        package var alignment: NSTextAlignment
        /// At the end of the cell, for a folder in column view.
        package var hasChevron: Bool
        /// What VoiceOver reads instead of the text. Empty for a cell that it passes over.
        package var spokenText: String?
        /// The item is being renamed: a spinner at the end of the cell.
        package var isBusy: Bool

        package init(
            text: String, icon: NSImage?, isName: Bool, isDimmed: Bool, alignment: NSTextAlignment,
            hasChevron: Bool = false, spokenText: String? = nil, isBusy: Bool = false
        ) {
            self.text = text
            self.icon = icon
            self.isName = isName
            self.isDimmed = isDimmed
            self.alignment = alignment
            self.hasChevron = hasChevron
            self.spokenText = spokenText
            self.isBusy = isBusy
        }
    }

    private static let iconGap: CGFloat = 4
    private static let chevronWidth: CGFloat = 10

    package private(set) var content: Content?
    private var metrics: ListMetrics?
    private var font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    /// Made for a busy cell only.
    private var accessory: NSView?
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    package override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if backgroundStyle != oldValue { needsDisplay = true }
        }
    }

    /// Redraws only when something differs.
    package func show(_ content: Content, metrics: ListMetrics) {
        guard content != self.content || metrics != self.metrics else { return }
        self.content = content
        self.metrics = metrics
        font = content.isName ? metrics.nameFont : metrics.detailFont
        BusyAccessory.update(&accessory, isBusy: content.isBusy, reducesMotion: reducesMotion(), in: self)
        placeAccessory()
        needsDisplay = true
    }

    package override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeAccessory()
    }

    private func placeAccessory() {
        guard let accessory, let content else { return }
        let chevron = content.hasChevron ? Self.chevronWidth + Self.iconGap : 0
        accessory.frame = NSRect(
            x: bounds.maxX - chevron - BusyAccessory.size, y: (bounds.height - BusyAccessory.size) / 2,
            width: BusyAccessory.size, height: BusyAccessory.size)
    }

    package override func draw(_ dirtyRect: NSRect) {
        guard let content, let metrics, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        if content.isDimmed {
            // A layer, so that the icon and the text are dimmed whatever alpha they set themselves.
            context.setAlpha(0.5)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }

        var textRect = bounds
        if let icon = content.icon {
            let size = metrics.iconSize
            icon.draw(
                in: iconRect(metrics), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                hints: nil)
            textRect.origin.x += size + Self.iconGap
            textRect.size.width -= size + Self.iconGap
        }
        if content.hasChevron {
            textRect.size.width -= Self.chevronWidth + Self.iconGap
            drawChevron()
        }
        if content.isBusy { textRect.size.width -= BusyAccessory.size + Self.iconGap }
        let lineHeight = font.lineHeight
        textRect.origin.y = (bounds.height - lineHeight) / 2
        textRect.size.height = lineHeight

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = content.isName ? .byTruncatingMiddle : .byTruncatingTail
        paragraph.alignment = content.alignment
        let color: NSColor =
            backgroundStyle == .emphasized
            ? .alternateSelectedControlTextColor : content.isName ? .labelColor : .secondaryLabelColor
        (content.text as NSString).draw(
            with: textRect, options: .usesLineFragmentOrigin,
            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])

        if content.isDimmed { context.endTransparencyLayer() }
        context.restoreGState()
    }

    /// Where the icon is drawn.
    private func iconRect(_ metrics: ListMetrics) -> NSRect {
        let size = metrics.iconSize
        return NSRect(x: 0, y: (bounds.height - size) / 2, width: size, height: size)
    }

    /// What a drag of the row shows: the icon. AppKit finds none, because the cell draws it itself.
    package override var draggingImageComponents: [NSDraggingImageComponent] {
        guard let icon = content?.icon, let metrics else { return [] }
        let component = NSDraggingImageComponent(key: .icon)
        component.contents = icon
        component.frame = iconRect(metrics)
        return [component]
    }

    private func drawChevron() {
        let height = Self.chevronWidth * 0.8
        let path = NSBezierPath()
        path.move(to: NSPoint(x: bounds.maxX - Self.chevronWidth * 0.7, y: bounds.midY - height / 2))
        path.line(to: NSPoint(x: bounds.maxX - Self.chevronWidth * 0.3, y: bounds.midY))
        path.line(to: NSPoint(x: bounds.maxX - Self.chevronWidth * 0.7, y: bounds.midY + height / 2))
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        let color: NSColor =
            backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .tertiaryLabelColor
        color.setStroke()
        path.stroke()
    }

    package override func isAccessibilityElement() -> Bool { content?.spokenText != "" }
    package override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    package override func accessibilityValue() -> Any? {
        guard let content else { return nil }
        let text = content.spokenText ?? content.text
        return content.isBusy ? BusyAccessory.spoken(text) : text
    }
}

/// What says that a rename is under way, in the cells of the list and the items of the icon view (ui.md section 2.5).
/// The view that holds it speaks for it.
@MainActor
enum BusyAccessory {
    static let size: CGFloat = 16

    /// Adds or removes it when that has changed.
    static func update(
        _ accessory: inout NSView?, isBusy: Bool, reducesMotion: @autoclosure () -> Bool, in view: NSView
    ) {
        guard isBusy != (accessory != nil) else { return }
        accessory?.removeFromSuperview()
        accessory = isBusy ? make(reducesMotion: reducesMotion()) : nil
        accessory.map(view.addSubview)
    }

    /// With Reduce Motion a still symbol instead of the spinner.
    private static func make(reducesMotion: Bool) -> NSView {
        let view: NSView
        if reducesMotion {
            let symbol = NSImage(systemSymbolName: "hourglass", accessibilityDescription: nil)
            view = NSImageView(image: symbol ?? NSImage())
        } else {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isIndeterminate = true
            spinner.startAnimation(nil)
            view = spinner
        }
        view.setAccessibilityElement(false)
        return view
    }

    static func spoken(_ name: String) -> String {
        String(localized: "rename.busy", defaultValue: "\(name), Renaming", bundle: .module)
    }
}
