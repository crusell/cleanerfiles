import AppCore
import AppKit

extension ListMetrics {
    /// design-spec.md sections 5 and 8.4. The sizes there are those for a text size of 13.
    package init(density: Density, textSize: Int) {
        let (padding, minimumHeight, iconSize): (CGFloat, CGFloat, CGFloat) =
            switch density {
            case .compact: (4, 20, 16)
            case .regular: (8, 24, 16)
            case .comfortable: (12, 28, 18)
            }
        let detailSize = CGFloat(textSize - 1)
        let nameFont = NSFont.systemFont(ofSize: density == .compact ? detailSize : CGFloat(textSize))
        let lineHeight = ceil(nameFont.ascender - nameFont.descender + nameFont.leading)
        self.init(
            nameFont: nameFont, detailFont: .systemFont(ofSize: detailSize),
            rowHeight: max(minimumHeight, lineHeight + padding),
            iconSize: (iconSize * CGFloat(textSize) / 13).rounded())
    }
}
