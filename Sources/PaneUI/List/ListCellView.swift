import AppKit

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

        package init(text: String, icon: NSImage?, isName: Bool, isDimmed: Bool, alignment: NSTextAlignment) {
            self.text = text
            self.icon = icon
            self.isName = isName
            self.isDimmed = isDimmed
            self.alignment = alignment
        }
    }

    private static let iconGap: CGFloat = 4

    package private(set) var content: Content?
    private var metrics: ListMetrics?
    private var font = NSFont.systemFont(ofSize: NSFont.systemFontSize)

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
        font = content.isName ? metrics.nameFont : Self.withMonospacedDigits(metrics.detailFont)
        needsDisplay = true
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
                in: NSRect(x: 0, y: (bounds.height - size) / 2, width: size, height: size), from: .zero,
                operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            textRect.origin.x += size + Self.iconGap
            textRect.size.width -= size + Self.iconGap
        }
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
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

    package override func isAccessibilityElement() -> Bool { true }
    package override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    package override func accessibilityValue() -> Any? { content?.text }

    private static func withMonospacedDigits(_ font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor.addingAttributes([
            .featureSettings: [
                [
                    NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                    NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
                ]
            ]
        ])
        return NSFont(descriptor: descriptor, size: 0) ?? font
    }
}
