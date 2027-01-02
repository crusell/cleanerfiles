import AppKit

/// A cell of the preview. It renders a `SyncPreviewRowContent`.
class SyncCell: NSTableCellView {
    var onToggle: ((Bool) -> Void)?
    var onDisclose: (() -> Void)?

    func show(_ content: SyncPreviewRowContent, in column: SyncPreviewTableController.Column) {}
}

final class SyncCheckCell: SyncCell {
    let button = NSButton(checkboxWithTitle: "", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.target = self
        button.action = #selector(toggle)
        button.refusesFirstResponder = true
        button.setAccessibilityLabel(SyncTexts.text("sync.column.include", "Include"))
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func show(_ content: SyncPreviewRowContent, in column: SyncPreviewTableController.Column) {
        button.allowsMixedState = content.check == .mixed
        button.state =
            switch content.check {
            case .on: .on
            case .off: .off
            case .mixed: .mixed
            }
        button.isEnabled = content.canCheck
    }

    override func layout() {
        super.layout()
        button.frame = NSRect(x: 2, y: (bounds.height - 18) / 2, width: 18, height: 18)
    }

    /// A click on a mixed box includes everything: AppKit goes from mixed to on.
    @objc private func toggle() {
        onToggle?(button.state != .off)
    }
}

/// The icon, name, size and date of one side, indented by the depth of the row. The left one has the disclosure button.
///
/// It draws its icon, and its texts with `TransferTextCell`s that are in no view: with a view for each of them, a page of
/// rows took too long to scroll to.
final class SyncSideCell: SyncCell {
    private static let indent: CGFloat = 14
    private static let buttonWidth: CGFloat = 16
    private static let sizeWidth: CGFloat = 110
    private static let dateWidth: CGFloat = 120

    /// Made when the first folder comes: most rows have none.
    private(set) var disclosure: NSButton?
    private(set) var side: SyncPreviewRowContent.Side?
    private let name = TransferTextCell()
    private let size = TransferTextCell()
    private let date = TransferTextCell()
    private var depth = 0

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if backgroundStyle == oldValue { return }
            for cell in [name, size, date] { cell.backgroundStyle = backgroundStyle }
            needsDisplay = true
        }
    }

    override func show(_ content: SyncPreviewRowContent, in column: SyncPreviewTableController.Column) {
        let new = column == .left ? content.left : content.right
        if column == .left { showDisclosure(content) }
        guard new != side || depth != content.depth else { return }
        side = new
        depth = content.depth
        name.show(.init(text: new?.name ?? "", isName: true))
        size.show(.init(text: new?.size ?? "", isTrailing: true))
        date.show(.init(text: new?.date ?? "", isTrailing: true))
        needsLayout = disclosure != nil
        needsDisplay = true
    }

    private func showDisclosure(_ content: SyncPreviewRowContent) {
        guard content.isExpandable else {
            disclosure?.isHidden = true
            return
        }
        let button = disclosure ?? makeDisclosure()
        button.isHidden = false
        button.state = content.isExpanded ? .on : .off
        let title = content.left?.name ?? content.right?.name ?? ""
        button.setAccessibilityLabel(String(localized: "sync.disclosure \(title)", bundle: .module))
    }

    private func makeDisclosure() -> NSButton {
        let button = NSButton()
        button.setButtonType(.pushOnPushOff)
        button.bezelStyle = .disclosure
        button.title = ""
        button.target = self
        button.action = #selector(disclose)
        button.refusesFirstResponder = true
        addSubview(button)
        disclosure = button
        needsLayout = true
        return button
    }

    /// Where the name starts.
    private var start: CGFloat { CGFloat(depth) * Self.indent + Self.buttonWidth + 22 }

    override func layout() {
        super.layout()
        let x = CGFloat(depth) * Self.indent
        disclosure?.frame = NSRect(
            x: x, y: (bounds.height - Self.buttonWidth) / 2, width: Self.buttonWidth, height: Self.buttonWidth)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let x = start
        if let symbol = side?.symbol {
            drawSymbol(
                symbol,
                color: backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor,
                in: NSRect(x: x - 20, y: (bounds.height - 16) / 2, width: 16, height: 16))
        }
        // The name keeps room; date and then size go when the column is narrow.
        var end = bounds.width
        if end - x - Self.dateWidth - Self.sizeWidth >= 100 {
            draw(date, from: end - Self.dateWidth, width: Self.dateWidth)
            end -= Self.dateWidth + 8
        }
        if end - x - Self.sizeWidth >= 60 {
            draw(size, from: end - Self.sizeWidth, width: Self.sizeWidth)
            end -= Self.sizeWidth + 8
        }
        draw(name, from: x, width: max(0, end - x))
    }

    private func draw(_ text: TransferTextCell, from x: CGFloat, width: CGFloat) {
        let rect = NSRect(x: x, y: 0, width: width, height: bounds.height)
        text.frame = rect
        text.bounds = rect
        text.draw(rect)
    }

    override func isAccessibilityElement() -> Bool { side != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? {
        side.map { [$0.name, $0.size, $0.date].filter { !$0.isEmpty }.formatted(.list(type: .and, width: .narrow)) }
    }

    @objc private func disclose() { onDisclose?() }
}

/// The action: symbol and word in its colour, drawn like a pop-up button. A real button in every cell took too long for
/// a page of rows; the table opens the menu.
final class SyncActionCell: SyncCell {
    private(set) var title = ""
    private(set) var isBold = false
    private(set) var isEnabled = false
    private var symbol = ""
    private var tone = SyncPreviewRowContent.Tone.same
    /// VoiceOver has pressed the cell.
    var onPress: (() -> Void)?

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if backgroundStyle != oldValue { needsDisplay = true }
        }
    }

    override func show(_ content: SyncPreviewRowContent, in column: SyncPreviewTableController.Column) {
        let isEnabled = !content.choices.isEmpty
        guard
            title != content.actionTitle || symbol != content.actionSymbol || tone != content.tone
                || isBold != content.isChanged || self.isEnabled != isEnabled
        else { return }
        (title, symbol, tone, isBold) = (content.actionTitle, content.actionSymbol, content.tone, content.isChanged)
        self.isEnabled = isEnabled
        needsDisplay = true
    }

    private var color: NSColor {
        if backgroundStyle == .emphasized { return .alternateSelectedControlTextColor }
        return switch tone {
        case .copy: .systemGreen
        case .update: .controlAccentColor
        case .delete: .systemRed
        case .conflict: .systemOrange
        case .same: .tertiaryLabelColor
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let size = NSFont.smallSystemFontSize
        let font = isBold ? NSFont.boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        drawSymbol(symbol, color: color, in: NSRect(x: 0, y: (bounds.height - 12) / 2, width: 14, height: 12))
        (title as NSString).draw(
            at: NSPoint(x: 18, y: (bounds.height - font.lineHeight) / 2),
            withAttributes: [.font: font, .foregroundColor: color])
        if isEnabled {
            drawSymbol(
                "chevron.up.chevron.down",
                color: backgroundStyle == .emphasized ? color : .secondaryLabelColor,
                in: NSRect(x: bounds.width - 10, y: (bounds.height - 10) / 2, width: 8, height: 10))
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { isEnabled ? .popUpButton : .staticText }
    override func accessibilityLabel() -> String? { SyncTexts.text("sync.column.action", "Action") }
    override func accessibilityValue() -> Any? { title }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPress?()
        return true
    }
}

/// It draws its text as `SyncSideCell` does.
final class SyncReasonCell: SyncCell {
    private let text = TransferTextCell()

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            if backgroundStyle == oldValue { return }
            text.backgroundStyle = backgroundStyle
            needsDisplay = true
        }
    }

    override func show(_ content: SyncPreviewRowContent, in column: SyncPreviewTableController.Column) {
        guard text.content.text != content.reason else { return }
        text.show(.init(text: content.reason))
        toolTip = content.reason
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        text.frame = bounds
        text.draw(bounds)
    }

    override func isAccessibilityElement() -> Bool { text.isAccessibilityElement() }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { text.content.text }
}

@MainActor private var images: [String: NSImage] = [:]

/// The images are kept, because every row that comes into view asks for up to four.
@MainActor private func drawSymbol(_ symbol: String, color: NSColor, in rect: NSRect) {
    let key = "\(symbol) \(color)"
    let image =
        images[key]
        ?? NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [color]))
    guard let image else { return }
    images[key] = image
    let scale = min(rect.width / image.size.width, rect.height / image.size.height)
    let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
    image.draw(
        in: NSRect(
            x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height),
        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}
